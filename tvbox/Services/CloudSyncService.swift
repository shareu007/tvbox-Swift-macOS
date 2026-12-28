import CloudKit
import Combine
import Foundation
import SwiftData

enum CloudSyncProvider: String {
    case iCloud, quark
    var enabledKey: String { self == .iCloud ? "icloud_sync_enabled" : "quark_sync_enabled" }
    var accountChangedMessage: String {
        "\(self == .iCloud ? "iCloud" : "夸克")账号已变更，同步已关闭；确认账号后可重新开启。"
    }
}

@MainActor
final class CloudSyncService: ObservableObject {
    static let shared = CloudSyncService()
    static let quark = CloudSyncService(provider: .quark)
    static let enabledKey = "icloud_sync_enabled"
    let provider: CloudSyncProvider
    weak var otherProvider: CloudSyncService?

    static func startSharedServices(context: ModelContext) {
        shared.otherProvider = quark
        quark.otherProvider = shared
        if quark.isEnabled && shared.isEnabled { shared.setEnabled(false) }
        shared.start(context: context)
        quark.start(context: context)
    }
    @Published private(set) var isEnabled: Bool
    @Published private(set) var isSyncing = false
    @Published private(set) var status: String
    @Published private(set) var lastSyncAt: Date?
    let isConfigured: Bool

    private let defaults: UserDefaults
    private let stateStore: CloudSyncStateStore
    private let makeTransport: () throws -> CloudSyncTransport
    private var transport: CloudSyncTransport?
    private var local: CloudSyncLocalStore?
    private var state: CloudSyncState
    private var stateIsReadable = true
    private var observers: [NSObjectProtocol] = []
    private var scheduled: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var generation = UUID()
    private var needsAnotherPass = false
    private var allowsAccountChange = false
    private var retryAfter: Date?
    private var isActive = true

    init(provider: CloudSyncProvider = .iCloud,
         defaults: UserDefaults = .standard,
         stateStore: CloudSyncStateStore? = nil,
         isConfigured: Bool? = nil,
         makeTransport: (() throws -> CloudSyncTransport)? = nil) {
        self.provider = provider
        self.defaults = defaults
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(provider == .iCloud ? "TVBox/CloudSync" : "TVBox/QuarkSync")
        let stateStore = stateStore ?? CloudSyncStateStore(url: root.appendingPathComponent("state.json"))
        self.stateStore = stateStore
        let configured = isConfigured ?? (provider == .quark || ["yes", "true", "1"].contains(
            String(describing: Bundle.main.object(forInfoDictionaryKey: "TVBoxCloudSyncEnabled") ?? "NO").lowercased()))
        self.isConfigured = configured
        self.makeTransport = makeTransport ?? {
            if provider == .quark {
                return QuarkSyncTransport(deviceID: try QuarkSyncDeviceStore(
                    url: root.appendingPathComponent("device-id")).loadOrCreate())
            }
            return CloudKitSyncTransport(containerIdentifier: Bundle.main.object(
                forInfoDictionaryKey: "TVBoxCloudContainer") as? String ?? "iCloud.com.tvbox.app")
        }
        isEnabled = configured && defaults.bool(forKey: provider.enabledKey)
        status = configured ? "未开启同步" : "当前版本未启用 iCloud"
        do { state = try stateStore.load() }
        catch { state = CloudSyncState(); stateIsReadable = false; status = "本地同步状态无法读取，请保留数据并重试。" }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        scheduled?.cancel()
        polling?.cancel()
    }

    func start(context: ModelContext) {
        start(local: AppCloudSyncLocalStore(context: context))
    }

    func start(local: CloudSyncLocalStore) {
        guard self.local == nil else { return }
        self.local = local
        observers.append(NotificationCenter.default.addObserver(forName: .cloudSyncLocalChanged,
            object: nil, queue: .main) { [weak self] notification in
                let cleared = notification.userInfo?["clearedHistory"] as? Bool ?? false
                Task { @MainActor [weak self] in self?.localDidChange(clearedHistory: cleared) }
            })
        observers.append(NotificationCenter.default.addObserver(forName: .CKAccountChanged,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.provider == .iCloud, self.isEnabled else { return }
                    self.generation = UUID()
                    self.setEnabled(false)
                    self.status = self.provider.accountChangedMessage
                }
            })
        observers.append(NotificationCenter.default.addObserver(forName: .cloudDriveCredentialsChanged,
            object: nil, queue: .main) { [weak self] notification in
                guard notification.object as? String == CloudDriveCredentialStore.Credential.quarkCookie.rawValue else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.provider == .quark, self.isEnabled else { return }
                    self.setEnabled(false)
                    self.status = "夸克登录已更新，同步已关闭；确认账号后请重新开启。"
                }
            })
        if isEnabled { scheduleSync(delay: 0); resumePolling() }
    }

    func setEnabled(_ enabled: Bool) {
        guard !enabled || (isConfigured && stateIsReadable) else { return }
        if enabled { otherProvider?.setEnabled(false) }
        generation = UUID()
        transport = nil
        retryAfter = nil
        isEnabled = enabled
        defaults.set(enabled, forKey: provider.enabledKey)
        scheduled?.cancel()
        polling?.cancel()
        if enabled {
            allowsAccountChange = true // Explicit opt-in before merging local data into a different account.
            status = "等待同步"
            scheduleSync(delay: 0)
            resumePolling()
        } else {
            status = isConfigured ? "同步已关闭，本机数据保留" : "当前版本未启用 iCloud"
        }
    }

    func becameActive() {
        isActive = true
        guard isEnabled else { return }
        scheduleSync(delay: 0)
        resumePolling()
    }

    func enteredBackground() {
        isActive = false
        polling?.cancel()
        polling = nil
        localDidChange()
    }

    private func resumePolling() {
        polling?.cancel()
        guard isActive else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
                guard let self, self.isEnabled else { return }
                await self.syncNow()
            }
        }
    }

    func localDidChange(clearedHistory: Bool = false) {
        guard stateIsReadable, local != nil, isEnabled || !state.entries.isEmpty else { return }
        do {
            try captureLocal()
            if clearedHistory { state.clearHistory(); try stateStore.save(state) }
            if isSyncing { needsAnotherPass = true }
            if isEnabled { scheduleSync(delay: 5) }
        } catch { status = "本机数据已保留，同步状态保存失败。" }
    }

    private func scheduleSync(delay: UInt64) {
        scheduled?.cancel()
        guard isEnabled, isConfigured, isActive else { return }
        scheduled = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            self?.scheduled = nil
            await self?.syncNow()
        }
    }

    private func captureLocal() throws {
        guard let local else { return }
        state.capture(try local.snapshot())
        try stateStore.save(state)
    }

    private func applyMerged() throws {
        guard let local else { return }
        // Persist merged remote deletions before applying them to local data.
        try stateStore.save(state)
        try local.apply(Array(state.entries.values))
        state.baseline = Dictionary(try local.snapshot().map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        try stateStore.save(state)
    }

    func syncNow() async {
        guard isEnabled, isConfigured, stateIsReadable, local != nil else { return }
        if let retryAfter, retryAfter > Date() { return }
        guard !isSyncing else { needsAnotherPass = true; return }
        isSyncing = true
        needsAnotherPass = false
        let token = generation
        defer {
            isSyncing = false
            if needsAnotherPass && isEnabled { scheduleSync(delay: 5) }
        }
        do {
            if transport == nil { transport = try makeTransport() }
            guard let transport else { return }
            let account = try await transport.accountIdentifier()
            guard token == generation, isEnabled else { return }
            if let previous = state.account, previous != account {
                guard allowsAccountChange else { throw CloudSyncError.accountChanged }
                state = CloudSyncState()
                lastSyncAt = nil
            }
            allowsAccountChange = false
            state.account = account
            try captureLocal()
            status = "正在同步"
            let remote = try await transport.fetch()
            guard token == generation, isEnabled else { return }
            guard try await transport.accountIdentifier() == account else { throw CloudSyncError.accountChanged }
            guard token == generation, isEnabled else { return }
            try captureLocal() // Preserve edits made while awaiting the remote service.
            state.merge(remote)
            try applyMerged()
            let remoteByID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { first, last in
                first.isNewer(than: last) ? first : last
            })
            let pending = state.entries.values.filter { remoteByID[$0.id] != $0 }
            guard try await transport.accountIdentifier() == account else { throw CloudSyncError.accountChanged }
            guard token == generation, isEnabled else { return }
            let accepted = try await transport.push(pending)
            guard token == generation, isEnabled else { return }
            try captureLocal()
            state.merge(accepted)
            try applyMerged()
            lastSyncAt = Date()
            retryAfter = nil
            status = "已同步"
        } catch CloudSyncError.accountChanged {
            guard token == generation, isEnabled else { return }
            setEnabled(false)
            status = provider.accountChangedMessage
        } catch {
            guard token == generation, isEnabled else { return }
            if let seconds = (error as NSError).userInfo[CKErrorRetryAfterKey] as? NSNumber {
                retryAfter = Date().addingTimeInterval(max(1, seconds.doubleValue))
            }
            if let specific = error as? QuarkSyncError { status = specific.localizedDescription }
            else if let specific = error as? CloudSyncError { status = specific.localizedDescription }
            else if let cloud = error as? CKError, [.notAuthenticated, .permissionFailure].contains(cloud.code) {
                status = "无法访问 iCloud，请检查系统账号和 iCloud 权限。"
            } else if let cloud = error as? CKError, cloud.code == .quotaExceeded {
                status = "iCloud 空间不足，本机数据已保留。"
            } else { status = "暂未完成同步，本机数据已保留；联网后会自动重试。" }
        }
    }
}

import XCTest
#if os(macOS)
import AppKit
import SwiftUI
#endif
@testable import TVBox

@MainActor
final class QuarkSyncTests: XCTestCase {
    private var root: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var services: [CloudSyncService] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TVBox-quark-sync-\(UUID())")
        suite = "TVBox-quark-sync-\(UUID())"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        services.forEach { $0.setEnabled(false) }
        services.removeAll()
        defaults.removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func history(_ id: String, seconds: Int = 20, time: Double = 100) -> CloudSyncValue {
        .history(SyncedHistory(vodId: id, vodName: "Sync fixture", vodPic: "", sourceKey: "fixture",
            playNote: "第一集", dataJson: "{\"progressSeconds\":\(seconds)}", updateTime: Date(timeIntervalSince1970: time)))
    }

    private func entries(_ values: [CloudSyncValue]) -> [CloudSyncEntry] {
        var state = CloudSyncState(); state.capture(values)
        return Array(state.entries.values)
    }

    private func service(_ name: String, local: Local, api: Drive, deviceID: UUID = UUID()) -> CloudSyncService {
        let value = CloudSyncService(provider: .quark, defaults: defaults,
            stateStore: CloudSyncStateStore(url: root.appendingPathComponent("\(name)/state.json")),
            makeTransport: { QuarkSyncTransport(api: api, deviceID: deviceID) })
        value.start(local: local)
        services.append(value)
        return value
    }

    func testPhoneAndDesktopMergeProgressSubscriptionsLiveAndDeletionWithoutRepeatedUploads() async throws {
        let api = Drive()
        let subscription = CloudSyncValue.subscription(SavedVodConfig(name: "Fixture", url: "https://example.test/config.json",
            configurationProtocol: "TVBox JSON", compatibility: .unknown, lastUsedAt: Date(timeIntervalSince1970: 100)))
        let aLocal = Local([history("one"), subscription, .liveURL("https://example.test/live")])
        let a = service("desktop", local: aLocal, api: api)
        a.setEnabled(true); await a.syncNow()
        let bLocal = Local([history("one", seconds: 3, time: 200), history("two")])
        let b = service("phone", local: bLocal, api: api)
        b.setEnabled(true); await b.syncNow(); await a.syncNow()
        XCTAssertEqual(Set(aLocal.values.map(\.id)), Set(bLocal.values.map(\.id)))
        XCTAssertTrue(aLocal.values.contains(history("one", seconds: 3, time: 200)))
        XCTAssertTrue(bLocal.values.contains(subscription))
        XCTAssertTrue(bLocal.values.contains(.liveURL("https://example.test/live")))
        let uploads = api.uploads
        await a.syncNow(); await b.syncNow()
        XCTAssertEqual(api.uploads, uploads)
        bLocal.values.removeAll { $0.id == subscription.id }
        await b.syncNow(); await a.syncNow()
        XCTAssertFalse(aLocal.values.contains(subscription))
        XCTAssertEqual(api.files.values.filter { !$0.file.isDirectory }.count, 2, "One retained snapshot per writer")
        XCTAssertNotNil(a.lastSyncAt)
    }

    func testConcurrentUploadsToAnInitiallyEmptyDirectoryPreserveBothWriters() async throws {
        let api = Drive()
        let a = QuarkSyncTransport(api: api, deviceID: UUID())
        let b = QuarkSyncTransport(api: api, deviceID: UUID())
        _ = try await a.accountIdentifier(); _ = try await b.accountIdentifier()
        _ = try await a.fetch(); _ = try await b.fetch()
        _ = try await a.push(entries([history("a")]))
        _ = try await b.push(entries([history("b")]))
        let mergedA = try await a.fetch()
        let mergedB = try await b.fetch()
        XCTAssertEqual(Set(mergedA.map(\.id)), Set(mergedB.map(\.id)))
        XCTAssertEqual(mergedA.count, 2)
        XCTAssertTrue(api.removed.isEmpty)
    }

    func testDuplicateFoldersCreatedByConcurrentDevicesAreReadTogether() async throws {
        let api = Drive()
        let firstRoot = try await api.createDirectory(name: "TVBox", parent: "0")
        let secondRoot = try await api.createDirectory(name: "TVBox", parent: "0")
        for (index, parent) in [firstRoot, secondRoot].enumerated() {
            let folder = try await api.createDirectory(name: "数据同步", parent: parent)
            let snapshot = QuarkSyncSnapshot(account: api.account, deviceID: UUID(), revision: UUID(),
                                             entries: entries([history("\(index)")]))
            try await api.upload(snapshot.encode(), name: snapshot.filename, parent: folder)
        }
        let sync = QuarkSyncTransport(api: api, deviceID: UUID())
        _ = try await sync.accountIdentifier()
        let merged = try await sync.fetch()
        XCTAssertEqual(merged.count, 2)
    }

    func testOfflineDeletionIsDurableAcrossRestartAndDoesNotReturnFromOtherDevice() async throws {
        let api = Drive()
        let local = Local([history("one")])
        let deviceID = UUID()
        let a = service("a", local: local, api: api, deviceID: deviceID)
        a.setEnabled(true); await a.syncNow()
        let bLocal = Local([])
        let b = service("b", local: bLocal, api: api)
        b.setEnabled(true); await b.syncNow()
        api.offline = true; local.values = []
        a.localDidChange(); await a.syncNow(); a.setEnabled(false)
        api.offline = false
        let restarted = service("a", local: local, api: api, deviceID: deviceID)
        restarted.setEnabled(true); await restarted.syncNow(); await b.syncNow()
        XCTAssertTrue(bLocal.values.isEmpty)
        XCTAssertNotNil(restarted.lastSyncAt)
    }

    func testClearHistoryBarrierRemovesPreviouslyUnseenOfflineHistoryThroughSnapshots() async throws {
        let api = Drive()
        let a = QuarkSyncTransport(api: api, deviceID: UUID())
        let b = QuarkSyncTransport(api: api, deviceID: UUID())
        _ = try await a.accountIdentifier(); _ = try await b.accountIdentifier()
        _ = try await a.fetch(); _ = try await b.fetch()
        var cleared = CloudSyncState(); cleared.clearHistory(now: Date(timeIntervalSince1970: 300))
        _ = try await a.push(Array(cleared.entries.values))
        _ = try await b.push(entries([history("unseen", time: 200)]))
        let merged = try await a.fetch()
        XCTAssertNil(merged.first { $0.id == history("unseen").id }?.value)
    }

    func testFailedUploadReadbackNeverDeletesThePreviousSnapshotAndRetryWorks() async throws {
        let api = Drive()
        let local = Local([history("one")])
        let service = service("a", local: local, api: api)
        service.setEnabled(true); await service.syncNow()
        let initial = Set(api.files.keys)
        local.values = [history("one", seconds: 40, time: 400)]
        api.corruptNextUpload = true
        await service.syncNow()
        XCTAssertTrue(initial.isSubset(of: Set(api.files.keys)))
        XCTAssertTrue(api.removed.isEmpty)
        XCTAssertEqual(local.values, [history("one", seconds: 40, time: 400)])
        // A malformed snapshot intentionally blocks further writes until repaired.
        api.files = api.files.filter { initial.contains($0.key) }
        await service.syncNow()
        XCTAssertEqual(service.status, "已同步")
        XCTAssertFalse(api.removed.isEmpty)
    }

    func testUploadFailureKeepsOutboxAndNoSnapshotIsRemoved() async throws {
        let api = Drive()
        let local = Local([history("one")])
        let service = service("a", local: local, api: api)
        service.setEnabled(true); await service.syncNow()
        local.values = [history("one", seconds: 50, time: 500)]
        api.failUpload = true; await service.syncNow()
        XCTAssertTrue(api.removed.isEmpty)
        let stored = try CloudSyncStateStore(url: root.appendingPathComponent("a/state.json")).load()
        XCTAssertEqual(stored.entries[history("one").id]?.value, local.values.first)
        api.failUpload = false; await service.syncNow()
        XCTAssertEqual(service.status, "已同步")
    }

    func testNewAccountDisablesSyncBeforeFetchingOrUploading() async throws {
        let api = Drive()
        let service = service("a", local: Local([history("one")]), api: api)
        service.setEnabled(true); await service.syncNow()
        let uploads = api.uploads
        let listings = api.listings
        api.account = "quark-other-account"
        await service.syncNow()
        XCTAssertFalse(service.isEnabled)
        XCTAssertTrue(service.status.contains("夸克账号已变更"))
        XCTAssertEqual(api.uploads, uploads)
        XCTAssertEqual(api.listings, listings)
    }

    func testUnknownVersionAndWrongAccountSnapshotsBlockWritesAndCleanup() async throws {
        let api = Drive()
        let a = QuarkSyncTransport(api: api, deviceID: UUID())
        _ = try await a.accountIdentifier(); _ = try await a.fetch()
        let folder = try XCTUnwrap(api.files.values.first { $0.file.name == "数据同步" }?.file.id)
        let wrong = QuarkSyncSnapshot(account: "different", deviceID: UUID(), revision: UUID(), entries: [])
        try await api.upload(wrong.encode(), name: wrong.filename, parent: folder)
        do { _ = try await a.fetch(); XCTFail("Wrong account must not merge") } catch {}
        XCTAssertTrue(api.removed.isEmpty)
        XCTAssertThrowsError(try QuarkSyncSnapshot.decode(wrong.encode(), named: "tvbox-sync-v2-bad.json", account: api.account))
    }

    func testCleanupOnlyTouchesThisDeviceAndLeavesUnrelatedFilesAndOtherSnapshots() async throws {
        let api = Drive()
        let id = UUID()
        let a = QuarkSyncTransport(api: api, deviceID: id)
        let b = QuarkSyncTransport(api: api, deviceID: UUID())
        _ = try await a.accountIdentifier(); _ = try await a.fetch()
        _ = try await a.push(entries([history("a")]))
        _ = try await b.accountIdentifier(); _ = try await b.fetch()
        _ = try await b.push(entries([history("b")]))
        let folder = try XCTUnwrap(api.files.values.first { $0.file.name == "数据同步" }?.file.id)
        try await api.upload(Data("private".utf8), name: "notes.json", parent: folder)
        let otherIDs = Set(api.files.values.filter {
            !$0.file.isDirectory && QuarkSyncSnapshot.identity(from: $0.file.name)?.deviceID != id
        }.map { $0.file.id })
        _ = try await a.fetch()
        _ = try await a.push(entries([history("a", seconds: 90, time: 900)]))
        XCTAssertTrue(otherIDs.isSubset(of: Set(api.files.keys)))
        XCTAssertTrue(otherIDs.isDisjoint(with: api.removed))
    }

    func testMissingCredentialsAndDefaultBuildConfigurationNeedNoCloudKit() async throws {
        let api = Drive(); api.authenticated = false
        let service = service("a", local: Local([history("one")]), api: api)
        XCTAssertTrue(service.isConfigured)
        service.setEnabled(true); await service.syncNow()
        XCTAssertNil(service.lastSyncAt)
        XCTAssertTrue(service.status.contains("夸克登录已失效"))
        XCTAssertEqual(api.uploads, 0)
    }

    func testEnablingOneProviderDisablesTheOtherAndUsesSeparatePreferences() {
        let api = Drive()
        let quark = service("q", local: Local([]), api: api)
        let cloud = CloudSyncService(defaults: defaults, stateStore: CloudSyncStateStore(url: root.appendingPathComponent("iCloud.json")),
                                     isConfigured: true)
        services.append(cloud)
        quark.otherProvider = cloud; cloud.otherProvider = quark
        cloud.setEnabled(true); quark.setEnabled(true)
        XCTAssertFalse(cloud.isEnabled)
        XCTAssertTrue(quark.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: "icloud_sync_enabled"))
        XCTAssertTrue(defaults.bool(forKey: "quark_sync_enabled"))
        cloud.setEnabled(true)
        XCTAssertFalse(quark.isEnabled)
    }

    func testSavingNewQuarkCredentialsPausesSyncUntilExplicitOptIn() async {
        let sync = service("q", local: Local([]), api: Drive())
        sync.setEnabled(true); await sync.syncNow()
        NotificationCenter.default.post(name: .cloudDriveCredentialsChanged,
            object: CloudDriveCredentialStore.Credential.quarkCookie.rawValue)
        for _ in 0..<10 where sync.isEnabled { await Task.yield() }
        XCTAssertFalse(sync.isEnabled)
        XCTAssertTrue(sync.status.contains("登录已更新"))
    }

    func testDeviceIdentityPersistsAndCorruptIdentityIsNotSilentlyReplaced() throws {
        let store = QuarkSyncDeviceStore(url: root.appendingPathComponent("id"))
        let id = try store.loadOrCreate()
        XCTAssertEqual(try store.loadOrCreate(), id)
        try Data("broken".utf8).write(to: store.url)
        XCTAssertThrowsError(try store.loadOrCreate())
    }

    func testRealQuarkUploadDownloadAndTwoWritersWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["TVBOX_TEST_QUARK_SYNC"] == "1" else {
            throw XCTSkip("Opt-in test writes synthetic snapshots to the signed-in Quark account")
        }
        guard !CloudDriveCredentialStore.value(for: .quarkCookie).isEmpty else {
            throw XCTSkip("No local Quark login available")
        }
        let api = QuarkSyncAPI()
        let aID = UUID(), bID = UUID()
        let a = QuarkSyncTransport(api: api, deviceID: aID)
        let b = QuarkSyncTransport(api: api, deviceID: bID)
        let fixtureID = "tvbox-sync-verification-" + UUID().uuidString
        do {
            let accountA = try await a.accountIdentifier()
            let accountB = try await b.accountIdentifier()
            XCTAssertEqual(accountA, accountB)
            _ = try await a.fetch(); _ = try await b.fetch()
            _ = try await a.push(entries([history(fixtureID)]))
            _ = try await b.push(entries([history(fixtureID + "-b")]))
            let downloaded = try await b.fetch()
            XCTAssertNotNil(downloaded.first { $0.id == history(fixtureID).id })
            XCTAssertNotNil(downloaded.first { $0.id == history(fixtureID + "-b").id })
            var deleted = CloudSyncState()
            deleted.capture([history(fixtureID)])
            deleted.capture([], now: Date())
            _ = try await a.fetch()
            _ = try await a.push(Array(deleted.entries.values))
            let afterDelete = try await b.fetch()
            XCTAssertNil(afterDelete.first { $0.id == history(fixtureID).id }?.value)
        } catch {
            try? await removeVerificationFiles(api: api, deviceIDs: [aID, bID])
            throw error
        }
        try await removeVerificationFiles(api: api, deviceIDs: [aID, bID])
    }

    private func removeVerificationFiles(api: QuarkSyncFileAPI, deviceIDs: Set<UUID>) async throws {
        for root in try await api.list(parent: "0") where root.isDirectory && root.name == "TVBox" {
            for directory in try await api.list(parent: root.id) where directory.isDirectory && directory.name == "数据同步" {
                let files = try await api.list(parent: directory.id)
                let own = files.filter {
                    guard !$0.isDirectory, let identity = QuarkSyncSnapshot.identity(from: $0.name) else { return false }
                    return deviceIDs.contains(identity.deviceID)
                }
                try await api.remove(ids: own.map(\.id))
            }
        }
    }

    #if os(macOS)
    func testQuarkSettingsRenderAtPhoneAndDesktopWidths() throws {
        let sync = service("preview", local: Local([]), api: Drive())
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/DerivedData/Verification/QuarkSyncSettings")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for width in [360, 960] {
            let host = NSHostingView(rootView: QuarkSyncSettingsSection(sync: sync)
                .environment(\.colorScheme, .dark).padding(20).background(AppTheme.primaryGradient))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 510)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("settings-\(width).png"))
            window.orderOut(nil); window.contentView = nil
        }
    }
    #endif

    private final class Local: CloudSyncLocalStore {
        var values: [CloudSyncValue]
        init(_ values: [CloudSyncValue]) { self.values = values }
        func snapshot() -> [CloudSyncValue] { values }
        func apply(_ entries: [CloudSyncEntry]) {
            var current = Dictionary(values.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            for entry in entries where entry.kind != .clearHistory { current[entry.id] = entry.value }
            values = Array(current.values)
        }
    }

    private final class Drive: QuarkSyncFileAPI {
        struct Item { var file: QuarkSyncFile; var parent: String; var data: Data }
        var files: [String: Item] = [:]
        var account = "quark-fixture-account"
        var authenticated = true
        var offline = false
        var failUpload = false
        var corruptNextUpload = false
        var removed = Set<String>()
        var uploads = 0
        var listings = 0
        private func check() throws {
            if offline { throw URLError(.notConnectedToInternet) }
            if !authenticated { throw QuarkSyncError.authentication }
        }
        func accountIdentifier() throws -> String { try check(); return account }
        func list(parent: String) throws -> [QuarkSyncFile] {
            try check(); listings += 1
            return files.values.filter { $0.parent == parent }.map(\.file)
        }
        func createDirectory(name: String, parent: String) throws -> String {
            try check()
            let id = UUID().uuidString
            files[id] = Item(file: QuarkSyncFile(id: id, name: name, isDirectory: true, size: 0), parent: parent, data: Data())
            return id
        }
        func download(_ file: QuarkSyncFile) throws -> Data {
            try check()
            return try XCTUnwrap(files[file.id]?.data)
        }
        func upload(_ data: Data, name: String, parent: String) throws {
            try check()
            if failUpload { throw QuarkSyncError.quota }
            uploads += 1
            let id = UUID().uuidString
            let content = corruptNextUpload ? Data("broken".utf8) : data
            corruptNextUpload = false
            files[id] = Item(file: QuarkSyncFile(id: id, name: name, isDirectory: false, size: content.count), parent: parent, data: content)
        }
        func remove(ids: [String]) throws {
            try check(); removed.formUnion(ids)
            ids.forEach { files.removeValue(forKey: $0) }
        }
    }
}

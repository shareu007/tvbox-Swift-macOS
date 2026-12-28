import XCTest
import SwiftData
import CloudKit
#if os(macOS)
import AppKit
import SwiftUI
#endif
@testable import TVBox

@MainActor
final class ICloudSyncTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite: String!
    private var services: [CloudSyncService] = []

    func testAppBundleContainsExpandedSharedCloudConfiguration() throws {
        let flag = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "TVBoxCloudSyncEnabled"))
        let container = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "TVBoxCloudContainer") as? String)
        XCTAssertTrue(["yes", "no", "true", "false", "0", "1"].contains(String(describing: flag).lowercased()))
        XCTAssertTrue(container.hasPrefix("iCloud."))
        XCTAssertFalse(container.contains("$("), "The shared container must be expanded in the built app")
    }

    #if os(macOS)
    func testICloudSettingsRenderAtPhoneAndDesktopWidths() throws {
        let sync = service("preview", local: MemoryLocal([]), cloud: MemoryCloud())
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/DerivedData/Verification/iCloudSettings")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for width in [360, 960] {
            let host = NSHostingView(rootView: ICloudSyncSettingsSection(sync: sync)
                .environment(\.colorScheme, .dark).padding(20).background(AppTheme.primaryGradient))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 420)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: host.bounds.size))
            attachment.name = "iCloud settings \(width)"
            attachment.lifetime = .keepAlways
            add(attachment)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("settings-\(width).png"))
            window.orderOut(nil); window.contentView = nil
        }
    }
    #endif

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TVBox-sync-\(UUID().uuidString)")
        suite = "TVBox-sync-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        services.forEach { $0.setEnabled(false) }
        services.removeAll()
        defaults.removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func history(_ id: String, progress: Double = 20, date: Double = 100) -> CloudSyncValue {
        .history(SyncedHistory(vodId: id, vodName: "Fixture", vodPic: "", sourceKey: "fixture-source",
                              playNote: "第一集", dataJson: "{\"progressSeconds\":\(progress)}",
                              updateTime: Date(timeIntervalSince1970: date)))
    }

    private func subscription(_ url: String, date: Double = 100) -> CloudSyncValue {
        .subscription(SavedVodConfig(name: "Fixture", url: url, configurationProtocol: "TVBox JSON",
                                    compatibility: .unknown, lastUsedAt: Date(timeIntervalSince1970: date)))
    }

    private func service(_ name: String, local: MemoryLocal, cloud: MemoryCloud,
                         configured: Bool = true) -> CloudSyncService {
        let service = CloudSyncService(defaults: defaults,
            stateStore: CloudSyncStateStore(url: root.appendingPathComponent("\(name)/state.json")),
            isConfigured: configured, makeTransport: { cloud })
        service.start(local: local)
        services.append(service)
        return service
    }

    func testTwoDevicesMergeHistoryProgressSubscriptionsAndLiveURLWithoutEchoUploads() async throws {
        let cloud = MemoryCloud()
        let aLocal = MemoryLocal([history("one"), subscription("https://example.test/a.json"), .liveURL("https://example.test/live")])
        let a = service("a", local: aLocal, cloud: cloud)
        a.setEnabled(true)
        await a.syncNow()
        let bLocal = MemoryLocal([history("one", progress: 7, date: 200), history("two"),
                                  subscription("https://example.test/b.json")])
        let b = service("b", local: bLocal, cloud: cloud)
        b.setEnabled(true)
        await b.syncNow()
        await a.syncNow()
        XCTAssertEqual(Set(aLocal.values.map(\.id)), Set(bLocal.values.map(\.id)))
        XCTAssertEqual(aLocal.values.first { $0.id == history("one").id }, history("one", progress: 7, date: 200),
                       "Latest playback wins even when the user seeks backwards")
        XCTAssertTrue(bLocal.values.contains(.liveURL("https://example.test/live")), "A blank new device must not erase the saved live subscription")
        let uploaded = cloud.uploaded
        await a.syncNow()
        XCTAssertEqual(cloud.uploaded, uploaded, "Applying downloaded data must not produce a fresh local mutation")
    }

    func testOfflineDeletionSurvivesRestartAndCannotBeResurrectedByAnOlderDevice() async throws {
        let cloud = MemoryCloud()
        let value = history("one")
        let aLocal = MemoryLocal([value])
        let a = service("a", local: aLocal, cloud: cloud)
        a.setEnabled(true); await a.syncNow()
        let bLocal = MemoryLocal([])
        let b = service("b", local: bLocal, cloud: cloud)
        b.setEnabled(true); await b.syncNow()
        cloud.offline = true
        aLocal.values = []
        await a.syncNow()
        let stored = try CloudSyncStateStore(url: root.appendingPathComponent("a/state.json")).load()
        XCTAssertNil(try XCTUnwrap(stored.entries[value.id]).value)
        a.setEnabled(false)
        cloud.offline = false
        let restarted = service("a", local: aLocal, cloud: cloud)
        restarted.setEnabled(true); await restarted.syncNow()
        await b.syncNow()
        XCTAssertTrue(bLocal.values.isEmpty)
        await b.syncNow()
        XCTAssertNil(cloud.entries[value.id]?.value)
    }

    func testClearHistoryRemovesPreviouslyUnseenOfflineRecordsButAllowsNewPlayback() {
        var deleting = CloudSyncState()
        deleting.clearHistory(now: Date(timeIntervalSince1970: 300))
        var offline = CloudSyncState()
        let old = history("unseen", date: 200)
        offline.capture([old])
        deleting.merge(Array(offline.entries.values))
        XCTAssertNil(deleting.entries[old.id]?.value)
        deleting.capture([history("unseen", progress: 2, date: 400)], now: Date(timeIntervalSince1970: 400))
        XCTAssertNotNil(deleting.entries[old.id]?.value)
    }

    func testSubscriptionDeletionAndReAddUseNormalizedURLInsteadOfDeviceUUID() {
        let first = subscription("https://github.com/example/repo/blob/main/config.json")
        let second = subscription("https://raw.githubusercontent.com/example/repo/main/config.json")
        XCTAssertEqual(first.id, second.id)
        var state = CloudSyncState()
        state.capture([first])
        state.capture([], now: Date(timeIntervalSince1970: 200))
        XCTAssertNil(state.entries[first.id]?.value)
        state.capture([second], now: Date(timeIntervalSince1970: 300))
        XCTAssertEqual(state.entries[first.id]?.value, second)
    }

    func testEditsDuringCloudFetchAndUploadAreNotOverwritten() async {
        let cloud = MemoryCloud()
        let local = MemoryLocal([history("one")])
        let service = service("a", local: local, cloud: cloud)
        let afterFetch = history("one", progress: 100, date: 500)
        let afterPush = history("one", progress: 200, date: 600)
        cloud.onFetch = { local.values = [afterFetch] }
        cloud.onPush = { local.values = [afterPush] }
        service.setEnabled(true); await service.syncNow()
        XCTAssertEqual(local.values, [afterPush])
        await service.syncNow()
        XCTAssertEqual(cloud.entries[afterPush.id]?.value, afterPush)
    }

    func testAccountChangeDisablesSyncBeforeImportOrUploadToTheOtherAccount() async {
        let cloud = MemoryCloud()
        let local = MemoryLocal([history("private")])
        let service = service("a", local: local, cloud: cloud)
        service.setEnabled(true); await service.syncNow()
        cloud.account = "another-fixture-account"
        let previousFetches = cloud.fetches
        let previousUploads = cloud.uploaded
        await service.syncNow()
        XCTAssertFalse(service.isEnabled)
        XCTAssertEqual(cloud.fetches, previousFetches)
        XCTAssertEqual(cloud.uploaded, previousUploads)
        XCTAssertEqual(local.values.count, 1)
        service.setEnabled(true); await service.syncNow()
        XCTAssertTrue(service.isEnabled, "Explicit opt-in permits merging into the selected account")
    }

    func testDisabledOrUnconfiguredBuildNeverCreatesACloudTransport() async {
        let cloud = MemoryCloud()
        let local = MemoryLocal([history("one")])
        let service = service("a", local: local, cloud: cloud, configured: false)
        service.setEnabled(true)
        await service.syncNow()
        XCTAssertFalse(service.isEnabled)
        XCTAssertEqual(cloud.fetches, 0)
        XCTAssertEqual(cloud.uploaded, 0)
        XCTAssertEqual(local.values.count, 1)
    }

    func testAccountChangeDuringFetchCannotImportOrUploadTheOtherAccountsData() async {
        let cloud = MemoryCloud()
        let original = history("local")
        let remote = history("other-account")
        var remoteState = CloudSyncState(); remoteState.capture([remote])
        cloud.entries = remoteState.entries
        let local = MemoryLocal([original])
        cloud.onFetch = { cloud.account = "different-account" }
        let service = service("a", local: local, cloud: cloud)
        service.setEnabled(true); await service.syncNow()
        XCTAssertFalse(service.isEnabled)
        XCTAssertEqual(local.values, [original])
        XCTAssertEqual(cloud.uploaded, 0)
    }

    func testBadStateIsNotSilentlyOverwrittenOrUploaded() async throws {
        try OfflineDownloadStore.makeDirectory(root.appendingPathComponent("a"))
        let path = root.appendingPathComponent("a/state.json")
        try Data("corrupt".utf8).write(to: path)
        let cloud = MemoryCloud()
        let service = service("a", local: MemoryLocal([history("one")]), cloud: cloud)
        service.setEnabled(true); await service.syncNow()
        XCTAssertEqual(try String(contentsOf: path), "corrupt")
        XCTAssertEqual(cloud.fetches, 0)
    }

    func testLocalApplyFailureKeepsDurablePendingChangesForRetry() async throws {
        let cloud = MemoryCloud()
        let local = MemoryLocal([history("one")])
        local.failApply = true
        let service = service("a", local: local, cloud: cloud)
        service.setEnabled(true); await service.syncNow()
        XCTAssertNil(service.lastSyncAt)
        XCTAssertEqual(cloud.uploaded, 0)
        XCTAssertEqual(try CloudSyncStateStore(url: root.appendingPathComponent("a/state.json")).load().entries.count, 1)
        local.failApply = false
        await service.syncNow()
        XCTAssertNotNil(service.lastSyncAt)
        XCTAssertEqual(cloud.uploaded, 1)
    }

    func testEqualTimestampMergeIsDeterministicInEitherOrderAndDoesNotChangeOnReplay() {
        let value = history("one")
        let first = CloudSyncEntry(id: value.id, kind: .history, value: value,
                                   modifiedAt: Date(timeIntervalSince1970: 10), mutationID: "a")
        var second = first
        second.value = nil; second.mutationID = "b"
        var a = CloudSyncState(); a.merge([first, second])
        var b = CloudSyncState(); b.merge([second, first])
        XCTAssertEqual(a, b)
        a.merge([first, second])
        XCTAssertEqual(a, b)
    }

    func testPreparingCloudKitUploadDoesNotMutateTheLastFetchedServerRecord() throws {
        var state = CloudSyncState()
        let value = history("one")
        state.capture([value])
        let initial = try XCTUnwrap(state.entries[value.id])
        let zone = CKRecordZone.ID(zoneName: "fixture")
        let server = try CloudSyncRecordCodec.prepare(initial, cached: nil, zoneID: zone)
        state.capture([history("one", progress: 50, date: 200)])
        let updated = try XCTUnwrap(state.entries[value.id])
        let prepared = try CloudSyncRecordCodec.prepare(updated, cached: server, zoneID: zone)
        XCTAssertEqual(try CloudSyncRecordCodec.decode(server), initial)
        XCTAssertEqual(try CloudSyncRecordCodec.decode(prepared), updated)
        XCTAssertFalse(server === prepared)
    }

    func testHistoryIdentityDoesNotCollideWhenSourceOrVideoContainSeparators() {
        var a = SyncedHistory(vodId: "b::c", vodName: "", vodPic: "", sourceKey: "a",
                              playNote: "", dataJson: "", updateTime: .distantPast)
        let first = CloudSyncValue.history(a).id
        a.sourceKey = "a::b"; a.vodId = "c"
        XCTAssertNotEqual(first, CloudSyncValue.history(a).id)
    }

    func testRealLocalAdapterMergesSwiftDataAndPrivateSettingsWithoutSyncingCredentialsOrCurrentChoice() throws {
        let schema = Schema([VodRecord.self, VodCollect.self, CacheItem.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        let context = container.mainContext
        var settings: [PrivateSettingsStore.Key: String] = [
            .vodURL: "https://example.test/current", .spiderGatewayToken: "fixture-private-token"
        ]
        let local = AppCloudSyncLocalStore(context: context, read: { settings[$0] ?? "" }, write: { settings[$1] = $0 })
        var state = CloudSyncState()
        let value = history("one", progress: 77)
        state.capture([value, subscription("https://example.test/config.json"), .liveURL("https://example.test/live")])
        try local.apply(Array(state.entries.values))
        let records = try context.fetch(FetchDescriptor<VodRecord>())
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].dataJson, "{\"progressSeconds\":77.0}")
        XCTAssertEqual(SavedVodConfig.decode(from: settings[.savedVodConfigs] ?? "").count, 1)
        XCTAssertEqual(settings[.vodURL], "https://example.test/current")
        XCTAssertEqual(settings[.spiderGatewayToken], "fixture-private-token")
        state.baseline = Dictionary(try local.snapshot().map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        state.capture([])
        try local.apply(Array(state.entries.values))
        XCTAssertTrue(try context.fetch(FetchDescriptor<VodRecord>()).isEmpty)
        XCTAssertTrue(SavedVodConfig.decode(from: settings[.savedVodConfigs] ?? "").isEmpty)
        XCTAssertEqual(settings[.liveURL], "")
    }

    private final class MemoryLocal: CloudSyncLocalStore {
        var values: [CloudSyncValue]
        var failApply = false
        init(_ values: [CloudSyncValue]) { self.values = values }
        func snapshot() -> [CloudSyncValue] { values }
        func apply(_ entries: [CloudSyncEntry]) throws {
            if failApply { throw URLError(.cannotWriteToFile) }
            var current = Dictionary(values.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            for entry in entries {
                if entry.kind == .clearHistory { continue }
                current[entry.id] = entry.value
            }
            values = Array(current.values)
        }
    }

    private final class MemoryCloud: CloudSyncTransport {
        var entries: [String: CloudSyncEntry] = [:]
        var account = "fixture-account"
        var offline = false
        var uploaded = 0
        var fetches = 0
        var onFetch: (() -> Void)?
        var onPush: (() -> Void)?
        func accountIdentifier() async throws -> String { account }
        func fetch() async throws -> [CloudSyncEntry] {
            fetches += 1
            if offline { throw URLError(.notConnectedToInternet) }
            let callback = onFetch; onFetch = nil; callback?()
            return Array(entries.values)
        }
        func push(_ pending: [CloudSyncEntry]) async throws -> [CloudSyncEntry] {
            if offline { throw URLError(.notConnectedToInternet) }
            let callback = onPush; onPush = nil; callback?()
            uploaded += pending.count
            return pending.map { item in
                if let existing = entries[item.id], !item.isNewer(than: existing) { return existing }
                entries[item.id] = item
                return item
            }
        }
    }
}

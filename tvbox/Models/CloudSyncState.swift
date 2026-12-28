import Foundation
import CryptoKit

struct SyncedHistory: Codable, Equatable {
    var vodId: String
    var vodName: String
    var vodPic: String
    var sourceKey: String
    var playNote: String
    var dataJson: String
    var updateTime: Date
}

enum CloudSyncValue: Codable, Equatable {
    case history(SyncedHistory)
    case subscription(SavedVodConfig)
    case liveURL(String)
    case clearHistory

    var kind: CloudSyncEntry.Kind {
        switch self {
        case .history: return .history
        case .subscription: return .subscription
        case .liveURL: return .liveURL
        case .clearHistory: return .clearHistory
        }
    }

    var id: String {
        let identity: String
        switch self {
        case .history(let item):
            // Length-delimited identity avoids collisions when IDs contain separators.
            let source = item.sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
            identity = "\(source.utf8.count):\(source)\(item.vodId.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .subscription(let item): identity = ApiConfig.normalizeConfigUrl(item.url)
        case .liveURL: return "live-url"
        case .clearHistory: return "clear-history"
        }
        return kind.rawValue + "-" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var originalDate: Date? {
        switch self {
        case .history(let item): return item.updateTime
        case .subscription(let item): return item.lastUsedAt
        default: return nil
        }
    }
}

struct CloudSyncEntry: Codable, Equatable {
    enum Kind: String, Codable { case history, subscription, liveURL, clearHistory }
    var id: String
    var kind: Kind
    var value: CloudSyncValue?
    var modifiedAt: Date
    var mutationID: String

    func isNewer(than other: Self) -> Bool {
        modifiedAt == other.modifiedAt ? mutationID > other.mutationID : modifiedAt > other.modifiedAt
    }

    var isValid: Bool {
        let validIdentity: Bool
        switch kind {
        case .history, .subscription: validIdentity = id.hasPrefix(kind.rawValue + "-") && id.count == kind.rawValue.count + 65
        case .liveURL: validIdentity = id == "live-url"
        case .clearHistory: validIdentity = id == "clear-history" && value == .clearHistory
        }
        return validIdentity && modifiedAt.timeIntervalSince1970.isFinite && !mutationID.isEmpty
            && (value == nil || (value?.id == id && value?.kind == kind))
    }
}

/// Durable outbox and last applied local snapshot. Deletions are records too,
/// so an offline device cannot resurrect a removed item on its next upload.
struct CloudSyncState: Codable, Equatable {
    var version = 1
    var account: String?
    var entries: [String: CloudSyncEntry] = [:]
    var baseline: [String: CloudSyncValue] = [:]

    mutating func capture(_ values: [CloudSyncValue], now: Date = Date()) {
        let current = Dictionary(values.map { ($0.id, $0) }, uniquingKeysWith: { first, second in
            (first.originalDate ?? .distantPast) > (second.originalDate ?? .distantPast) ? first : second
        })
        for (id, value) in current where baseline[id] != value {
            if entries[id]?.value == value { continue }
            let date = entries[id] == nil ? (value.originalDate ?? now) : nextDate(now)
            let entry = CloudSyncEntry(id: id, kind: value.kind, value: value,
                                       modifiedAt: date, mutationID: UUID().uuidString)
            if entries[id].map({ entry.isNewer(than: $0) }) ?? true { entries[id] = entry }
        }
        for (id, old) in baseline where current[id] == nil {
            if let entry = entries[id], entry.value == nil { continue }
            entries[id] = CloudSyncEntry(id: id, kind: old.kind, value: nil,
                                         modifiedAt: nextDate(now), mutationID: UUID().uuidString)
        }
        baseline = current
        applyHistoryBarrier()
    }

    mutating func clearHistory(now: Date = Date()) {
        let value = CloudSyncValue.clearHistory
        entries[value.id] = CloudSyncEntry(id: value.id, kind: .clearHistory, value: value,
                                          modifiedAt: nextDate(now), mutationID: UUID().uuidString)
        applyHistoryBarrier()
    }

    mutating func merge(_ remote: [CloudSyncEntry]) {
        for entry in remote where entry.isValid {
            if entries[entry.id].map({ entry.isNewer(than: $0) }) ?? true { entries[entry.id] = entry }
        }
        applyHistoryBarrier()
    }

    private func nextDate(_ now: Date) -> Date {
        max(now, (entries.values.map(\.modifiedAt).max() ?? .distantPast).addingTimeInterval(0.001))
    }

    private mutating func applyHistoryBarrier() {
        guard let barrier = entries[CloudSyncValue.clearHistory.id] else { return }
        for (id, entry) in entries where entry.kind == .history && !entry.isNewer(than: barrier) {
            entries[id] = CloudSyncEntry(id: id, kind: .history, value: nil,
                                         modifiedAt: barrier.modifiedAt, mutationID: barrier.mutationID)
        }
    }
}

struct CloudSyncStateStore {
    let url: URL

    func load() throws -> CloudSyncState {
        guard FileManager.default.fileExists(atPath: url.path) else { return CloudSyncState() }
        let state = try JSONDecoder().decode(CloudSyncState.self, from: Data(contentsOf: url))
        guard state.version == 1, state.entries.allSatisfy({ $0.key == $0.value.id && $0.value.isValid }),
              state.baseline.allSatisfy({ $0.key == $0.value.id }) else {
            throw CloudSyncError.invalidData
        }
        return state
    }

    func save(_ state: CloudSyncState) throws {
        let directory = url.deletingLastPathComponent()
        try OfflineDownloadStore.makeDirectory(directory)
        try OfflineDownloadStore.writePrivate(JSONEncoder().encode(state), to: url)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath: url.path)
        #endif
    }
}

enum CloudSyncError: LocalizedError {
    case invalidData, noAccount, conflict, accountChanged
    var errorDescription: String? {
        switch self {
        case .invalidData: return "同步数据无法读取，请更新应用后重试。"
        case .noAccount: return "请先在系统设置中登录 iCloud，并允许 TVBox 使用 iCloud。"
        case .conflict: return "其他设备正在更新，稍后会自动重试。"
        case .accountChanged: return "iCloud 账号已变更，同步已关闭；确认账号后可重新开启。"
        }
    }
}

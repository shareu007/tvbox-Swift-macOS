import Foundation
import SwiftData

extension Notification.Name {
    static let cloudSyncLocalChanged = Notification.Name("TVBox.cloudSyncLocalChanged")
    static let cloudSyncApplied = Notification.Name("TVBox.cloudSyncApplied")
}

@MainActor
protocol CloudSyncLocalStore {
    func snapshot() throws -> [CloudSyncValue]
    func apply(_ entries: [CloudSyncEntry]) throws
}

@MainActor
final class AppCloudSyncLocalStore: CloudSyncLocalStore {
    private let context: ModelContext
    private let read: (PrivateSettingsStore.Key) -> String
    private let write: (String, PrivateSettingsStore.Key) throws -> Void
    init(context: ModelContext,
         read: @escaping (PrivateSettingsStore.Key) -> String = { PrivateSettingsStore.value(for: $0) },
         write: @escaping (String, PrivateSettingsStore.Key) throws -> Void = { try PrivateSettingsStore.save($0, for: $1) }) {
        self.context = context
        self.read = read
        self.write = write
    }

    func snapshot() throws -> [CloudSyncValue] {
        var values = try context.fetch(FetchDescriptor<VodRecord>()).map {
            CloudSyncValue.history(SyncedHistory(vodId: $0.vodId, vodName: $0.vodName, vodPic: $0.vodPic,
                                                sourceKey: $0.sourceKey, playNote: $0.playNote,
                                                dataJson: $0.dataJson, updateTime: $0.updateTime))
        }
        values += SavedVodConfig.decode(from: read(.savedVodConfigs)).map { .subscription($0) }
        let live = read(.liveURL)
        if !live.isEmpty { values.append(.liveURL(live)) }
        return values
    }

    func apply(_ entries: [CloudSyncEntry]) throws {
        var histories = Dictionary(grouping: try context.fetch(FetchDescriptor<VodRecord>())) {
            CloudSyncValue.history(SyncedHistory(vodId: $0.vodId, vodName: "", vodPic: "", sourceKey: $0.sourceKey,
                                                playNote: "", dataJson: "", updateTime: $0.updateTime)).id
        }
        var subscriptions = SavedVodConfig.decode(from: read(.savedVodConfigs))
        var liveURL = read(.liveURL)
        for entry in entries where entry.kind == .subscription {
            subscriptions.removeAll { CloudSyncValue.subscription($0).id == entry.id }
            if case .subscription(let value) = entry.value { subscriptions.append(value) }
        }
        for entry in entries where entry.kind == .liveURL {
            if case .liveURL(let value) = entry.value { liveURL = value }
            else if entry.value == nil { liveURL = "" }
        }
        subscriptions.sort { $0.lastUsedAt > $1.lastUsedAt }
        let oldSubscriptions = read(.savedVodConfigs)
        let oldLiveURL = read(.liveURL)
        let encoded = try SavedVodConfig.encode(subscriptions)
        do {
            // Write bounded private settings before touching the model context.
            if encoded != oldSubscriptions { try write(encoded, .savedVodConfigs) }
            if liveURL != oldLiveURL { try write(liveURL, .liveURL) }
            for entry in entries where entry.kind == .history {
                let matched = histories.removeValue(forKey: entry.id) ?? []
                guard case .history(let value) = entry.value else {
                    matched.forEach { context.delete($0) }
                    continue
                }
                let record = matched.first ?? VodRecord(vodId: value.vodId, vodName: value.vodName,
                                                       vodPic: value.vodPic, sourceKey: value.sourceKey)
                if matched.isEmpty { context.insert(record) }
                matched.dropFirst().forEach { context.delete($0) }
                record.vodId = value.vodId
                record.sourceKey = value.sourceKey
                record.bizKey = "\(value.sourceKey.trimmingCharacters(in: .whitespacesAndNewlines))::\(value.vodId.trimmingCharacters(in: .whitespacesAndNewlines))"
                record.vodName = value.vodName
                record.vodPic = value.vodPic
                record.playNote = value.playNote
                record.dataJson = value.dataJson
                record.updateTime = value.updateTime
            }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            try? write(oldSubscriptions, .savedVodConfigs)
            try? write(oldLiveURL, .liveURL)
            throw error
        }
        if encoded != oldSubscriptions || liveURL != oldLiveURL {
            NotificationCenter.default.post(name: .cloudSyncApplied, object: nil)
        }
    }
}

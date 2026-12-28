import CloudKit
import Foundation

@MainActor
protocol CloudSyncTransport {
    func accountIdentifier() async throws -> String
    func fetch() async throws -> [CloudSyncEntry]
    func push(_ entries: [CloudSyncEntry]) async throws -> [CloudSyncEntry]
}

/// Only this adapter knows CloudKit records. The merge/outbox logic is testable
/// without an Apple account, provisioning profile, or network connection.
@MainActor
final class CloudKitSyncTransport: CloudSyncTransport {
    private let container: CKContainer
    private let zoneID = CKRecordZone.ID(zoneName: "TVBoxUserSyncV1", ownerName: CKCurrentUserDefaultName)
    private var database: CKDatabase { container.privateCloudDatabase }
    private var records: [String: CKRecord] = [:]
    private var changeToken: CKServerChangeToken?
    private var preparedZone = false
    private var account: String?

    init(containerIdentifier: String) { container = CKContainer(identifier: containerIdentifier) }

    func accountIdentifier() async throws -> String {
        guard try await container.accountStatus() == .available else { throw CloudSyncError.noAccount }
        let identifier = try await container.userRecordID().recordName
        if account != identifier {
            records.removeAll(); changeToken = nil; preparedZone = false
            account = identifier
        }
        return identifier
    }

    func fetch() async throws -> [CloudSyncEntry] {
        try await fetch(retryingExpiredToken: true)
    }

    private func fetch(retryingExpiredToken: Bool) async throws -> [CloudSyncEntry] {
        if !preparedZone {
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
            preparedZone = true
        }
        let accumulator: RecordAccumulator
        do {
            accumulator = try await fetchChanges()
        } catch {
            if retryingExpiredToken, (error as? CKError)?.code == .changeTokenExpired {
                changeToken = nil
                return try await fetch(retryingExpiredToken: false)
            }
            throw error
        }
        if changeToken == nil { records.removeAll() }
        for id in accumulator.deletedIDs { records.removeValue(forKey: id.recordName) }
        for record in accumulator.records where record.recordType == "TVBoxSyncItem" {
            records[record.recordID.recordName] = record
        }
        changeToken = accumulator.token
        return try records.values.map(CloudSyncRecordCodec.decode)
    }

    private func fetchChanges() async throws -> RecordAccumulator {
        try await withCheckedThrowingContinuation { continuation in
            let accumulator = RecordAccumulator()
            let configuration = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
            configuration.previousServerChangeToken = changeToken
            let operation = CKFetchRecordZoneChangesOperation(recordZoneIDs: [zoneID], configurationsByRecordZoneID: [zoneID: configuration])
            operation.fetchAllChanges = true
            operation.qualityOfService = .utility
            operation.recordWasChangedBlock = { _, result in
                switch result {
                case .success(let record): accumulator.records.append(record)
                case .failure(let error): accumulator.error = error
                }
            }
            operation.recordWithIDWasDeletedBlock = { id, _ in accumulator.deletedIDs.append(id) }
            operation.recordZoneFetchResultBlock = { _, result in
                switch result {
                case .success(let value): accumulator.token = value.serverChangeToken
                case .failure(let error): accumulator.error = error
                }
            }
            operation.fetchRecordZoneChangesResultBlock = { result in
                switch result {
                case .success:
                    if let error = accumulator.error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: accumulator) }
                case .failure(let error): continuation.resume(throwing: accumulator.error ?? error)
                }
            }
            database.add(operation)
        }
    }

    func push(_ entries: [CloudSyncEntry]) async throws -> [CloudSyncEntry] {
        var accepted: [CloudSyncEntry] = []
        for offset in stride(from: 0, to: entries.count, by: 100) {
            var pending = Dictionary(uniqueKeysWithValues: entries[offset..<min(offset + 100, entries.count)].map { ($0.id, $0) })
            for _ in 0..<3 where !pending.isEmpty {
                let saving = try pending.values.map { entry -> CKRecord in
                    try CloudSyncRecordCodec.prepare(entry, cached: records[entry.id], zoneID: zoneID)
                }
                let result = try await database.modifyRecords(saving: saving, deleting: [],
                    savePolicy: .ifServerRecordUnchanged, atomically: false)
                for (id, outcome) in result.saveResults {
                    switch outcome {
                    case .success(let record):
                        records[id.recordName] = record
                        accepted.append(try CloudSyncRecordCodec.decode(record))
                        pending.removeValue(forKey: id.recordName)
                    case .failure(let error):
                        guard let cloudError = error as? CKError, cloudError.code == .serverRecordChanged,
                              let server = cloudError.serverRecord, let local = pending[id.recordName] else { throw error }
                        records[id.recordName] = server
                        let remote = try CloudSyncRecordCodec.decode(server)
                        if !local.isNewer(than: remote) {
                            accepted.append(remote)
                            pending.removeValue(forKey: id.recordName)
                        }
                    }
                }
            }
            guard pending.isEmpty else { throw CloudSyncError.conflict }
        }
        return accepted
    }
}

// CloudKit serializes callbacks of a single operation, including completion.
private final class RecordAccumulator: @unchecked Sendable {
    var records: [CKRecord] = []
    var deletedIDs: [CKRecord.ID] = []
    var token: CKServerChangeToken?
    var error: Error?
}

enum CloudSyncRecordCodec {
    static func decode(_ record: CKRecord) throws -> CloudSyncEntry {
        guard let data = record["payload"] as? Data else { throw CloudSyncError.invalidData }
        let entry = try JSONDecoder().decode(CloudSyncEntry.self, from: data)
        guard entry.isValid, entry.id == record.recordID.recordName else { throw CloudSyncError.invalidData }
        return entry
    }

    static func prepare(_ entry: CloudSyncEntry, cached: CKRecord?, zoneID: CKRecordZone.ID) throws -> CKRecord {
        let record: CKRecord
        if let cached {
            guard let copy = cached.copy() as? CKRecord else { throw CloudSyncError.invalidData }
            record = copy
        } else {
            record = CKRecord(recordType: "TVBoxSyncItem", recordID: CKRecord.ID(recordName: entry.id, zoneID: zoneID))
        }
        // Never mutate the fetched snapshot before the server accepts a save.
        // Otherwise a failed upload can look synchronized on the next delta fetch.
        record["payload"] = try JSONEncoder().encode(entry) as CKRecordValue
        return record
    }
}

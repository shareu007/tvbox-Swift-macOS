import Foundation

/// Immutable per-device snapshots avoid a shared file's last-upload-wins race.
/// A new snapshot is read back before replacing this installation's older files.
@MainActor
final class QuarkSyncTransport: CloudSyncTransport {
    private let api: QuarkSyncFileAPI
    private let deviceID: UUID
    private var account: String?
    private var directory: String?
    private var fetchedFiles: [QuarkSyncFile] = []
    private var cached: [String: (QuarkSyncFile, QuarkSyncSnapshot, Int)] = [:]
    private var remote = CloudSyncState()

    init(api: QuarkSyncFileAPI? = nil, deviceID: UUID) {
        self.api = api ?? QuarkSyncAPI()
        self.deviceID = deviceID
    }

    func accountIdentifier() async throws -> String {
        let current = try await api.accountIdentifier()
        if let account, account != current { throw CloudSyncError.accountChanged }
        account = current
        return current
    }

    func fetch() async throws -> [CloudSyncEntry] {
        guard let account else { throw QuarkSyncError.authentication }
        // Both devices may create the folder at the same time. Read ALL exact
        // matches and select a stable destination rather than stranding a device.
        let roots = try await directories(name: "TVBox", parents: ["0"])
        let directories = try await directories(name: "数据同步", parents: roots)
        directory = directories.sorted().first
        var files: [QuarkSyncFile] = []
        for id in directories {
            files += try await api.list(parent: id).filter { !$0.isDirectory && $0.name.hasPrefix("tvbox-sync-v") }
        }
        guard files.count <= 1_000 else { throw QuarkSyncError.tooLarge }
        var next = CloudSyncState()
        var nextCache: [String: (QuarkSyncFile, QuarkSyncSnapshot, Int)] = [:]
        var totalBytes = 0
        for file in files {
            guard QuarkSyncSnapshot.identity(from: file.name) != nil else { throw CloudSyncError.invalidData }
            let snapshot: QuarkSyncSnapshot
            let byteCount: Int
            if let value = cached[file.id], value.0 == file {
                snapshot = value.1
                byteCount = value.2
            } else {
                let data = try await api.download(file)
                byteCount = data.count
                snapshot = try QuarkSyncSnapshot.decode(data, named: file.name, account: account)
            }
            totalBytes += byteCount
            guard totalBytes <= 64 * 1024 * 1024 else { throw QuarkSyncError.tooLarge }
            next.merge(snapshot.entries)
            nextCache[file.id] = (file, snapshot, byteCount)
        }
        guard try await api.accountIdentifier() == account else { throw CloudSyncError.accountChanged }
        remote = next
        cached = nextCache
        fetchedFiles = files
        return Array(next.entries.values)
    }

    func push(_ entries: [CloudSyncEntry]) async throws -> [CloudSyncEntry] {
        guard !entries.isEmpty else { return [] }
        guard let account, let directory else { throw QuarkSyncError.unavailable }
        guard entries.allSatisfy(\.isValid) else { throw CloudSyncError.invalidData }
        var merged = remote
        merged.merge(entries)
        let snapshot = QuarkSyncSnapshot(account: account, deviceID: deviceID, revision: UUID(),
                                         entries: Array(merged.entries.values).sorted { $0.id < $1.id })
        let data = try snapshot.encode()
        guard try await api.accountIdentifier() == account else { throw CloudSyncError.accountChanged }
        try await api.upload(data, name: snapshot.filename, parent: directory)
        // Finish/callback responses alone aren't proof that the data is durable.
        var verified: QuarkSyncFile?
        for attempt in 0..<3 {
            let files = try await api.list(parent: directory).filter { !$0.isDirectory && $0.name == snapshot.filename }
            if let file = files.first {
                let downloaded = try await api.download(file)
                guard downloaded == data else { throw CloudSyncError.invalidData }
                _ = try QuarkSyncSnapshot.decode(downloaded, named: file.name, account: account)
                verified = file
                break
            }
            if attempt < 2 { try await Task.sleep(nanoseconds: 500_000_000) }
        }
        guard let verified else { throw QuarkSyncError.unavailable }
        guard try await api.accountIdentifier() == account else { throw CloudSyncError.accountChanged }
        remote = merged
        cached[verified.id] = (verified, snapshot, data.count)
        // Only snapshots read and incorporated into this upload are eligible.
        // Never remove another device's files or any unrelated user content.
        let obsolete = fetchedFiles.filter {
            $0.id != verified.id && QuarkSyncSnapshot.identity(from: $0.name)?.deviceID == deviceID
        }.map(\.id)
        for offset in stride(from: 0, to: obsolete.count, by: 50) {
            // Cleanup is best effort; a retained old immutable file is safe.
            try? await api.remove(ids: Array(obsolete[offset..<min(offset + 50, obsolete.count)]))
        }
        return entries.compactMap { merged.entries[$0.id] }
    }

    private func directories(name: String, parents: [String]) async throws -> [String] {
        var matches: [String] = []
        for parent in parents {
            let files = try await api.list(parent: parent)
            matches += files.filter { $0.isDirectory && $0.name == name }.map(\.id)
        }
        if matches.isEmpty {
            guard let parent = parents.sorted().first else { throw QuarkSyncError.unavailable }
            do {
                matches.append(try await api.createDirectory(name: name, parent: parent))
            } catch {
                // A concurrent creator may have won a name-conflict response.
                let files = try await api.list(parent: parent)
                matches = files.filter { $0.isDirectory && $0.name == name }.map(\.id)
                if matches.isEmpty { throw error }
            }
        }
        return Array(Set(matches))
    }
}

struct QuarkSyncSnapshot: Codable, Equatable {
    var version = 1
    let account: String
    let deviceID: UUID
    let revision: UUID
    let entries: [CloudSyncEntry]

    var filename: String { "tvbox-sync-v1-\(deviceID.uuidString)-\(revision.uuidString).json" }

    static func identity(from filename: String) -> (deviceID: UUID, revision: UUID)? {
        let prefix = "tvbox-sync-v1-"
        guard filename.hasPrefix(prefix), filename.hasSuffix(".json") else { return nil }
        let content = Array(filename.dropFirst(prefix.count).dropLast(5))
        guard content.count == 73, content[36] == "-",
              let deviceID = UUID(uuidString: String(content[0..<36])),
              let revision = UUID(uuidString: String(content[37..<73])) else { return nil }
        return (deviceID, revision)
    }

    func encode() throws -> Data {
        guard entries.allSatisfy(\.isValid) else { throw CloudSyncError.invalidData }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= QuarkSyncAPI.maximumSnapshotBytes else { throw QuarkSyncError.tooLarge }
        return data
    }

    static func decode(_ data: Data, named filename: String, account: String) throws -> Self {
        guard data.count <= QuarkSyncAPI.maximumSnapshotBytes else { throw QuarkSyncError.tooLarge }
        guard let identity = identity(from: filename), let value = try? JSONDecoder().decode(Self.self, from: data),
              value.version == 1, value.account == account, value.deviceID == identity.deviceID,
              value.revision == identity.revision, value.entries.allSatisfy(\.isValid),
              Set(value.entries.map(\.id)).count == value.entries.count else { throw CloudSyncError.invalidData }
        return value
    }
}

/// Kept outside UserDefaults and backups so a restored device has its own writer.
struct QuarkSyncDeviceStore {
    let url: URL

    func loadOrCreate() throws -> UUID {
        if FileManager.default.fileExists(atPath: url.path) {
            guard let id = UUID(uuidString: try String(contentsOf: url, encoding: .utf8)) else { throw CloudSyncError.invalidData }
            return id
        }
        let id = UUID()
        try OfflineDownloadStore.makeDirectory(url.deletingLastPathComponent())
        try OfflineDownloadStore.writePrivate(Data(id.uuidString.utf8), to: url)
        return id
    }
}

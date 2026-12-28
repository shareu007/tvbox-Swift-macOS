import CryptoKit
import Foundation

enum QuarkSyncError: LocalizedError {
    case authentication, incompleteCredential, busy, quota, invalidResponse, tooLarge, unavailable

    var errorDescription: String? {
        switch self {
        case .authentication: return "夸克登录已失效，请在网盘设置中重新登录；本机数据已保留。"
        case .incompleteCredential: return "夸克凭据缺少账号标识，请重新登录或保存完整 Cookie；本机数据已保留。"
        case .busy: return "夸克暂时繁忙，稍后会自动重试；本机数据已保留。"
        case .quota: return "夸克空间不足，请清理空间后重试；本机数据已保留。"
        case .invalidResponse: return "夸克同步响应无法读取，请稍后重试。"
        case .tooLarge: return "同步数据超过安全上限，本机数据已保留。"
        case .unavailable: return "夸克尚未确认同步文件，请稍后重试；本机数据已保留。"
        }
    }
}

struct QuarkSyncFile: Equatable {
    let id: String
    let name: String
    let isDirectory: Bool
    let size: Int
}

@MainActor
protocol QuarkSyncFileAPI {
    func accountIdentifier() async throws -> String
    func list(parent: String) async throws -> [QuarkSyncFile]
    func createDirectory(name: String, parent: String) async throws -> String
    func download(_ file: QuarkSyncFile) async throws -> Data
    func upload(_ data: Data, name: String, parent: String) async throws
    func remove(ids: [String]) async throws
}

protocol QuarkSyncHTTP {
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> (Data, HTTPURLResponse)
}

/// Independent of the desktop Node gateway: the same HTTP path runs on iOS.
final class QuarkSyncHTTPClient: NSObject, QuarkSyncHTTP, URLSessionTaskDelegate, @unchecked Sendable {
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 90
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw QuarkSyncError.invalidResponse }
        guard response.expectedContentLength <= maximumBytes else { throw QuarkSyncError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw QuarkSyncError.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return (data, response)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Signed upload URLs and account cookies must never follow a redirect.
        completionHandler(nil)
    }
}

@MainActor
final class QuarkSyncAPI: QuarkSyncFileAPI {
    nonisolated static let maximumSnapshotBytes = 8 * 1024 * 1024
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36"
    private static let ossUserAgent = "aliyun-sdk-js/6.6.1"
    private let http: QuarkSyncHTTP
    private let readCookie: () -> String
    private let saveCookie: (String, String) throws -> Void
    private var cookie: String?

    init(http: QuarkSyncHTTP = QuarkSyncHTTPClient(),
         readCookie: @escaping () -> String = { CloudDriveCredentialStore.value(for: .quarkCookie) },
         saveCookie: @escaping (String, String) throws -> Void = { try CloudDriveCredentialStore.refreshQuarkCookie($0, replacing: $1) }) {
        self.http = http
        self.readCookie = readCookie
        self.saveCookie = saveCookie
    }

    private func pinnedCookie() throws -> String {
        let current = readCookie()
        guard !current.isEmpty, !current.contains("\r"), !current.contains("\n") else { throw QuarkSyncError.authentication }
        if let cookie, cookie != current { throw CloudSyncError.accountChanged }
        cookie = current
        return current
    }

    func accountIdentifier() async throws -> String {
        let result = try await json("account/info", host: "pan.quark.cn", query: ["platform": "pc"])
        guard let data = result["data"] as? [String: Any] else { throw QuarkSyncError.authentication }
        // The web endpoint uses {success,data:{nickname,...}}, without a UID.
        // __uid is the account ID; __puus is a rotating login session and cannot
        // identify a writer/account. Only accept __uid after server validation.
        let ids = try pinnedCookie().split(separator: ";").compactMap { item -> String? in
            let parts = item.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == "__uid" ? parts[1] : nil
        }
        guard Set(ids).count <= 1 else { throw QuarkSyncError.authentication }
        let serverID = data["uid"].flatMap { ($0 is String || $0 is NSNumber) ? String(describing: $0) : nil }
        guard let identifier = ids.first ?? serverID else { throw QuarkSyncError.incompleteCredential }
        guard serverID != nil || !(data["nickname"] as? String ?? "").isEmpty else { throw QuarkSyncError.authentication }
        guard !identifier.isEmpty, identifier != "0" else { throw QuarkSyncError.authentication }
        return "quark-" + Self.hex(SHA256.hash(data: Data(identifier.utf8)))
    }

    func list(parent: String) async throws -> [QuarkSyncFile] {
        var files: [QuarkSyncFile] = []
        for page in 1...100 {
            let response = try await json("file/sort", query: ["pdir_fid": parent, "_page": String(page),
                "_size": "200", "_fetch_total": "1", "_sort": "file_name:asc"])
            guard let data = response["data"] as? [String: Any], let list = data["list"] as? [[String: Any]] else {
                throw QuarkSyncError.invalidResponse
            }
            for item in list {
                guard let id = item["fid"] as? String, !id.isEmpty, let name = item["file_name"] as? String else {
                    throw QuarkSyncError.invalidResponse
                }
                files.append(QuarkSyncFile(id: id, name: name,
                    isDirectory: (item["dir"] as? NSNumber)?.boolValue ?? ((item["file_type"] as? Int) == 0),
                    size: (item["size"] as? NSNumber)?.intValue ?? 0))
            }
            let metadata = response["metadata"] as? [String: Any] ?? data["metadata"] as? [String: Any]
            let total = (metadata?["_total"] as? NSNumber)?.intValue
            if list.count < 200 || total.map({ page * 200 >= $0 }) == true { return files }
        }
        throw QuarkSyncError.tooLarge
    }

    func createDirectory(name: String, parent: String) async throws -> String {
        let response = try await json("file", body: ["pdir_fid": parent, "file_name": name,
            "dir_path": "", "dir_init_lock": false])
        guard let data = response["data"] as? [String: Any], let id = data["fid"] as? String, !id.isEmpty else {
            throw QuarkSyncError.invalidResponse
        }
        return id
    }

    func download(_ file: QuarkSyncFile) async throws -> Data {
        guard file.size >= 0, file.size <= Self.maximumSnapshotBytes else { throw QuarkSyncError.tooLarge }
        let response = try await json("file/download", body: ["fids": [file.id]])
        guard let values = response["data"] as? [[String: Any]],
              let value = values.first(where: { ($0["fid"] as? String) == file.id })
                ?? (values.count == 1 && values[0]["fid"] == nil ? values[0] : nil),
              let string = value["download_url"] as? String, let url = URL(string: string),
              Self.isStorageURL(url) else { throw QuarkSyncError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        let cookie = try pinnedCookie()
        if Self.isQuarkHost(url.host) { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, result) = try await http.send(request, maximumBytes: Self.maximumSnapshotBytes)
        try validate(result)
        _ = try pinnedCookie()
        guard data.count <= Self.maximumSnapshotBytes else { throw QuarkSyncError.tooLarge }
        return data
    }

    func upload(_ data: Data, name: String, parent: String) async throws {
        guard !data.isEmpty, data.count <= Self.maximumSnapshotBytes else { throw QuarkSyncError.tooLarge }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let pre = try await json("file/upload/pre", body: ["ccp_hash_update": true, "parallel_upload": false,
            "pdir_fid": parent, "dir_name": "", "size": data.count, "file_name": name,
            "format_type": "application/json", "l_created_at": now, "l_updated_at": now])
        guard let info = pre["data"] as? [String: Any], let task = info["task_id"] as? String else {
            throw QuarkSyncError.invalidResponse
        }
        let hashed = try await json("file/update/hash", body: ["task_id": task,
            "md5": Self.hex(Insecure.MD5.hash(data: data)), "sha1": Self.hex(Insecure.SHA1.hash(data: data))])
        if ((hashed["data"] as? [String: Any])?["finish"] as? Bool) == true { return }
        guard let authInfo = info["auth_info"] as? String, let uploadID = info["upload_id"] as? String,
              let key = info["obj_key"] as? String, let bucket = info["bucket"] as? String,
              let host = info["upload_url"] as? String, let callback = info["callback"],
              let base = Self.uploadURL(host: host, bucket: bucket, key: key) else { throw QuarkSyncError.invalidResponse }
        let partSize = ((pre["metadata"] as? [String: Any])?["part_size"] as? Int) ?? 4 * 1024 * 1024
        guard partSize > 0 else { throw QuarkSyncError.invalidResponse }
        var tags: [String] = []
        for offset in stride(from: 0, to: data.count, by: partSize) {
            let number = tags.count + 1
            let part = data.subdata(in: offset..<min(offset + partSize, data.count))
            let query = "partNumber=\(number)&uploadId=\(uploadID)"
            let response = try await sendOSS(base: base, query: query, resource: "/\(bucket)/\(key)?\(query)",
                method: "PUT", data: part, contentType: "application/json", task: task, authInfo: authInfo)
            guard let tag = response.value(forHTTPHeaderField: "ETag"), !tag.isEmpty else { throw QuarkSyncError.invalidResponse }
            tags.append(tag)
        }
        let parts = tags.enumerated().map { "<Part><PartNumber>\($0.offset + 1)</PartNumber><ETag>\(Self.xml($0.element))</ETag></Part>" }.joined()
        let complete = Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?><CompleteMultipartUpload>" + parts + "</CompleteMultipartUpload>").utf8)
        let callbackData = try JSONSerialization.data(withJSONObject: callback, options: [.sortedKeys])
        let query = "uploadId=\(uploadID)"
        _ = try await sendOSS(base: base, query: query, resource: "/\(bucket)/\(key)?\(query)", method: "POST",
            data: complete, contentType: "application/xml", task: task, authInfo: authInfo,
            callback: callbackData.base64EncodedString())
        _ = try await json("file/upload/finish", body: ["task_id": task, "obj_key": key])
    }

    private func sendOSS(base: URL, query: String, resource: String, method: String, data: Data,
                         contentType: String, task: String, authInfo: String, callback: String? = nil) async throws -> HTTPURLResponse {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let timestamp = date.string(from: Date())
        let md5 = callback == nil ? "" : Data(Insecure.MD5.hash(data: data)).base64EncodedString()
        var headers = ["Content-Type": contentType, "x-oss-date": timestamp, "x-oss-user-agent": Self.ossUserAgent]
        if let callback { headers["x-oss-callback"] = callback; headers["Content-MD5"] = md5 }
        let canonical = headers.keys.filter { $0.hasPrefix("x-oss-") }.sorted().map { "\($0):\(headers[$0]!)\n" }.joined()
        let signature = "\(method)\n\(md5)\n\(contentType)\n\(timestamp)\n\(canonical)\(resource)"
        let authorization = try await json("file/upload/auth", body: ["task_id": task, "auth_info": authInfo, "auth_meta": signature])
        guard let value = authorization["data"] as? [String: Any], let key = value["auth_key"] as? String,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw QuarkSyncError.invalidResponse }
        components.query = query
        guard let url = components.url else { throw QuarkSyncError.invalidResponse }
        _ = try pinnedCookie()
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = data
        request.allHTTPHeaderFields = headers
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        let (_, response) = try await http.send(request, maximumBytes: 1024 * 1024)
        try validate(response)
        _ = try pinnedCookie()
        return response
    }

    func remove(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        _ = try await json("file/delete", body: ["action_type": 2, "filelist": ids, "exclude_fids": []])
    }

    private func json(_ path: String, host: String = "drive-pc.quark.cn", query: [String: String] = [:],
                      body: [String: Any]? = nil) async throws -> [String: Any] {
        let cookie = try pinnedCookie()
        var components = URLComponents()
        components.scheme = "https"; components.host = host
        components.path = host == "pan.quark.cn" ? "/\(path)" : "/1/clouddrive/\(path)"
        components.queryItems = (["pr": "ucpro", "fr": "pc", "uc_param_str": ""].merging(query) { _, new in new })
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw QuarkSyncError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) }
        request.allHTTPHeaderFields = ["Cookie": cookie, "User-Agent": Self.userAgent, "Content-Type": "application/json",
            "Accept": "application/json", "Referer": "https://pan.quark.cn/", "Origin": "https://pan.quark.cn"]
        let (bytes, response) = try await http.send(request, maximumBytes: 2 * 1024 * 1024)
        try validate(response)
        guard readCookie() == cookie else { throw CloudSyncError.accountChanged }
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
        if let refreshed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url).first(where: { $0.name == "__puus" }),
           !refreshed.value.isEmpty {
            var values = cookie.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            values.removeAll { $0.hasPrefix("__puus=") }
            values.append("__puus=\(refreshed.value)")
            let updated = values.joined(separator: "; ")
            if updated != cookie { try saveCookie(updated, cookie); self.cookie = updated }
        }
        guard let result = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw QuarkSyncError.invalidResponse }
        let code = (result["code"] as? NSNumber)?.intValue ?? (result["status"] as? NSNumber)?.intValue
        if host == "pan.quark.cn", path == "account/info", code == nil {
            guard result["success"] as? Bool == true else { throw QuarkSyncError.authentication }
            return result
        }
        guard let code else { throw QuarkSyncError.invalidResponse }
        if ![0, 200].contains(code) {
            let message = (result["message"] as? String ?? result["msg"] as? String ?? "").lowercased()
            if [401, 403, 31001, 41001, 41017].contains(code) || message.contains("登录") || message.contains("login") {
                throw QuarkSyncError.authentication
            }
            if message.contains("空间") || message.contains("容量") { throw QuarkSyncError.quota }
            throw QuarkSyncError.unavailable
        }
        return result
    }

    private func validate(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200..<300: return
        case 401, 403: throw QuarkSyncError.authentication
        case 429, 503: throw QuarkSyncError.busy
        case 507: throw QuarkSyncError.quota
        default: throw QuarkSyncError.unavailable
        }
    }

    private static func isQuarkHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "quark.cn" || host.hasSuffix(".quark.cn")
    }

    static func isStorageURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return isQuarkHost(host) || host.hasSuffix(".aliyuncs.com")
    }

    private static func uploadURL(host: String, bucket: String, key: String) -> URL? {
        let normalized = host.hasPrefix("http") ? host : "https://" + host
        guard let parsed = URLComponents(string: normalized), let domain = parsed.host,
              bucket.range(of: "^[a-zA-Z0-9-]+$", options: .regularExpression) != nil,
              !key.isEmpty, !key.contains("?"), !key.contains("#") else { return nil }
        var components = URLComponents()
        components.scheme = "https"; components.host = bucket + "." + domain; components.path = "/" + key
        guard let url = components.url, isStorageURL(url) else { return nil }
        return url
    }

    private static func xml(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

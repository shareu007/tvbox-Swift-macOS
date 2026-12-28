import CryptoKit
import XCTest
@testable import TVBox

@MainActor
final class QuarkSyncAPITests: XCTestCase {
    private final class HTTP: QuarkSyncHTTP {
        var requests: [URLRequest] = []
        var handler: (URLRequest) throws -> (Data, HTTPURLResponse) = { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }
        func send(_ request: URLRequest, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            let result = try handler(request)
            guard result.0.count <= maximumBytes else { throw QuarkSyncError.tooLarge }
            return result
        }
    }

    private func json(_ request: URLRequest, _ value: [String: Any], headers: [String: String] = [:], status: Int = 200) throws -> (Data, HTTPURLResponse) {
        (try JSONSerialization.data(withJSONObject: value), try XCTUnwrap(HTTPURLResponse(url: request.url!,
            statusCode: status, httpVersion: nil, headerFields: headers)))
    }

    func testServerAccountIdentityIsStableAcrossCookieRefreshAndIsNotTheRawUID() async throws {
        let http = HTTP()
        var cookie = "__puus=old; __pus=fixture"
        let api = QuarkSyncAPI(http: http, readCookie: { cookie }, saveCookie: { updated, old in
            XCTAssertEqual(cookie, old); cookie = updated
        })
        http.handler = { request in
            try self.json(request, ["code": 0, "data": ["uid": "fixture-uid"]],
                headers: ["Set-Cookie": "__puus=renewed; Domain=.quark.cn; Path=/; Secure; HttpOnly"])
        }
        let first = try await api.accountIdentifier()
        let second = try await api.accountIdentifier()
        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("quark-"))
        XCTAssertFalse(first.contains("fixture-uid"))
        XCTAssertTrue(cookie.contains("__puus=renewed"))
        XCTAssertEqual(http.requests.last?.value(forHTTPHeaderField: "Cookie"), cookie)
    }

    func testWebAccountEnvelopeUsesValidatedUIDCookieInsteadOfAssumingCodeAndUIDFields() async throws {
        let http = HTTP()
        var cookie = "__uid=fixture-stable-user; __puus=first"
        let api = QuarkSyncAPI(http: http, readCookie: { cookie }, saveCookie: { updated, _ in cookie = updated })
        http.handler = { request in
            try self.json(request, ["success": true, "data": ["nickname": "Fixture", "config": [:], "mobilekps": "fixture"]],
                headers: ["Set-Cookie": "__puus=second; Domain=.quark.cn; Path=/; Secure"])
        }
        let first = try await api.accountIdentifier()
        let second = try await api.accountIdentifier()
        XCTAssertEqual(first, second)
        XCTAssertFalse(first.contains("fixture-stable-user"))
        XCTAssertEqual(http.requests.count, 2)
    }

    func testCookieReplacementDuringRequestCannotImportOrPersistStaleCredentials() async throws {
        let http = HTTP()
        var cookie = "__puus=first"
        var saves = 0
        let api = QuarkSyncAPI(http: http, readCookie: { cookie }, saveCookie: { _, _ in saves += 1 })
        http.handler = { request in
            cookie = "__puus=another-account"
            return try self.json(request, ["code": 0, "data": ["uid": "first"]],
                headers: ["Set-Cookie": "__puus=stale; Domain=.quark.cn; Path=/"])
        }
        do { _ = try await api.accountIdentifier(); XCTFail("Must reject a replaced account") }
        catch { XCTAssertTrue(error is CloudSyncError) }
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(cookie, "__puus=another-account")
    }

    func testMissingCookieNeverSendsARequest() async {
        let http = HTTP()
        let api = QuarkSyncAPI(http: http, readCookie: { "" })
        do { _ = try await api.accountIdentifier(); XCTFail("Login required") }
        catch { XCTAssertTrue(error.localizedDescription.contains("夸克登录已失效")) }
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testLoggedOutWebResponseAndMissingStableIdentityAreNotAccepted() async throws {
        for success in [false, true] {
            let http = HTTP()
            let api = QuarkSyncAPI(http: http, readCookie: { "__puus=fixture" })
            http.handler = { request in try self.json(request, ["success": success, "data": ["nickname": "Fixture"]]) }
            do { _ = try await api.accountIdentifier(); XCTFail("Must require authenticated stable identity") }
            catch { XCTAssertTrue(error is QuarkSyncError) }
        }
    }

    func testDirectoryListingPaginatesPastTwoHundredEntries() async throws {
        let http = HTTP()
        let api = QuarkSyncAPI(http: http, readCookie: { "__puus=fixture" })
        http.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let page = Int(query.first { $0.name == "_page" }!.value!)!
            let count = page == 1 ? 200 : 1
            let files: [[String: Any]] = (0..<count).map {
                ["fid": "\(page)-\($0)", "file_name": "fixture", "dir": true, "size": 0]
            }
            return try self.json(request, ["code": 0, "data": ["list": files], "metadata": ["_total": 201]])
        }
        let files = try await api.list(parent: "fixture-parent")
        XCTAssertEqual(files.count, 201)
        XCTAssertEqual(http.requests.count, 2)
        XCTAssertTrue(files.allSatisfy(\.isDirectory))
    }

    func testMultipartUploadSignsActualHeadersAndNeverSendsCookiesToStorage() async throws {
        let http = HTTP()
        let api = QuarkSyncAPI(http: http, readCookie: { "__puus=fixture-secret" })
        var signatures: [String] = []
        var parts: [Data] = []
        var finish = false
        http.handler = { request in
            let path = request.url!.path
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            switch path {
            case "/1/clouddrive/file/upload/pre":
                XCTAssertEqual(body["file_name"] as? String, "fixture.json")
                XCTAssertEqual(body["pdir_fid"] as? String, "sync-dir")
                return try self.json(request, ["code": 0, "metadata": ["part_size": 4], "data": [
                    "task_id": "task", "auth_info": "auth", "upload_id": "upload", "obj_key": "object/key",
                    "bucket": "fixture", "upload_url": "https://pds.quark.cn", "callback": ["callbackUrl": "https://drive-pc.quark.cn/callback"]]])
            case "/1/clouddrive/file/update/hash":
                XCTAssertEqual(body["md5"] as? String, Insecure.MD5.hash(data: Data("1234567".utf8)).map { String(format: "%02x", $0) }.joined())
                return try self.json(request, ["code": 0, "data": ["finish": false]])
            case "/1/clouddrive/file/upload/auth":
                signatures.append(try XCTUnwrap(body["auth_meta"] as? String))
                return try self.json(request, ["code": 0, "data": ["auth_key": "signed-fixture"]])
            case "/1/clouddrive/file/upload/finish":
                finish = true
                return try self.json(request, ["code": 0, "data": ["finish": true]])
            case "/object/key":
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "signed-fixture")
                let date = try XCTUnwrap(request.value(forHTTPHeaderField: "x-oss-date"))
                let type = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
                let md5 = request.value(forHTTPHeaderField: "Content-MD5") ?? ""
                let headers = request.allHTTPHeaderFields ?? [:]
                let canonical = headers.keys.filter { $0.lowercased().hasPrefix("x-oss-") }.sorted { $0.lowercased() < $1.lowercased() }
                    .map { "\($0.lowercased()):\(headers[$0]!)\n" }.joined()
                XCTAssertEqual(signatures.last, "\(request.httpMethod!)\n\(md5)\n\(type)\n\(date)\n\(canonical)/fixture/object/key?\(request.url!.query!)")
                if request.httpMethod == "PUT" { parts.append(try XCTUnwrap(request.httpBody)) }
                else {
                    XCTAssertEqual(md5, Data(Insecure.MD5.hash(data: request.httpBody!)).base64EncodedString())
                    XCTAssertNotNil(request.value(forHTTPHeaderField: "x-oss-callback"))
                }
                return try self.json(request, ["code": 0], headers: ["ETag": "\"fixture-tag\""])
            default: XCTFail("Unexpected path \(path)"); throw QuarkSyncError.invalidResponse
            }
        }
        try await api.upload(Data("1234567".utf8), name: "fixture.json", parent: "sync-dir")
        XCTAssertEqual(parts, [Data("1234".utf8), Data("567".utf8)])
        XCTAssertEqual(signatures.count, 3)
        XCTAssertTrue(finish)
    }

    func testHashHitDoesNotStartAnOSSUpload() async throws {
        let http = HTTP()
        let api = QuarkSyncAPI(http: http, readCookie: { "__puus=fixture" })
        http.handler = { request in
            try self.json(request, ["code": 0, "data": request.url!.path.hasSuffix("/pre") ? ["task_id": "task"] : ["finish": true]])
        }
        try await api.upload(Data("fixture".utf8), name: "fixture.json", parent: "dir")
        XCTAssertEqual(http.requests.count, 2)
    }

    func testInvalidDownloadLocationAndOversizedFileAreRejectedBeforeFetchingContent() async throws {
        let http = HTTP()
        let api = QuarkSyncAPI(http: http, readCookie: { "__puus=fixture" })
        http.handler = { request in
            try self.json(request, ["code": 0, "data": [["fid": "file", "download_url": "https://quark.cn.attacker.test/file"]]])
        }
        do { _ = try await api.download(QuarkSyncFile(id: "file", name: "fixture", isDirectory: false, size: 5)); XCTFail("Untrusted host") }
        catch { XCTAssertTrue(error is QuarkSyncError) }
        XCTAssertEqual(http.requests.count, 1)
        do { _ = try await api.download(QuarkSyncFile(id: "file", name: "fixture", isDirectory: false, size: QuarkSyncAPI.maximumSnapshotBytes + 1)); XCTFail("Oversized") }
        catch { XCTAssertTrue(error is QuarkSyncError) }
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertFalse(QuarkSyncAPI.isStorageURL(URL(string: "http://pds.quark.cn/file")!))
        var credentialURL = URLComponents(string: "https://pds.quark.cn/file")!
        credentialURL.user = "fixture-user"; credentialURL.password = "fixture-password"
        XCTAssertFalse(QuarkSyncAPI.isStorageURL(credentialURL.url!))
        XCTAssertFalse(QuarkSyncAPI.isStorageURL(URL(string: "https://127.0.0.1/file")!))
    }

    func testDownloadFromOSSDoesNotReceiveTheQuarkCookie() async throws {
        let http = HTTP()
        let api = QuarkSyncAPI(http: http, readCookie: { "__puus=fixture-secret" })
        http.handler = { request in
            if request.url!.host == "drive-pc.quark.cn" {
                return try self.json(request, ["code": 0, "data": [["fid": "file", "download_url": "https://fixture.oss-cn-hangzhou.aliyuncs.com/file"]]])
            }
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (Data("fixture".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let value = try await api.download(QuarkSyncFile(id: "file", name: "fixture", isDirectory: false, size: 7))
        XCTAssertEqual(value, Data("fixture".utf8))
    }

    func testUpstreamErrorsDoNotExposePrivateDiagnostics() async throws {
        for (code, message) in [(401, "夸克登录已失效"), (429, "夸克暂时繁忙"), (507, "夸克空间不足")] {
            let http = HTTP()
            let api = QuarkSyncAPI(http: http, readCookie: { "__puus=fixture" })
            http.handler = { request in try self.json(request, ["code": code, "message": "private-url-and-token"], status: code) }
            do { _ = try await api.accountIdentifier(); XCTFail("Must fail") }
            catch {
                XCTAssertTrue(error.localizedDescription.contains(message))
                XCTAssertFalse(error.localizedDescription.contains("private-url-and-token"))
            }
        }
    }
}

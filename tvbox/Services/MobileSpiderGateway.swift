#if os(iOS)
import Foundation
import TVBoxNodeRuntime

/// Owns the in-process iOS engine; no external server or saved gateway is needed.
/// Handles iOS background suspension where the kernel revokes loopback listening sockets.
@MainActor
final class MobileSpiderGateway {
    static let shared = MobileSpiderGateway()

    private let resourcesDirectory: URL
    private let entryPoint: URL
    private let cacheDirectory: URL
    private let authenticationToken = UUID().uuidString + UUID().uuidString
    private var activeAllowedURLs: Set<String> = []
    private var needsListenerRebind = false
    private var rebindTask: Task<String, Error>?

    init(resourcesDirectory: URL? = nil, entryPoint: URL? = nil, cacheDirectory: URL? = nil) {
        let resources = resourcesDirectory
            ?? Bundle.main.bundleURL.appendingPathComponent("SpiderGateway", isDirectory: true)
        self.resourcesDirectory = resources
        self.entryPoint = entryPoint ?? resources.appendingPathComponent("mobile-entry.mjs")
        self.cacheDirectory = cacheDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("TVBox/MobileSpider", isDirectory: true)
    }

    /// 标记 App 进入后台：iOS 挂起进程后会回收本机监听 socket，回到前台需要重新绑定端口。
    func markEnteredBackground() {
        needsListenerRebind = true
    }

    /// 回到前台后主动重建监听端口并清理失效连接池，避免首次操作报“连接不上服务器”。
    func handleAppDidBecomeActive() {
        guard needsListenerRebind else { return }
        guard TVBoxNodeRuntime.listeningURL() != nil else {
            needsListenerRebind = false
            return
        }
        Task { @MainActor in
            _ = try? await self.rebindListenerIfRunning()
        }
    }

    /// 强制让运行中的内置 Node 服务关闭旧监听 socket 并重新监听新端口。
    func rebindListenerIfRunning() async throws -> String {
        if let existing = rebindTask {
            return try await existing.value
        }
        let task = Task { @MainActor [self] () throws -> String in
            defer { self.rebindTask = nil }
            guard TVBoxNodeRuntime.requestListenerRebind() else {
                self.needsListenerRebind = false
                return try await self.startAndAwaitListeningURL(allowedBundleURL: nil, replacingAllowlist: false)
            }
            let url = try await self.awaitListeningURL(timeoutSeconds: 10)
            self.needsListenerRebind = false
            SpiderGatewaySettings.useEmbeddedGateway(at: url, token: self.authenticationToken)
            NetworkManager.spiderGateway.flushConnections()
            return url
        }
        rebindTask = task
        return try await task.value
    }

    func ensureStarted(allowedBundleURL: String? = nil, replacingAllowlist: Bool = false) async throws -> String {
        if needsListenerRebind, TVBoxNodeRuntime.listeningURL() != nil {
            try updateRuntimeConfiguration(allowedBundleURL: allowedBundleURL, replacingAllowlist: replacingAllowlist)
            return try await rebindListenerIfRunning()
        }
        return try await startAndAwaitListeningURL(
            allowedBundleURL: allowedBundleURL,
            replacingAllowlist: replacingAllowlist
        )
    }

    private func updateRuntimeConfiguration(
        allowedBundleURL: String?,
        replacingAllowlist: Bool
    ) throws {
        guard FileManager.default.fileExists(atPath: entryPoint.path) else {
            throw MobileSpiderError.missingResources
        }
        let requestedURLs = Set(Self.allowedBundleURLs(for: allowedBundleURL))
        activeAllowedURLs = replacingAllowlist ? requestedURLs : activeAllowedURLs.union(requestedURLs)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let config = try JSONSerialization.data(withJSONObject: [
            "token": authenticationToken,
            "cloudConfig": CloudDriveCredentialStore.gatewayValues,
            "cacheRoot": cacheDirectory.path,
            "nodeBundleAllowedURLs": activeAllowedURLs.sorted(),
            "nodeBundleAllowChecksumRedirects": true
        ], options: [.sortedKeys])
        guard config.count <= 64 * 1024, let json = String(data: config, encoding: .utf8) else {
            throw MobileSpiderError.invalidConfiguration
        }
        TVBoxNodeRuntime.start(script: entryPoint.path, assetsDirectory: resourcesDirectory.path,
                              runtimeDirectory: cacheDirectory.path, configuration: json)
    }

    private func startAndAwaitListeningURL(
        allowedBundleURL: String?,
        replacingAllowlist: Bool
    ) async throws -> String {
        try updateRuntimeConfiguration(allowedBundleURL: allowedBundleURL, replacingAllowlist: replacingAllowlist)
        let url = try await awaitListeningURL(timeoutSeconds: 15)
        needsListenerRebind = false
        SpiderGatewaySettings.useEmbeddedGateway(at: url, token: authenticationToken)
        return url
    }

    private func awaitListeningURL(timeoutSeconds: Int) async throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let error = TVBoxNodeRuntime.startupError() {
                throw MobileSpiderError.startupFailed(error)
            }
            if let url = TVBoxNodeRuntime.listeningURL() {
                return url
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw MobileSpiderError.startupTimedOut
    }

    nonisolated static func allowedBundleURLs(for reference: String?) -> [String] {
        var values = [SourceBean.cloudPanBundleURL, SourceBean.cloudPanBundleURL + ".md5"]
        guard let reference, var url = URLComponents(
            string: reference.trimmingCharacters(in: .whitespacesAndNewlines)
        ), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return values }
        // Download credentials stay in the reference, outside the allowlist.
        url.user = nil
        url.password = nil
        url.fragment = nil
        if let value = url.url?.absoluteString { values.append(value) }
        if url.percentEncodedPath.lowercased().hasSuffix(".js.md5") {
            url.percentEncodedPath = String(url.percentEncodedPath.dropLast(4))
            if let value = url.url?.absoluteString { values.append(value) }
        }
        return Array(Set(values)).sorted()
    }
}

enum MobileSpiderError: LocalizedError {
    case missingResources
    case invalidConfiguration
    case startupFailed(String)
    case startupTimedOut

    var errorDescription: String? {
        switch self {
        case .missingResources: return "手机内置脚本组件不完整，请安装新版 IPA"
        case .invalidConfiguration: return "手机内置脚本配置过大或无效"
        case .startupFailed(let message): return message
        case .startupTimedOut: return "手机内置脚本引擎启动超时，请重新启动 App"
        }
    }
}
#endif

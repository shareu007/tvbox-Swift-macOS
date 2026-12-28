import SwiftUI
import ImageIO

#if os(macOS)
import AppKit
#endif

/// 配置键定义 - 对应 Android 版 HawkConfig.java
struct HawkConfig {
    static let API_URL = "api_url"
    static let HOME_API = "home_api"
    static let HOME_REC = "home_rec"
    static let PLAY_TYPE = "play_type"
    static let PLAY_TYPE_VOD = "play_type_vod"
    static let PLAY_TYPE_LIVE = "play_type_live"
    static let DOH_URL = "doh_url"
    static let SEARCH_VIEW = "search_view"
    static let LIVE_API_URL = "live_api_url"
    static let PARSE_WEBVIEW = "parse_webview"
    static let IJK_CODEC = "ijk_codec"
    static let RENDER_TYPE = "render_type"
    static let PLAY_SCALE = "play_scale"
    static let PLAY_SPEED = "play_speed"
    static let PLAY_VOLUME = "play_volume"
    static let PLAY_DECODE_MODE = "play_decode_mode"
    static let PLAY_VLC_BUFFER_MODE = "play_vlc_buffer_mode"
    static let PLAY_TIME_STEP = "play_time_step"
    static let PLAY_PIP_ENABLED = "play_pip_enabled"
    static let HOME_REC_STYLE = "home_rec_style"
    static let HISTORY_NUM = "history_num"
    static let SEARCH_HISTORY = "search_history"
    static let SPIDER_GATEWAY_URL = "spider_gateway_url"
    static let SPIDER_GATEWAY_TOKEN = "spider_gateway_token"
}

/// 仅用于错误提示和日志展示，避免把 URL 中的凭据直接暴露给用户。
enum SensitiveURLRedactor {
    private static let sensitiveQueryNames: Set<String> = [
        "accesskey", "accesstoken", "apikey", "auth", "authorization",
        "code", "cookie", "credential", "key", "password", "passwd", "pwd",
        "secret", "session", "sessionid", "sig", "sign", "signature", "ticket",
        "token", "xamzcredential", "xamzsignature"
    ]
    private static let sensitiveQueryFragments = [
        "auth", "cookie", "credential", "password", "secret", "session",
        "signature", "token"
    ]

    static func redact(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorityRedacted = redactAuthority(in: trimmed)
        guard var components = URLComponents(string: authorityRedacted) else {
            return authorityRedacted
        }

        var changed = authorityRedacted != trimmed
        if components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
            changed = true
        }
        if let items = components.queryItems {
            let redactedItems = items.map { item -> URLQueryItem in
                let normalizedName = item.name
                    .lowercased()
                    .filter { $0.isLetter }
                guard isSensitiveQueryName(normalizedName), item.value != nil else {
                    return item
                }
                changed = true
                return URLQueryItem(name: item.name, value: "REDACTED")
            }
            components.queryItems = redactedItems
        }
        if components.fragment != nil {
            components.fragment = nil
            changed = true
        }
        return changed ? (components.string ?? authorityRedacted) : trimmed
    }

    static func containsSensitiveData(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return redact(trimmed) != trimmed
    }

    private static func isSensitiveQueryName(_ normalizedName: String) -> Bool {
        sensitiveQueryNames.contains(normalizedName)
            || sensitiveQueryFragments.contains(where: normalizedName.contains)
    }

    private static func redactAuthority(in value: String) -> String {
        guard let schemeRange = value.range(of: "://") else { return value }
        let authorityStart = schemeRange.upperBound
        let suffix = value[authorityStart...]
        let authorityEnd = suffix.firstIndex(where: { "/?#".contains($0) }) ?? value.endIndex
        let authority = value[authorityStart..<authorityEnd]
        guard let atIndex = authority.lastIndex(of: "@") else { return value }
        return String(value[..<authorityStart]) + String(value[value.index(after: atIndex)...])
    }
}

/// 通用 Swift 扩展
extension String {
    /// 移除 HTML 标签
    var stripHTML: String {
        replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    /// 是否为有效 URL
    var isValidURL: Bool {
        guard let url = URL(string: self) else { return false }
        return url.scheme == "http" || url.scheme == "https"
    }
}

extension Date {
    /// 格式化日期显示
    var displayString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM/dd HH:mm"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: self)
    }
    
    var timeString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: self)
    }
    
    /// 首页日期显示
    var homeDateString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd EEEE HH:mm:ss"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: self)
    }
}

extension Int {
    /// 播放时长格式化
    var durationString: String {
        let hours = self / 3600
        let minutes = (self % 3600) / 60
        let seconds = self % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

extension Double {
    /// 播放时长格式化
    var durationString: String {
        Int(self).durationString
    }
}

// MARK: - Design System (Merged from DesignSystem.swift)

struct AppTheme {
    static let primaryGradient = LinearGradient(
        colors: [
            Color("ThemeGradientStart"),
            Color("ThemeGradientMiddle"),
            Color("ThemeGradientEnd")
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    
    static let accentGradient = LinearGradient(
        colors: [.orange, .red],
        startPoint: .leading,
        endPoint: .trailing
    )
    
    static let background = Color("ThemeBackground")
    static let glassBackgroud = Color.primary.opacity(0.1)
    static let cardRadius: CGFloat = 16
    static let glassRadius: CGFloat = 20
}

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (1, 1, 1, 0)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

// 玻璃拟态基础组件
struct GlassBackground: ViewModifier {
    var cornerRadius: CGFloat = AppTheme.glassRadius
    
    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .background(.ultraThinMaterial)
            #else
            .background(VisualEffectView().opacity(0.85))
            #endif
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(Color.primary.opacity(0.15), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.3), radius: 10, x: 0, y: 5)
    }
}

#if os(macOS)
struct VisualEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .withinWindow
        view.state = .active
        view.material = .underWindowBackground
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
#endif

extension View {
    func glassCard(cornerRadius: CGFloat = AppTheme.glassRadius) -> some View {
        self.modifier(GlassBackground(cornerRadius: cornerRadius))
    }
}

// MARK: - Image URL

extension URL {
    /// 统一解析海报 URL，处理协议缺失和已知防盗链域名
    static func posterURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        
        var absolute = trimmed
        if absolute.hasPrefix("//") {
            absolute = "https:\(absolute)"
        }
        
        guard let originalURL = URL(string: absolute),
              ["http", "https"].contains(originalURL.scheme?.lowercased() ?? ""),
              let host = originalURL.host?.lowercased() else {
            return nil
        }
        
        // 部分源图片域名有防盗链，直接访问会 403，走代理兜底
        if host == "img.picbf.com",
           !SensitiveURLRedactor.containsSensitiveData(absolute) {
            var components = URLComponents(string: "https://images.weserv.nl/")
            components?.queryItems = [URLQueryItem(name: "url", value: absolute)]
            return components?.url
        }
        
        return originalURL
    }
}

// MARK: - Cached Async Image

/// 自定义异步图片加载组件
/// AsyncImage 不支持自定义 header，许多图片服务器需要 Referer/User-Agent 才能正常返回图片
/// 此组件通过自定义 URLSession 发起请求，解决海报永远加载不出来的问题
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder
    
    @State private var loaded: (url: URL, image: PlatformImage)?
    
    init(
        url: URL?,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.content = content
        self.placeholder = placeholder
    }
    
    private var currentImage: PlatformImage? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return ImageCache.shared.get(for: url)
    }

    var body: some View {
        Group {
            if let image = currentImage {
                #if os(macOS)
                content(Image(nsImage: image))
                #else
                content(Image(uiImage: image))
                #endif
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            await loadImage()
        }
        // 不在 onDisappear 清空已加载图片：列表滚动复用时会闪回占位图。
        // 内存由 ImageCache(NSCache) 在压力下自动回收，@State 随视图身份释放。
    }
    
    private func loadImage() async {
        guard let url = url else {
            loaded = nil
            return
        }
        
        if let cached = ImageCache.shared.get(for: url) {
            loaded = (url, cached)
            return
        }
        
        do {
            let image = try await ImageLoader.shared.load(url: url)
            guard !Task.isCancelled else { return }
            ImageCache.shared.set(image, for: url)
            loaded = (url, image)
        } catch {
            guard !Task.isCancelled else { return }
            if loaded?.url == url { loaded = nil }
        }
    }
}

// MARK: - Platform Image Type
#if os(macOS)
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

// MARK: - Image Loader

/// 使用自定义 URLSession 加载图片，支持自定义请求头
@MainActor
final class ImageLoader {
    static let shared = ImageLoader()

    private static let memoryCacheCapacity = 12 * 1024 * 1024
    private static let diskCacheCapacity = 120 * 1024 * 1024
    static let maximumImagePayloadBytes = 20 * 1024 * 1024
    
    private let session: URLSession
    private let urlCache: URLCache
    private let thumbnailMaxPixelSize: CGFloat = 420
    private var inFlightLoads: [URL: InFlightLoad] = [:]
    private var recentFailures: [URL: (error: ImageLoadError, date: Date)] = [:]

    private struct InFlightLoad {
        let id: UUID
        let task: Task<PlatformImage, Error>
        var waiters: Int
    }
    
    private static let failureCooldown: TimeInterval = 30
    private static let maxFailureEntries = 256
    
    init(configuration: URLSessionConfiguration = .default) {
        let config = (configuration.copy() as? URLSessionConfiguration) ?? configuration
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpMaximumConnectionsPerHost = 6
        let cache = Self.makeURLCache()
        config.urlCache = cache
        config.requestCachePolicy = .useProtocolCachePolicy
        self.urlCache = cache
        self.session = URLSession(configuration: config)
    }

    static func imageCacheDirectory(fileManager: FileManager = .default) throws -> URL {
        try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("TVBox/ImageCache", isDirectory: true)
    }

    private static func makeURLCache(fileManager: FileManager = .default) -> URLCache {
        do {
            let directory = try imageCacheDirectory(fileManager: fileManager)
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: nil
            )
            return URLCache(
                memoryCapacity: memoryCacheCapacity,
                diskCapacity: diskCacheCapacity,
                diskPath: directory.path
            )
        } catch {
            return URLCache(
                memoryCapacity: memoryCacheCapacity,
                diskCapacity: 0,
                diskPath: nil
            )
        }
    }
    
    private static let maxImageRetries = 1
    private static let imageRetryDelay: TimeInterval = 1.0
    
    /// CatVod may return a desktop client's virtual imageProxy URL. Fetch its
    /// original image ourselves instead of depending on that client's listener.
    static func makeImageRequest(url: URL) throws -> URLRequest {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw ImageLoadError.invalidURL
        }
        var imageURL = url
        var sourceHeaders: [String: String] = [:]
        let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if url.path == "/imageProxy", ["localhost", "127.0.0.1", "::1"].contains(host ?? "") {
            guard url.user == nil, url.password == nil,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let items = components.queryItems, items.count <= 16,
                  items.filter({ $0.name == "url" }).count == 1,
                  items.filter({ $0.name == "customHeaders" }).count <= 1,
                  let address = items.first(where: { $0.name == "url" })?.value,
                  address.utf8.count <= 8192, let target = URL(string: address),
                  ["http", "https"].contains(target.scheme?.lowercased() ?? ""),
                  target.host != nil else { throw ImageLoadError.invalidURL }
            let targetHost = target.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard !(target.path == "/imageProxy" && ["localhost", "127.0.0.1", "::1"].contains(targetHost ?? "")) else {
                throw ImageLoadError.invalidURL
            }
            imageURL = target
            if let rawHeaders = items.first(where: { $0.name == "customHeaders" })?.value {
                guard rawHeaders.utf8.count <= 32_768,
                      let data = rawHeaders.data(using: .utf8),
                      let headers = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                    throw ImageLoadError.invalidURL
                }
                sourceHeaders = SourceSubtitleParser.safeHeaders(headers)
            }
        }
        let prepared: (url: URL, authorization: String?)
        do {
            prepared = try NetworkManager.prepareURL(from: imageURL.absoluteString)
        } catch {
            throw ImageLoadError.invalidURL
        }
        var request = URLRequest(url: prepared.url)
        request.httpMethod = "GET"
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        if let host = prepared.url.host {
            request.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        }
        for (name, value) in sourceHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let authorization = prepared.authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func load(url: URL) async throws -> PlatformImage {
        let request = try Self.makeImageRequest(url: url)
        try Task.checkCancellation()

        let now = Date()
        if let failure = recentFailures[url] {
            if now.timeIntervalSince(failure.date) < Self.failureCooldown {
                throw failure.error
            }
            recentFailures.removeValue(forKey: url)
        }

        let loadID: UUID
        let loadTask: Task<PlatformImage, Error>
        if var existing = inFlightLoads[url] {
            existing.waiters += 1
            inFlightLoads[url] = existing
            loadID = existing.id
            loadTask = existing.task
        } else {
            let id = UUID()
            let task = Task { @MainActor in
                try await self.performLoad(request: request)
            }
            inFlightLoads[url] = InFlightLoad(id: id, task: task, waiters: 1)
            loadID = id
            loadTask = task
        }

        do {
            let image = try await withTaskCancellationHandler {
                try await loadTask.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelWaiter(for: url, id: loadID)
                }
            }
            finishInFlight(for: url, id: loadID)
            try Task.checkCancellation()
            return image
        } catch {
            finishInFlight(for: url, id: loadID)
            try Task.checkCancellation()
            if let imageError = error as? ImageLoadError, Self.shouldCacheFailure(imageError) {
                recordFailure(imageError, for: url)
            }
            throw error
        }
    }

    private func cancelWaiter(for url: URL, id: UUID) {
        guard var entry = inFlightLoads[url], entry.id == id else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            inFlightLoads.removeValue(forKey: url)
            entry.task.cancel()
        } else {
            inFlightLoads[url] = entry
        }
    }

    private func finishInFlight(for url: URL, id: UUID) {
        guard let entry = inFlightLoads[url], entry.id == id else { return }
        inFlightLoads.removeValue(forKey: url)
    }

    private func recordFailure(_ error: ImageLoadError, for url: URL) {
        if recentFailures.count >= Self.maxFailureEntries, recentFailures[url] == nil {
            let now = Date()
            recentFailures = recentFailures.filter { now.timeIntervalSince($0.value.date) < Self.failureCooldown }
            if recentFailures.count >= Self.maxFailureEntries,
               let oldest = recentFailures.min(by: { $0.value.date < $1.value.date })?.key {
                recentFailures.removeValue(forKey: oldest)
            }
        }
        recentFailures[url] = (error, Date())
    }

    private static func shouldCacheFailure(_ error: ImageLoadError) -> Bool {
        switch error {
        case .invalidURL, .invalidData, .responseTooLarge:
            return true
        case .httpError(let statusCode):
            return !isRetryableImageError(error, statusCode: statusCode)
        }
    }

    private func performLoad(request: URLRequest) async throws -> PlatformImage {
        var lastError: Error = ImageLoadError.invalidData
        let totalAttempts = Self.maxImageRetries + 1
        
        for attempt in 0..<totalAttempts {
            do {
                try Task.checkCancellation()
                
                let requestDelegate = ProtectedRequestDelegate(
                    originalURL: request.url,
                    maximumResponseBytes: Self.maximumImagePayloadBytes
                )
                let data: Data
                let response: URLResponse
                do {
                    (data, response) = try await session.data(
                        for: request,
                        delegate: requestDelegate
                    )
                } catch {
                    if requestDelegate.didRejectOversizedResponse {
                        throw ImageLoadError.responseTooLarge
                    }
                    throw error
                }
                
                if let httpResponse = response as? HTTPURLResponse,
                   !(200...299).contains(httpResponse.statusCode) {
                    let error = ImageLoadError.httpError(httpResponse.statusCode)
                    if Self.isRetryableImageError(error, statusCode: httpResponse.statusCode),
                       attempt < totalAttempts - 1 {
                        lastError = error
                        try await Task.sleep(nanoseconds: UInt64(Self.imageRetryDelay * 1_000_000_000))
                        continue
                    }
                    throw error
                }

                try Self.validateImagePayload(
                    expectedContentLength: response.expectedContentLength,
                    actualByteCount: data.count
                )
                
                let maxPixelSize = thumbnailMaxPixelSize
                guard let image = try await Self.decodeImage(
                    data: data,
                    maxPixelSize: maxPixelSize
                ) else {
                    throw ImageLoadError.invalidData
                }
                
                return image
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if error.isNetworkConnectionError && attempt < totalAttempts - 1 {
                    try await Task.sleep(nanoseconds: UInt64(Self.imageRetryDelay * 1_000_000_000))
                    continue
                }
                throw error
            }
        }
        
        throw lastError
    }
    
    private static func isRetryableImageError(_ error: Error, statusCode: Int) -> Bool {
        [408, 429, 500, 502, 503, 504].contains(statusCode)
    }
    
    var cacheUsage: (memory: Int, disk: Int) {
        (urlCache.currentMemoryUsage, urlCache.currentDiskUsage)
    }
    
    func clearCache() {
        urlCache.removeAllCachedResponses()
        recentFailures.removeAll()
    }

    static func validateImagePayload(
        expectedContentLength: Int64,
        actualByteCount: Int
    ) throws {
        if expectedContentLength > Int64(maximumImagePayloadBytes)
            || actualByteCount > maximumImagePayloadBytes {
            throw ImageLoadError.responseTooLarge
        }
    }
    
    private static func decodeImage(
        data: Data,
        maxPixelSize: CGFloat
    ) async throws -> PlatformImage? {
        let decodeTask = Task.detached(priority: .utility) { () -> SendableCGImage? in
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPixelSize.rounded(.up))),
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard !Task.isCancelled,
                  let image = CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    options as CFDictionary
                  ) else {
                return nil
            }
            return SendableCGImage(value: image)
        }
        let decoded = await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
        try Task.checkCancellation()

        if let cgImage = decoded?.value {
            #if os(macOS)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            #else
            return UIImage(cgImage: cgImage)
            #endif
        }

        return PlatformImage(data: data)
    }
}

private struct SendableCGImage: @unchecked Sendable {
    let value: CGImage
}

enum ImageLoadError: Error {
    case invalidURL
    case httpError(Int)
    case invalidData
    case responseTooLarge
}

// MARK: - Image Memory Cache

/// 简单的内存缓存，避免重复下载
@MainActor
final class ImageCache {
    static let shared = ImageCache()
    
    private let cache = NSCache<NSURL, PlatformImage>()
    
    private init() {
        cache.countLimit = 120
        cache.totalCostLimit = 40 * 1024 * 1024
    }
    
    func get(for url: URL) -> PlatformImage? {
        cache.object(forKey: url as NSURL)
    }
    
    func set(_ image: PlatformImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL, cost: image.memoryCost)
    }
    
    func clear() {
        cache.removeAllObjects()
    }
}

#if os(macOS)
extension NSImage {
    var memoryCost: Int {
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return 1 }
        return cgImage.bytesPerRow * cgImage.height
    }
}
#else
extension UIImage {
    var memoryCost: Int {
        if let cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        let pixelWidth = size.width * scale
        let pixelHeight = size.height * scale
        return max(1, Int(pixelWidth * pixelHeight * 4))
    }
}
#endif

// MARK: - Selection Modal

/// 通用选择对话框 - 重新设计的玻璃拟态样式
struct SelectionModal<Item: Identifiable & Equatable>: View {
    let title: String
    let icon: String // SF Symbol 名称
    let items: [Item]
    let selectedItem: Item?
    let itemTitle: (Item) -> String
    let onSelect: (Item) -> Void
    let onCancel: () -> Void
    
    // 动画状态
    @State private var animateIn = false
    @State private var hoverItemId: Item.ID? = nil
    
    var body: some View {
        ZStack {
            // 背景遮罩
            Color.black.opacity(0.4)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        animateIn = false
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        onCancel()
                    }
                }
                .ignoresSafeArea()
            
            VStack(spacing: 0) {
                // 顶部图标 & 标题
                VStack(spacing: 16) {
                    ZStack {
                        // 动态光晕背景
                        Circle()
                            .fill(LinearGradient(colors: [.orange, .red], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 56, height: 56)
                            .blur(radius: 20)
                            .opacity(0.4)
                        
                        // 主图标
                        Image(systemName: icon)
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(.primary)
                            .frame(width: 64, height: 64)
                            .background(
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(Color.primary.opacity(0.12))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 18)
                                            .stroke(Color.primary.opacity(0.2), lineWidth: 0.5)
                                    )
                            )
                            .shadow(color: Color.black.opacity(0.25), radius: 8, x: 0, y: 4)
                    }
                    .padding(.top, 28)
                    
                    Text(title)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.primary)
                }
                .padding(.bottom, 24)
                
                // 选项列表
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach(items) { item in
                            Button {
                                withAnimation(.easeInOut(duration: 0.1)) {
                                    onSelect(item)
                                }
                            } label: {
                                HStack(spacing: 16) {
                                    Text(itemTitle(item))
                                        .font(.system(size: 15, weight: item == selectedItem ? .semibold : .medium))
                                        .foregroundColor(item == selectedItem ? .primary : .secondary)
                                    
                                    Spacer()
                                    
                                    if item == selectedItem {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.orange)
                                            .font(.system(size: 18))
                                            .shadow(color: Color.orange.opacity(0.4), radius: 4)
                                    } else {
                                        Circle()
                                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1.5)
                                            .frame(width: 18, height: 18)
                                    }
                                }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 14)
                                .background(
                                    RoundedRectangle(cornerRadius: 14)
                                        .fill(selectionBackground(item: item))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(selectionStroke(item: item), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .onHover { isHovering in
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    hoverItemId = isHovering ? item.id : nil
                                }
                            }
                            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: hoverItemId)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                }
                .frame(maxHeight: 320)
                
                Divider()
                    .background(Color.primary.opacity(0.1))
                    .padding(.horizontal, 24)
                
                // 取消按钮
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        animateIn = false
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        onCancel()
                    }
                } label: {
                    Text("取消")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
            }
            .frame(width: 300)
            .glassCard(cornerRadius: 28)
            .scaleEffect(animateIn ? 1 : 0.9)
            .opacity(animateIn ? 1 : 0)
            .shadow(color: Color.black.opacity(0.5), radius: 40, x: 0, y: 20)
        }
        .onAppear {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
                animateIn = true
            }
        }
    }
    
    private func selectionBackground(item: Item) -> Color {
        if item == selectedItem {
            return Color.orange.opacity(0.2)
        } else if item.id == hoverItemId {
            return Color.primary.opacity(0.1)
        } else {
            return Color.primary.opacity(0.04)
        }
    }
    
    private func selectionStroke(item: Item) -> Color {
        if item == selectedItem {
            return Color.orange.opacity(0.6)
        } else if item.id == hoverItemId {
            return Color.primary.opacity(0.2)
        } else {
            return Color.clear
        }
    }
}

// 模拟扩展
extension Int: @retroactive Identifiable {
    public var id: Int { self }
}

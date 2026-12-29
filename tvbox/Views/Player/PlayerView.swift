import SwiftUI
import AVKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 跨平台播放器：使用无原生控件的 AVPlayerLayer（iOS / macOS 均支持自定义控制栏与系统画中画）。
struct PlatformVideoPlayer: View {
    let player: AVPlayer
    var pictureInPicture: SystemPictureInPictureController? = nil
    
    var body: some View {
        #if os(macOS)
        MacOSPlayerView(player: player, pictureInPicture: pictureInPicture)
        #else
        IOSPlayerView(player: player, pictureInPicture: pictureInPicture)
        #endif
    }
}

#if os(iOS)
private struct IOSPlayerView: UIViewRepresentable {
    let player: AVPlayer
    var pictureInPicture: SystemPictureInPictureController?

    final class Coordinator {
        var pictureInPicture: SystemPictureInPictureController?
        init(pictureInPicture: SystemPictureInPictureController?) {
            self.pictureInPicture = pictureInPicture
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(pictureInPicture: pictureInPicture)
    }

    func makeUIView(context: Context) -> AVPlayerLayerUIView {
        let view = AVPlayerLayerUIView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        pictureInPicture?.attach(to: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: AVPlayerLayerUIView, context: Context) {
        context.coordinator.pictureInPicture = pictureInPicture
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        pictureInPicture?.attach(to: uiView.playerLayer)
    }

    static func dismantleUIView(_ uiView: AVPlayerLayerUIView, coordinator: Coordinator) {
        if coordinator.pictureInPicture?.isActive != true {
            coordinator.pictureInPicture?.detach(from: uiView.playerLayer)
            uiView.playerLayer.player = nil
        }
    }
}

private final class AVPlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
#endif

#if os(macOS)
private struct MacOSPlayerView: NSViewRepresentable {
    let player: AVPlayer
    var pictureInPicture: SystemPictureInPictureController?

    final class Coordinator {
        var pictureInPicture: SystemPictureInPictureController?
        init(pictureInPicture: SystemPictureInPictureController?) {
            self.pictureInPicture = pictureInPicture
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(pictureInPicture: pictureInPicture)
    }

    func makeNSView(context: Context) -> AVPlayerLayerNSView {
        let view = AVPlayerLayerNSView(frame: .zero)
        view.playerLayer.player = player
        pictureInPicture?.attach(to: view.playerLayer)
        return view
    }

    func updateNSView(_ nsView: AVPlayerLayerNSView, context: Context) {
        context.coordinator.pictureInPicture = pictureInPicture
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
        pictureInPicture?.attach(to: nsView.playerLayer)
    }

    static func dismantleNSView(_ nsView: AVPlayerLayerNSView, coordinator: Coordinator) {
        if coordinator.pictureInPicture?.isActive != true {
            coordinator.pictureInPicture?.detach(from: nsView.playerLayer)
            nsView.playerLayer.player = nil
        }
    }
}

private final class AVPlayerLayerNSView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        playerLayer.frame = bounds
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
#endif

#if os(iOS)
/// 跳转后可能先读到目标时间，再收到旧的解码时间。正常采样继续通过，
/// 短暂的异常读数不进入进度条和观看记录。新的手动跳转会重建此窗口。
struct SeekProgressWindow {
    private(set) var lastSeconds: Double
    private var lastAdvance: TimeInterval
    private let deadline: TimeInterval

    init(seconds: Double, now: TimeInterval) {
        lastSeconds = seconds
        lastAdvance = now
        deadline = now + 3
    }

    func expired(at now: TimeInterval) -> Bool { now >= deadline }

    mutating func heldTime(for sample: Double, now: TimeInterval) -> Double? {
        guard !expired(at: now) else { return nil }
        // 最高 2 倍速，额外允许播放器的时间采样间隔和调度误差。
        let maxAdvance = max(0, now - lastAdvance) * 2 + 1
        guard sample.isFinite, sample >= lastSeconds, sample - lastSeconds <= maxAdvance else {
            return lastSeconds
        }
        if sample > lastSeconds {
            lastSeconds = sample
            lastAdvance = now
        }
        return nil
    }
}

/// 相对跳转以尚未完成的目标为基准。只有最新一次请求可以提交实际时间。
@MainActor
final class SystemPlayerSeeker {
    private struct Request {
        let id = UUID()
        let seconds: Double
        let completion: () -> Void
    }

    private weak var owner: AVPlayer?
    private weak var item: AVPlayerItem?
    private var latest: Request?
    private var activeID: UUID?
    private var timeout: Task<Void, Never>?
    private var settling: SeekProgressWindow?

    func displayedTarget(for player: AVPlayer, sample: Double) -> Double? {
        guard owner === player, let item, item === player.currentItem else { return nil }
        if let latest { return latest.seconds }
        let now = ProcessInfo.processInfo.systemUptime
        if settling?.expired(at: now) == true { settling = nil }
        return settling?.heldTime(for: sample, now: now)
    }

    func pendingTarget(for player: AVPlayer) -> Double? {
        guard owner === player, let item, item === player.currentItem else { return nil }
        return latest?.seconds
    }

    func seek(_ player: AVPlayer, by offset: Double, completion: @escaping () -> Void) {
        let current = player.currentTime().seconds
        let base = displayedTarget(for: player, sample: current) ?? current
        seek(player, to: base + offset, completion: completion)
    }

    func seek(_ player: AVPlayer, to seconds: Double, completion: @escaping () -> Void) {
        guard seconds.isFinite, let item = player.currentItem, item.status != .failed else { return }
        let duration = item.duration.seconds
        let target = min(max(seconds, 0), duration.isFinite && duration > 0 ? duration : Double.infinity)
        if owner !== player || self.item !== item {
            activeID = nil
            owner = player
            self.item = item
        }
        latest = Request(seconds: target, completion: completion)
        settling = nil
        if let activeID {
            // 正在定位时只保留最后一次操作。旧请求若迟迟不返回，主动发出新目标。
            scheduleTimeout(for: activeID, after: .milliseconds(300))
        } else {
            issueLatest(on: player)
        }
    }

    private func issueLatest(on player: AVPlayer) {
        guard let latest else { return }
        let id = latest.id
        activeID = id
        scheduleTimeout(for: id, after: .seconds(3))
        let time = CMTime(seconds: latest.seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                self?.finish(id, finished: finished)
            }
        }
    }

    private func scheduleTimeout(for id: UUID, after delay: Duration) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finish(id, finished: false)
        }
    }

    private func finish(_ id: UUID, finished: Bool) {
        guard activeID == id, let latest else { return }
        timeout?.cancel()
        timeout = nil
        activeID = nil
        guard let owner, let item, owner.currentItem === item else {
            self.latest = nil
            return
        }
        if latest.id != id {
            issueLatest(on: owner)
            return
        }
        self.latest = nil
        if finished {
            settling = SeekProgressWindow(seconds: latest.seconds, now: ProcessInfo.processInfo.systemUptime)
        }
        // 中断或超时也要回读真实位置，不能把预览值存为历史进度。
        latest.completion()
    }
}

/// 拖动期间只有手指更新预览，松手后只提交一次绝对时间。
struct PlayerProgressBar: View {
    let current: Double
    let duration: Double
    @Binding var editing: Bool
    let wakeUpControls: () -> Void
    let seek: (Double) -> Void
    @GestureState private var preview: Double?
    private static let thumbRadius: CGFloat = 8

    static func target(at x: CGFloat, width: CGFloat, duration: Double) -> Double? {
        let span = width - 2 * thumbRadius
        guard duration.isFinite, duration > 0, span.isFinite, span > 0, x.isFinite else { return nil }
        let fraction = min(max((x - thumbRadius) / span, 0), 1)
        return Double(fraction) * duration
    }

    var body: some View {
        let valid = duration.isFinite && duration > 0
        let upper = valid ? duration : 1
        let sampled = current.isFinite ? max(0, current) : 0
        let displayed = valid ? min(preview ?? sampled, duration) : sampled
        HStack(spacing: 8) {
            Text(displayed.durationString)
                .frame(minWidth: upper >= 3600 ? 52 : 32, alignment: .trailing)
            GeometryReader { proxy in
                let width = proxy.size.width
                let radius = Self.thumbRadius
                let offset = valid ? max(0, width - 2 * radius) * CGFloat(displayed / upper) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.3)).frame(height: 4)
                    Capsule().fill(.white).frame(width: radius + offset, height: 4)
                    Circle().fill(.white).frame(width: 2 * radius, height: 2 * radius)
                        .offset(x: offset)
                }
                .frame(width: width, height: proxy.size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .updating($preview) { value, state, _ in
                            state = Self.target(at: value.location.x, width: width, duration: duration)
                        }
                        .onEnded { value in
                            // 直接使用松手坐标，避免第二次操作读到上次拖动的预览值。
                            if let seconds = Self.target(at: value.location.x, width: width, duration: duration) {
                                seek(seconds)
                            }
                            wakeUpControls()
                        }
                )
            }
            .frame(height: 32)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放进度")
            .accessibilityValue(displayed.durationString)
            .accessibilityAdjustableAction { direction in
                guard valid else { return }
                switch direction {
                case .increment: seek(min(displayed + 10, duration))
                case .decrement: seek(max(displayed - 10, 0))
                @unknown default: return
                }
                wakeUpControls()
            }
            .disabled(!valid)
            Text(valid ? duration.durationString : "--:--").opacity(0.5)
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .foregroundColor(.white)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .transaction { $0.animation = nil }
        .onChange(of: preview != nil) { _, active in
            editing = active
            wakeUpControls()
        }
        .onDisappear { editing = false }
    }
}
#endif

/// 系统播放器会话控制器：用于在页面内联与全屏视图间复用同一 AVPlayer，避免重复拉流
@MainActor
final class SystemPlayerSessionController: ObservableObject {
    let subtitles = SystemSubtitleController()
    let pictureInPicture = SystemPictureInPictureController()
    #if os(iOS)
    let seeker = SystemPlayerSeeker()
    #endif
    var isActuallyPlaying: Bool { player?.timeControlStatus == .playing }
    fileprivate var player: AVPlayer?
    fileprivate var mediaURLString: String?
    fileprivate var mediaHeaders: [String: String] = [:]

    #if DEBUG
    var playerForTesting: AVPlayer? { player }
    #endif
    
    func setPlayer(_ newPlayer: AVPlayer, urlString: String, headers: [String: String]) {
        pictureInPicture.cancelDeferredStop()
        if player !== newPlayer {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }
        player = newPlayer
        mediaURLString = urlString
        mediaHeaders = headers
    }

    #if os(iOS)
    func pauseForInactivity() {
        guard !pictureInPicture.isActive else { return }
        player?.pause()
    }
    #endif

    /// 退出详情页时若正在画中画播放，保留播放器直到画中画结束再释放。
    func stopIfNotInPictureInPicture() {
        if pictureInPicture.deferStopUntilPictureInPictureEnds({ [weak self] in
            self?.stop()
        }) {
            return
        }
        stop()
    }
    
    func stop() {
        pictureInPicture.reset()
        subtitles.reset()
        let stoppingPlayer = player
        player?.pause()
        player = nil
        mediaURLString = nil
        mediaHeaders = [:]
        // AVPlayer.replaceCurrentItem(with: nil) 在播放网络流时会同步阻塞主线程数秒。
        // 将其移到后台执行，闭包持有 AVPlayer 强引用防止提前 dealloc。
        if let stoppingPlayer {
            DispatchQueue.global(qos: .utility).async {
                stoppingPlayer.replaceCurrentItem(with: nil)
            }
        }
    }
}

/// 视频播放器组件 - 对应 Android 版 PlayFragment
struct PlayerView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var sourceSubtitles: [SourceSubtitle] = []
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var isFullScreen: Bool = false
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var systemController: SystemPlayerSessionController? = nil
    var vlcController: VLCPlayerController? = nil
    var mpvController: MPVPlayerController? = nil
    @AppStorage(HawkConfig.PLAY_TYPE_VOD) private var vodPlayTypeRaw = -1
    @AppStorage(HawkConfig.PLAY_TYPE) private var legacyPlayTypeRaw = PlayerEngine.system.rawValue
    
    private var selectedEngine: PlayerEngine {
        let defaults = UserDefaults.standard
        let rawValue: Int
        if defaults.object(forKey: HawkConfig.PLAY_TYPE_VOD) != nil {
            rawValue = vodPlayTypeRaw
        } else if defaults.object(forKey: HawkConfig.PLAY_TYPE) != nil {
            rawValue = legacyPlayTypeRaw
        } else {
            rawValue = PlayerEngine.system.rawValue
        }
        return OfflinePlaybackPolicy.engine(for: URL(string: urlString), preferred: PlayerEngine.fromStoredValue(rawValue))
    }
    
    #if os(iOS)
    @Environment(\.playbackTabActive) private var tabActive
    #endif

    var body: some View {
        #if os(iOS)
        // 隐藏标签页上的异步解析即使完成，也不能在后台创建新的播放实例。
        Group {
            if tabActive {
                engineContent
            } else {
                Color.black
            }
        }
        .onChange(of: tabActive) { _, active in
            if !active {
                systemController?.pauseForInactivity()
                vlcController?.suspendForNavigation()
            }
        }
        #else
        engineContent
        #endif
    }

    private var engineContent: some View {
        Group {
            switch selectedEngine {
            case .system:
                AVPlayerContentView(
                    urlString: urlString,
                    headers: headers,
                    sourceSubtitles: sourceSubtitles,
                    startPosition: startPosition,
                    onProgressChanged: onProgressChanged,
                    onPlaybackEnded: onPlaybackEnded,
                    onToggleFullScreen: onToggleFullScreen,
                    isFullScreen: isFullScreen,
                    canPlayNext: canPlayNext,
                    onPlayNext: onPlayNext,
                    sharedController: systemController
                )
            case .mpv:
                #if os(macOS) && canImport(Libmpv)
                MPVPlayerView(urlString: urlString, headers: headers, sourceSubtitles: sourceSubtitles, startPosition: startPosition,
                              onProgressChanged: onProgressChanged, onPlaybackEnded: onPlaybackEnded,
                              onToggleFullScreen: onToggleFullScreen, canPlayNext: canPlayNext,
                              onPlayNext: onPlayNext, sharedController: mpvController)
                #else
                Text("当前平台暂不支持 mpv")
                #endif
            case .vlc:
                VLCVodPlayerView(
                    urlString: urlString,
                    headers: headers,
                    sourceSubtitles: sourceSubtitles,
                    startPosition: startPosition,
                    onProgressChanged: onProgressChanged,
                    onPlaybackEnded: onPlaybackEnded,
                    onToggleFullScreen: onToggleFullScreen,
                    isFullScreen: isFullScreen,
                    canPlayNext: canPlayNext,
                    onPlayNext: onPlayNext,
                    sharedController: vlcController
                )
            }
        }
        .overlay(alignment: .topTrailing) {
            #if os(macOS) && canImport(Libmpv)
            if selectedEngine != .mpv, !sourceSubtitles.isEmpty {
                Button {
                    vodPlayTypeRaw = PlayerEngine.mpv.rawValue
                } label: {
                    Label("此源有 \(sourceSubtitles.count) 份外挂字幕 · 使用 mpv", systemImage: "captions.bubble")
                        .font(.caption)
                        .padding(8)
                        .background(.black.opacity(0.75), in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(12)
            }
            #endif
        }
        .environment(\.colorScheme, .dark)
        .id(selectedEngine.rawValue)
        .onAppear {
            if selectedEngine != .system {
                systemController?.stop()
            }
            if selectedEngine != .mpv { mpvController?.stop() }
            if selectedEngine != .vlc {
                vlcController?.stop()
            }
        }
        .onChange(of: selectedEngine) { _, newValue in
            if newValue != .system {
                systemController?.stop()
            }
            if newValue != .mpv { mpvController?.stop() }
            if newValue != .vlc {
                vlcController?.stop()
            }
        }
    }
}

/// 基于系统 AVPlayer 的点播播放器实现
struct AVPlayerContentView: View {
    private static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    let urlString: String
    var headers: [String: String] = [:]
    var sourceSubtitles: [SourceSubtitle] = []
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var isFullScreen: Bool = false
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var sharedController: SystemPlayerSessionController? = nil
    @AppStorage(HawkConfig.PLAY_SPEED) private var savedPlaybackRate = 1.0
    @AppStorage(HawkConfig.PLAY_PIP_ENABLED) private var pipEnabled = true
    @State private var player: AVPlayer?
    @State private var playbackEndObserver: NSObjectProtocol?
    @State private var timeObserverToken: Any?
    
    // UI 状态
    @State private var isPlaying = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var volume: Double = 1.0
    @State private var rate: Float = 1.0
    @State private var isPreparing = true
    @State private var playbackError: String?
    @State private var showControls = true
    @State private var controlsTimer: Timer?
    @State private var osdIcon: String?
    @State private var osdOpacity: Double = 0
    @State private var osdTimer: Timer?
    @State private var isDraggingProgress = false
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var localSeeker = SystemPlayerSeeker()
    private var seeker: SystemPlayerSeeker { sharedController?.seeker ?? localSeeker }
    #else
    @State private var draggingSeconds: Double = 0
    #endif
    @State private var playerObservers: [NSKeyValueObservation] = []
    @State private var ownedSubtitles = SystemSubtitleController()
    @StateObject private var ownedPictureInPicture = SystemPictureInPictureController()
    private var subtitles: SystemSubtitleController { sharedController?.subtitles ?? ownedSubtitles }
    private var pictureInPicture: SystemPictureInPictureController { sharedController?.pictureInPicture ?? ownedPictureInPicture }
    #if os(macOS)
    @State private var sleepPreventionOwner = UUID()
    #endif
    
    @State private var videoZoomScale: CGFloat = 1.0
    @State private var rateBeforeFastForward: Float?
    @State private var activeExternalCaption: String?
    @State private var showSubtitleImporter = false
    @State private var lastProgressReportTime: Double = -1
    @State private var isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()
    @State private var isPiPPossible = false
    @State private var isPiPActive = false

    var body: some View {
        ZStack {
            Group {
                if let player = player {
                    PlatformVideoPlayer(player: player, pictureInPicture: pictureInPicture)
                        #if os(iOS)
                        .scaleEffect(videoZoomScale)
                        #endif
                } else {
                    ZStack {
                        Color.black
                        ProgressView()
                            .tint(.white)
                    }
                }
            }
            .clipped()
            #if os(iOS)
            .ignoresSafeArea(edges: isFullScreen ? .all : [])
            #endif
            #if !os(iOS)
            .onTapGesture(count: 2) {
                onToggleFullScreen?()
            }
            .onTapGesture(count: 1) {
                togglePlayPauseWithOSD()
            }
            #endif

            if isPreparing {
                ProgressView()
                    .tint(.white)
            }
            
            if let error = playbackError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 36))
                        .foregroundColor(.yellow)
                    Text("播放失败")
                        .font(.headline)
                        .foregroundColor(.white)
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                }
                .padding()
            }

            if let osdIcon = osdIcon {
                Image(systemName: osdIcon)
                    .font(.system(size: 60, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(30)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
                    .opacity(osdOpacity)
                    .allowsHitTesting(false)
            }
        }
        #if os(iOS)
        .overlay {
            PlayerGestureLayer(
                onSeek: { target in seek(to: target) },
                onTogglePlayPause: { togglePlayPauseWithOSD() },
                onToggleControls: { toggleControlsVisibility() },
                onZoomChanged: { scale in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        videoZoomScale = scale
                    }
                },
                onFastForwardChanged: { active in
                    setTemporaryFastForward(active)
                },
                currentTime: currentTime,
                duration: duration
            )
        }
        #endif
        .overlay(alignment: .bottom) {
            if let caption = activeExternalCaption, !caption.isEmpty {
                Text(caption)
                    .font(.system(size: isFullScreen ? 20 : 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
                    .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
                    .padding(.horizontal, 20)
                    .padding(.bottom, showControls ? (isFullScreen ? 104 : 88) : (isFullScreen ? 26 : 14))
                    .animation(.easeInOut(duration: 0.2), value: showControls)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            GeometryReader { proxy in
                if player != nil {
                    playbackControls(containerWidth: proxy.size.width)
                        .opacity(showControls ? 1.0 : 0.0)
                        .animation(.easeInOut(duration: 0.3), value: showControls)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
            .allowsHitTesting(showControls)
        }
        .onReceive(subtitles.$activeExternalCaption) { caption in
            activeExternalCaption = caption
        }
        .onReceive(pictureInPicture.$isSupported) { supported in
            isPiPSupported = supported
        }
        .onReceive(pictureInPicture.$isPossible) { possible in
            isPiPPossible = possible
        }
        .onReceive(pictureInPicture.$isActive) { active in
            isPiPActive = active
        }
        .fileImporter(
            isPresented: $showSubtitleImporter,
            allowedContentTypes: ExternalSubtitleParser.supportedContentTypes
        ) { result in
            if case .success(let url) = result {
                subtitles.addLocalSubtitle(url: url)
                wakeUpControls()
            }
        }
        .overlay {
            SystemPlayerKeyboardCaptureView(
                onLeft: { seek(by: -seekStep) },
                onRight: { seek(by: seekStep) },
                onTogglePlayPause: { togglePlayPause() },
                onToggleFullScreen: { onToggleFullScreen?() },
                onVolumeDown: { wakeUpControls(); adjustVolume(by: -volumeStep) },
                onVolumeUp: { wakeUpControls(); adjustVolume(by: volumeStep) }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(_): wakeUpControls()
            case .ended: break
            }
        }
        .onAppear {
            syncRateFromSettings()
            pictureInPicture.setEnabled(pipEnabled)
            setupPlayer()
            wakeUpControls()
            #if os(macOS)
            PlaybackSleepPreventer.shared.setPlaybackActive(isPlaying, owner: sleepPreventionOwner)
            #endif
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background, !pictureInPicture.isActive else { return }
            player?.pause()
            reportProgress(for: player)
        }
        #endif
        .onChange(of: pipEnabled) { _, enabled in
            pictureInPicture.setEnabled(enabled)
        }
        .onChange(of: urlString) { _, _ in
            syncRateFromSettings()
            setupPlayer()
            wakeUpControls()
        }
        .onChange(of: headers) { _, _ in
            syncRateFromSettings()
            setupPlayer()
            wakeUpControls()
        }
        .onChange(of: sourceSubtitles) { _, newValue in
            subtitles.setSourceSubtitles(newValue)
        }
        #if os(macOS)
        .onChange(of: isPlaying) { _, playing in
            PlaybackSleepPreventer.shared.setPlaybackActive(playing, owner: sleepPreventionOwner)
        }
        #endif
        .onDisappear {
            #if os(macOS)
            PlaybackSleepPreventer.shared.end(owner: sleepPreventionOwner)
            #endif
            cleanupPlayer(keepSharedPlayer: sharedController != nil || pictureInPicture.isActive)
            controlsTimer?.invalidate()
            osdTimer?.invalidate()
        }
    }
    
    private func setupPlayer() {
        guard let url = Self.sanitizedURL(from: urlString) else {
            #if DEBUG
            print("[AVPlayer] URL sanitization failed")
            #endif
            return
        }
        let targetURLString = url.absoluteString
        let preferredRate = normalizedSavedPlaybackRate
        rate = preferredRate
        playbackError = nil
        
        if let sharedController,
           sharedController.mediaURLString == targetURLString,
           sharedController.mediaHeaders == headers,
           let sharedPlayer = sharedController.player {
            cleanupPlayer(keepSharedPlayer: true)
            player = sharedPlayer
            applyPreferredPlaybackRate(to: sharedPlayer)
            bindPlayerObservers(for: sharedPlayer)
            reportProgress(for: sharedPlayer)
            return
        }
        
        // 清理旧播放器
        cleanupPlayer()
        SystemPictureInPictureController.configureAudioSessionForPlayback()
        
        // Spider 播放结果可能要求 User-Agent、Referer 或 Cookie。
        let options: [String: Any]? = headers.isEmpty
            ? nil
            : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        asset.resourceLoader.setDelegate(nil, queue: nil)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 0
        let newPlayer = AVPlayer(playerItem: playerItem)
        newPlayer.defaultRate = preferredRate
        if let sharedController {
            sharedController.setPlayer(newPlayer, urlString: targetURLString, headers: headers)
        }
        
        player = newPlayer
        bindPlayerObservers(for: newPlayer)
        startPlayback(for: newPlayer)
    }
    
    /// 将原始 URL 字符串转换为合法的 URL，处理未编码的特殊字符。
    private static func sanitizedURL(from urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed) {
            return url
        }
        // 尝试对整个字符串进行百分号编码（保留已编码部分）
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: encoded) {
            return url
        }
        return nil
    }
    
    private func bindPlayerObservers(for player: AVPlayer) {
        playerObservers = [
            player.observe(\.timeControlStatus, options: [.new]) { p, _ in
                let status = p.timeControlStatus
                DispatchQueue.main.async { isPlaying = status == .playing }
            },
            player.observe(\.reasonForWaitingToPlay, options: [.new]) { p, _ in
                let reason = p.reasonForWaitingToPlay
                DispatchQueue.main.async { isPreparing = reason != nil }
            },
            player.observe(\.volume, options: [.new]) { p, _ in
                let vol = Double(p.volume)
                DispatchQueue.main.async { volume = vol }
            },
            player.observe(\.rate, options: [.new]) { p, _ in
                let currentRate = p.rate
                guard currentRate > 0 else { return }
                let normalized = Self.normalizedPlaybackRate(from: currentRate)
                DispatchQueue.main.async {
                    guard rateBeforeFastForward == nil else { return }
                    rate = normalized
                    if abs(savedPlaybackRate - Double(normalized)) > 0.001 {
                        savedPlaybackRate = Double(normalized)
                    }
                }
            }
        ]
        // 监听 AVPlayerItem 状态，捕获加载失败的具体原因
        if let item = player.currentItem {
            subtitles.bind(to: item)
            subtitles.setSourceSubtitles(sourceSubtitles)
            let itemObserver = item.observe(\.status, options: [.new]) { observedItem, _ in
                if observedItem.status == .failed {
                    let errorDesc = observedItem.error?.localizedDescription ?? "未知错误"
                    DispatchQueue.main.async {
                        isPreparing = false
                        playbackError = errorDesc
                    }
                } else if observedItem.status == .readyToPlay {
                    DispatchQueue.main.async {
                        playbackError = nil
                    }
                }
            }
            playerObservers.append(itemObserver)
        }
        observePlaybackProgress(for: player)
        observePlaybackEnd(for: player)
        isPlaying = player.timeControlStatus == .playing
        isPreparing = player.reasonForWaitingToPlay != nil
        volume = Double(player.volume)
        rate = normalizedSavedPlaybackRate
    }
    
    private func detachPlayerObservers() {
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let observer = playbackEndObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackEndObserver = nil
        }
        playerObservers.forEach { $0.invalidate() }
        playerObservers.removeAll()
    }
    
    private func cleanupPlayer(keepSharedPlayer: Bool = false) {
        let currentPlayer = player
        detachPlayerObservers()
        
        guard let currentPlayer else { return }
        if keepSharedPlayer, sharedController?.player === currentPlayer {
            player = nil
            return
        }
        subtitles.reset()
        
        currentPlayer.pause()
        if sharedController?.player === currentPlayer {
            sharedController?.player = nil
            sharedController?.mediaURLString = nil
        }
        player = nil
        // replaceCurrentItem(with: nil) 在播放网络流时会阻塞主线程，移到后台
        DispatchQueue.global(qos: .utility).async {
            currentPlayer.replaceCurrentItem(with: nil)
        }
    }
    
    private func startPlayback(for player: AVPlayer) {
        let target = max(startPosition, 0)
        #if os(iOS)
        currentTime = target
        duration = 0
        lastProgressReportTime = -1
        if target > 0 { seek(to: target) }
        if scenePhase != .background { playAtPreferredRate(player) }
        #else
        
        if target > 0 {
            let seekTime = CMTime(seconds: target, preferredTimescale: 600)
            player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                reportProgress(for: player)
                playAtPreferredRate(player)
            }
        } else {
            playAtPreferredRate(player)
        }
        #endif
    }

    private func togglePlayPause() {
        guard let player = player else { return }
        if player.rate == 0 {
            playAtPreferredRate(player)
        } else {
            player.pause()
        }
    }
    
    private func togglePlayPauseWithOSD() {
        togglePlayPause()
        showOSD(icon: isPlaying ? "pause.fill" : "play.fill")
    }
    
    private func toggleControlsVisibility() {
        if showControls {
            controlsTimer?.invalidate()
            withAnimation(.easeOut(duration: 0.25)) {
                showControls = false
            }
        } else {
            wakeUpControls()
        }
    }

    private func setTemporaryFastForward(_ active: Bool) {
        guard let player else { return }
        if active {
            guard rateBeforeFastForward == nil else { return }
            rateBeforeFastForward = rate
            player.defaultRate = 2.0
            player.playImmediately(atRate: 2.0)
        } else if let previous = rateBeforeFastForward {
            rateBeforeFastForward = nil
            player.defaultRate = previous
            if player.rate > 0 {
                player.rate = previous
            }
        }
    }

    private func wakeUpControls() {
        withAnimation { showControls = true }
        controlsTimer?.invalidate()
        guard !isDraggingProgress else { return }
        controlsTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { _ in
            withAnimation(.easeOut(duration: 0.5)) {
                showControls = false
            }
        }
    }
    
    private func showOSD(icon: String) {
        osdIcon = icon
        osdOpacity = 1.0
        osdTimer?.invalidate()
        osdTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { _ in
            withAnimation(.easeOut(duration: 0.5)) {
                osdOpacity = 0.0
            }
        }
    }
    
    private func observePlaybackEnd(for player: AVPlayer) {
        guard let item = player.currentItem else { return }
        
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            onPlaybackEnded?()
        }
    }
    
    private func observePlaybackProgress(for player: AVPlayer) {
        // 0.2s 采样保证外挂字幕精确同步，对外进度回调维持 1s 节流。
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { _ in
            reportProgress(for: player)
        }
    }
    
    private func reportProgress(for player: AVPlayer?) {
        guard let player else { return }
        let current = player.currentTime().seconds
        #if os(iOS)
        guard player === self.player else { return }
        if let raw = player.currentItem?.duration.seconds, raw.isFinite, raw > 0, duration != raw {
            duration = raw
        }
        if let target = seeker.displayedTarget(for: player, sample: current) {
            currentTime = target
            return
        }
        #endif
        guard current.isFinite, current >= 0 else { return }
        
        subtitles.updateTime(current)
        #if os(iOS)
        // 拖动预览由手势独立持有，取消手势后立即恢复实际时间。
        self.currentTime = current
        #else
        if !isDraggingProgress {
            self.currentTime = current
            self.draggingSeconds = current
        }
        #endif
        
        #if os(macOS)
        let rawDuration = player.currentItem?.duration.seconds
        if let rawDuration, rawDuration.isFinite, rawDuration >= 0 {
            self.duration = rawDuration
        }
        #endif
        if lastProgressReportTime < 0 || abs(current - lastProgressReportTime) >= 0.9 {
            lastProgressReportTime = current
            onProgressChanged?(current, duration > 0 ? duration : nil)
        }
    }
    
    private var seekStep: Double {
        let saved = UserDefaults.standard.integer(forKey: HawkConfig.PLAY_TIME_STEP)
        return Double(saved > 0 ? saved : 10)
    }

    private var volumeStep: Double { 0.1 }
    
    private var progressUpperBound: Double {
        max(duration, max(currentTime, 1))
    }

    private func playbackControls(containerWidth: CGFloat) -> some View {
        #if os(iOS)
        let controlWidth = containerWidth * 1.0
        #else
        let controlWidth = containerWidth * 0.7
        #endif

        return VStack(spacing: 0) {
            #if os(iOS)
            // iOS: 紧凑单行布局 — 进度条在上，按钮在下紧贴
            // 进度条行
            PlayerProgressBar(current: currentTime, duration: duration,
                              editing: $isDraggingProgress, wakeUpControls: wakeUpControls,
                              seek: { seek(to: $0) })
                .id(urlString)

            // 控制按钮行 — 紧凑排列
            HStack(spacing: 0) {
                // 左：倍速
                playbackRateMenu
                    .frame(minWidth: 36, alignment: .leading)
                subtitleMenu.padding(.leading, 4)
                
                Spacer()
                
                // 中间：主控按钮
                HStack(spacing: containerWidth < 420 ? 8 : 20) {
                    Button {
                        wakeUpControls()
                        seek(by: -seekStep)
                        showOSD(icon: "gobackward.\(Int(seekStep))")
                    } label: {
                        Image(systemName: "gobackward.\(Int(seekStep))")
                            .font(.system(size: 16, weight: .medium))
                            .frame(minWidth: 36, minHeight: 36)
                    }
                    .buttonStyle(.plain)
                    
                    Button {
                        wakeUpControls()
                        togglePlayPauseWithOSD()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 20, weight: .bold))
                            .frame(minWidth: 36, minHeight: 36)
                    }
                    .buttonStyle(.plain)
                    
                    Button {
                        wakeUpControls()
                        seek(by: seekStep)
                        showOSD(icon: "goforward.\(Int(seekStep))")
                    } label: {
                        Image(systemName: "goforward.\(Int(seekStep))")
                            .font(.system(size: 16, weight: .medium))
                            .frame(minWidth: 36, minHeight: 36)
                    }
                    .buttonStyle(.plain)

                    if let onPlayNext {
                        Button {
                            guard canPlayNext else { return }
                            wakeUpControls()
                            onPlayNext()
                            showOSD(icon: "forward.end.fill")
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 16, weight: .medium))
                                .frame(minWidth: 36, minHeight: 36)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canPlayNext)
                        .opacity(canPlayNext ? 1 : 0.4)
                    }
                }
                
                Spacer()
                
                // 右：画中画 + 全屏 / 退出全屏
                HStack(spacing: 4) {
                    if pipEnabled && isPiPSupported {
                        Button {
                            wakeUpControls()
                            pictureInPicture.toggle()
                        } label: {
                            Image(systemName: isPiPActive ? "pip.exit" : "pip.enter")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(minWidth: 40, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!isPiPPossible && !isPiPActive)
                        .opacity((isPiPPossible || isPiPActive) ? 1.0 : 0.45)
                        .accessibilityLabel(isPiPActive ? "退出画中画" : "画中画")
                    }

                    if let onToggleFullScreen {
                        Button {
                            wakeUpControls()
                            onToggleFullScreen()
                        } label: {
                            Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 16, weight: .bold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isFullScreen ? "退出全屏" : "全屏播放")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            #else
            // macOS: 保持两行布局
            HStack(spacing: 12) {
                Text(currentTime.durationString)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(1)
                    .frame(width: 62, alignment: .leading)
                
                Slider(
                    value: Binding(
                        get: { isDraggingProgress ? draggingSeconds : currentTime },
                        set: { 
                            draggingSeconds = $0
                            wakeUpControls()
                        }
                    ),
                    in: 0...progressUpperBound,
                    onEditingChanged: { editing in
                        isDraggingProgress = editing
                        wakeUpControls()
                        if !editing {
                            seek(to: draggingSeconds)
                        }
                    }
                )
                .accentColor(.white)
                .disabled(duration <= 0)
                
                Text(duration.durationString)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.6))
                    .lineLimit(1)
                    .frame(width: 62, alignment: .trailing)
            }
            .padding(.horizontal, 4)
            
            HStack(spacing: 0) {
                HStack(spacing: 16) {
                    playbackRateMenu
                    subtitleMenu
                }
                .frame(width: 150, alignment: .leading)
                
                Spacer()
                
                HStack(spacing: 24) {
                    Button {
                        wakeUpControls()
                        seek(by: -seekStep)
                        showOSD(icon: "gobackward.\(Int(seekStep))")
                    } label: {
                        Image(systemName: "gobackward.\(Int(seekStep))")
                            .font(.system(size: 18, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    
                    Button {
                        wakeUpControls()
                        togglePlayPauseWithOSD()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.15))
                                .frame(width: 38, height: 38)
                            
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 18, weight: .bold))
                        }
                    }
                    .buttonStyle(.plain)
                    
                    Button {
                        wakeUpControls()
                        seek(by: seekStep)
                        showOSD(icon: "goforward.\(Int(seekStep))")
                    } label: {
                        Image(systemName: "goforward.\(Int(seekStep))")
                            .font(.system(size: 18, weight: .medium))
                    }
                    .buttonStyle(.plain)

                    if let onPlayNext {
                        Button {
                            guard canPlayNext else { return }
                            wakeUpControls()
                            onPlayNext()
                            showOSD(icon: "forward.end.fill")
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 18, weight: .medium))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canPlayNext)
                        .opacity(canPlayNext ? 1 : 0.4)
                    }
                }
                
                Spacer()
                
                HStack(spacing: 14) {
                    HStack(spacing: 6) {
                        Button {
                            wakeUpControls()
                            let newVolume = volume > 0 ? 0.0 : 1.0
                            player?.volume = Float(newVolume)
                            showOSD(icon: newVolume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        } label: {
                            Image(systemName: volumeIconName)
                                .font(.system(size: 14, weight: .bold))
                                .frame(width: 20)
                        }
                        .buttonStyle(.plain)

                        Slider(
                            value: Binding(
                                get: { volume },
                                set: {
                                    player?.volume = Float($0)
                                    wakeUpControls()
                                }
                            ),
                            in: 0...1.0
                        )
                        .accentColor(.white.opacity(0.8))
                        .frame(width: 80)
                    }
                    
                    if pipEnabled && isPiPSupported {
                        Button {
                            wakeUpControls()
                            pictureInPicture.toggle()
                        } label: {
                            Image(systemName: isPiPActive ? "pip.exit" : "pip.enter")
                                .font(.system(size: 15, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .disabled(!isPiPPossible && !isPiPActive)
                        .opacity((isPiPPossible || isPiPActive) ? 1.0 : 0.45)
                        .help(isPiPActive ? "退出画中画" : "画中画")
                        .accessibilityLabel(isPiPActive ? "退出画中画" : "画中画")
                    }

                    if let onToggleFullScreen {
                        Button {
                            wakeUpControls()
                            onToggleFullScreen()
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 15, weight: .bold))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 185, alignment: .trailing)
            }
            .padding(.top, 8)
            #endif
        }
        #if os(iOS)
        .padding(.vertical, 2)
        .foregroundColor(.white)
        .background(
            LinearGradient(
                colors: [.clear, .black.opacity(0.6)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .padding(.bottom, 0)
        .frame(width: controlWidth)
        #else
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .foregroundColor(.white)
        .glassCard(cornerRadius: 18)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
        .frame(width: controlWidth)
        #endif
        .environment(\.colorScheme, .dark)
    }

    private var subtitleMenu: some View {
        SubtitleMenu(
            state: subtitles.state,
            onSelect: { selection in
                wakeUpControls()
                subtitles.select(selection)
            },
            onAddExternalSubtitle: {
                wakeUpControls()
                showSubtitleImporter = true
            }
        )
    }

    private var playbackRateMenu: some View {
        Menu {
            ForEach(Self.supportedPlaybackRates, id: \.self) { r in
                Button {
                    wakeUpControls()
                    setPlaybackRate(r)
                    showOSD(icon: "speedometer")
                } label: {
                    HStack {
                        Text("\(String(format: "%.1f", r))x")
                        if r == rate {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("\(String(format: "%.1f", rate))x")
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .bold))
            }
            .font(.system(size: 12, weight: .bold, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.12))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var volumeIconName: String {
        if volume <= 0 { return "speaker.slash.fill" }
        if volume < 0.5 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    private var normalizedSavedPlaybackRate: Float {
        Self.normalizedPlaybackRate(from: Float(savedPlaybackRate))
    }

    private static func normalizedPlaybackRate(from raw: Float) -> Float {
        guard !supportedPlaybackRates.isEmpty else { return 1.0 }
        return supportedPlaybackRates.min(by: { abs($0 - raw) < abs($1 - raw) }) ?? 1.0
    }

    private func syncRateFromSettings() {
        rate = normalizedSavedPlaybackRate
    }

    private func setPlaybackRate(_ value: Float) {
        let normalized = Self.normalizedPlaybackRate(from: value)
        rate = normalized
        savedPlaybackRate = Double(normalized)
        guard let player else { return }
        player.defaultRate = normalized
        if player.rate > 0 {
            player.rate = normalized
        }
    }

    private func applyPreferredPlaybackRate(to player: AVPlayer) {
        let normalized = normalizedSavedPlaybackRate
        rate = normalized
        player.defaultRate = normalized
        if player.rate > 0 {
            player.rate = normalized
        }
    }

    private func playAtPreferredRate(_ player: AVPlayer) {
        let normalized = normalizedSavedPlaybackRate
        rate = normalized
        player.defaultRate = normalized
        player.playImmediately(atRate: normalized)
    }

    #if os(iOS)
    private func seek(to seconds: Double) {
        guard let player else { return }
        seeker.seek(player, to: seconds) { reportProgress(for: player) }
        reportProgress(for: player)
    }

    private func seek(by offset: Double) {
        guard let player else { return }
        seeker.seek(player, by: offset) { reportProgress(for: player) }
        reportProgress(for: player)
    }
    #else
    private func seek(to seconds: Double) {
        guard let player = player else { return }
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }
    
    private func seek(by offset: Double) {
        guard let player else { return }
        
        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        let wasPlaying = player.rate != 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        
        var target = max(current + offset, 0)
        if let duration = player.currentItem?.duration.seconds, duration.isFinite {
            target = min(target, duration)
        }
        
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { _ in
            reportProgress(for: player)
            if wasPlaying {
                playAtPreferredRate(player)
            }
        }
    }

    #endif

    private func adjustVolume(by delta: Double) {
        guard let player else { return }
        let current = Double(player.volume)
        let target = min(max(current + delta, 0), 1)
        player.volume = Float(target)
        showOSD(icon: target <= 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }
}

#if os(macOS)
private struct SystemPlayerKeyboardCaptureView: NSViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void
    let onVolumeDown: () -> Void
    let onVolumeUp: () -> Void
    
    func makeNSView(context: Context) -> SystemPlayerKeyCaptureNSView {
        let view = SystemPlayerKeyCaptureNSView(frame: .zero)
        applyCallbacks(to: view)
        DispatchQueue.main.async {
            view.activate()
        }
        return view
    }
    
    func updateNSView(_ nsView: SystemPlayerKeyCaptureNSView, context: Context) {
        applyCallbacks(to: nsView)
        DispatchQueue.main.async {
            nsView.activate()
        }
    }
    
    private func applyCallbacks(to view: SystemPlayerKeyCaptureNSView) {
        view.onLeft = onLeft
        view.onRight = onRight
        view.onTogglePlayPause = onTogglePlayPause
        view.onToggleFullScreen = onToggleFullScreen
        view.onVolumeDown = onVolumeDown
        view.onVolumeUp = onVolumeUp
    }
}

private final class SystemPlayerKeyCaptureNSView: NSView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onVolumeDown: (() -> Void)?
    var onVolumeUp: (() -> Void)?
    
    override var acceptsFirstResponder: Bool { true }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        activate()
    }
    
    func activate() {
        window?.makeFirstResponder(self)
    }
    
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty == false {
            super.keyDown(with: event)
            return
        }
        
        switch event.keyCode {
        case 123: // left
            onLeft?()
            return
        case 124: // right
            onRight?()
            return
        case 125: // down
            onVolumeDown?()
            return
        case 126: // up
            onVolumeUp?()
            return
        case 49: // space
            onTogglePlayPause?()
            return
        default: break
        }
        
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch key {
        case "k": onTogglePlayPause?()
        case "f": onToggleFullScreen?()
        default: super.keyDown(with: event)
        }
    }
}
#else
private struct SystemPlayerKeyboardCaptureView: UIViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void
    let onVolumeDown: () -> Void
    let onVolumeUp: () -> Void
    
    func makeUIView(context: Context) -> SystemPlayerKeyCaptureUIView {
        let view = SystemPlayerKeyCaptureUIView(frame: .zero)
        applyCallbacks(to: view)
        DispatchQueue.main.async {
            view.activate()
        }
        return view
    }
    
    func updateUIView(_ uiView: SystemPlayerKeyCaptureUIView, context: Context) {
        applyCallbacks(to: uiView)
        DispatchQueue.main.async {
            uiView.activate()
        }
    }
    
    private func applyCallbacks(to view: SystemPlayerKeyCaptureUIView) {
        view.onLeft = onLeft
        view.onRight = onRight
        view.onTogglePlayPause = onTogglePlayPause
        view.onToggleFullScreen = onToggleFullScreen
        view.onVolumeDown = onVolumeDown
        view.onVolumeUp = onVolumeUp
    }
}

private final class SystemPlayerKeyCaptureUIView: UIView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onVolumeDown: (() -> Void)?
    var onVolumeUp: (() -> Void)?
    
    override var canBecomeFirstResponder: Bool { true }
    
    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handleLeft)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleRight)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(handleVolumeDown)),
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(handleVolumeUp)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(handleTogglePlayPause)),
            UIKeyCommand(input: "k", modifierFlags: [], action: #selector(handleTogglePlayPause)),
            UIKeyCommand(input: "f", modifierFlags: [], action: #selector(handleToggleFullScreen))
        ]
    }
    
    override func didMoveToWindow() {
        super.didMoveToWindow()
        activate()
    }
    
    func activate() {
        becomeFirstResponder()
    }
    
    @objc private func handleLeft() { onLeft?() }
    @objc private func handleRight() { onRight?() }
    @objc private func handleVolumeDown() { onVolumeDown?() }
    @objc private func handleVolumeUp() { onVolumeUp?() }
    @objc private func handleTogglePlayPause() { onTogglePlayPause?() }
    @objc private func handleToggleFullScreen() { onToggleFullScreen?() }
}
#endif

import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 详情页 - 对应 Android 版 DetailActivity
struct DetailView: View {
    let video: Movie.Video
    var initialInfo: VodInfo? = nil
    var initialInfoCheckedAt: Date? = nil
    var preferredPlaybackFlag: String? = nil
    @StateObject private var viewModel = DetailViewModel()
    @StateObject private var sharedSystemController = SystemPlayerSessionController()
    @StateObject private var sharedVLCController = VLCPlayerController()
    @StateObject private var sharedMPVController = MPVPlayerController()
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    #if os(iOS)
    @State private var fullScreen = PlayerFullScreenState.inline
    @State private var loadedDetailKey: String?
    private var showsInlinePlayer: Bool { fullScreen == .inline }
    #else
    @State private var showFullScreen = false
    @State private var pendingMacWindowFullScreen = false
    private var showsInlinePlayer: Bool { !showFullScreen }
    #endif
    @State private var lastPersistedProgress: Double = 0
    @State private var isCollected = false
    @State private var showDownloadSelection = false
    
    var body: some View {
        Group {
            #if os(iOS)
            GeometryReader { geometry in
                let isLandscape = geometry.size.width > geometry.size.height
                if isLandscape, showsInlinePlayer, viewModel.isPlaying, let url = viewModel.playUrl {
                    // iOS 横屏播放布局：左侧视频固定适配可视高度（确保底部控制栏和全屏键始终可见可点），右侧浏览信息与选集。
                    HStack(spacing: 0) {
                        ZStack {
                            Color.black
                            inlinePlayerView(url: url)
                                .aspectRatio(16/9, contentMode: .fit)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(width: Self.landscapePlayerWidth(for: geometry.size), height: geometry.size.height)
                        .clipped()

                        ScrollView {
                            VStack(spacing: 0) {
                                if viewModel.isLoading {
                                    ProgressView("正在读取剧集…").padding()
                                }
                                detailContentSections
                            }
                            .padding(.bottom, 28)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    verticalDetailBody(maxInlinePlayerHeight: geometry.size.height * 0.65)
                }
            }
            #else
            verticalDetailBody(maxInlinePlayerHeight: nil)
            #endif
        }
        .background(AppTheme.background)
        .navigationTitle(video.name)
        .sheet(isPresented: $showDownloadSelection) {
            if let info = viewModel.vodInfo {
                DownloadSelectionView(info: info, flag: viewModel.selectedFlag,
                                      selectedIndex: viewModel.selectedEpisodeIndex, manager: .shared)
            }
        }
        #if os(macOS)
        .toolbar((showFullScreen || pendingMacWindowFullScreen) ? .hidden : .visible, for: .windowToolbar)
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: detailKey) {
            #if os(iOS)
            // 全屏关闭后 SwiftUI 可能重新启动 task，不能用历史记录覆盖当前播放进度。
            guard loadedDetailKey != detailKey else { return }
            #endif
            let freshInfo = initialInfoCheckedAt.map { Date().timeIntervalSince($0) < 60 } == true
                ? initialInfo : nil
            await viewModel.loadDetail(video: video, initialInfo: freshInfo)
            #if os(iOS)
            guard !Task.isCancelled else { return }
            if viewModel.vodInfo != nil { loadedDetailKey = detailKey }
            #endif
            restorePlaybackFromHistory()
            refreshCollectState()
        }
        .onDisappear {
            #if os(iOS)
            // 全屏覆盖详情页时仍在使用同一组播放器，只有真正离开才停播。
            guard showsInlinePlayer else { return }
            #endif
            viewModel.commitPlaybackProgressSnapshot()
            persistHistoryIfNeeded(force: true)
            #if os(iOS)
            // 切换标签也会触发 onDisappear。暂停并保留页面拥有的会话，页面释放时随之释放。
            sharedSystemController.pauseForInactivity()
            sharedVLCController.suspendForNavigation()
            #else
            showFullScreen = false
            sharedSystemController.stopIfNotInPictureInPicture()
            sharedVLCController.stop()
            sharedMPVController.stop()
            pendingMacWindowFullScreen = false
            appState.exitPlayerFullScreen()
            #endif
        }
        #if os(macOS)
        .overlay {
            if showFullScreen, let url = viewModel.playUrl {
                FullScreenPlayerView(
                    urlString: url,
                    headers: viewModel.playbackHeaders,
                    sourceSubtitles: viewModel.sourceSubtitles,
                    startPosition: viewModel.currentPlaybackSeconds(),
                    onProgressChanged: handlePlaybackProgress,
                    onPlaybackEnded: playNextEpisodeIfNeeded,
                    canPlayNext: canPlayNextEpisode,
                    onPlayNext: playNextEpisodeIfNeeded,
                    systemController: sharedSystemController,
                    vlcController: sharedVLCController,
                    mpvController: sharedMPVController,
                    onCloseRequested: closeMacFullScreenOverlay
                )
                .ignoresSafeArea()
                .transition(.opacity)
                .zIndex(2)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            guard pendingMacWindowFullScreen else { return }
            pendingMacWindowFullScreen = false
            showFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            pendingMacWindowFullScreen = false
            if showFullScreen {
                showFullScreen = false
            }
            appState.exitPlayerFullScreen()
        }
        #endif
        #if os(iOS)
        .playerFullScreenCover($fullScreen) {
            if let url = viewModel.playUrl {
                FullScreenPlayerView(
                    urlString: url,
                    headers: viewModel.playbackHeaders,
                    sourceSubtitles: viewModel.sourceSubtitles,
                    startPosition: viewModel.currentPlaybackSeconds(),
                    onProgressChanged: handlePlaybackProgress,
                    onPlaybackEnded: playNextEpisodeIfNeeded,
                    canPlayNext: canPlayNextEpisode,
                    onPlayNext: playNextEpisodeIfNeeded,
                    systemController: sharedSystemController,
                    vlcController: sharedVLCController,
                    mpvController: sharedMPVController,
                    onCloseRequested: { fullScreen.isPresented = false }
                )
            } else {
                // 切集解析时 URL 暂时为空。保留退出入口，解析失败时回到详情页显示错误。
                VStack(spacing: 20) {
                    ProgressView("正在解析播放地址…")
                    Button("退出全屏") { fullScreen.isPresented = false }
                        .frame(minHeight: 44)
                }
                .environment(\.colorScheme, .dark)
                .onChange(of: viewModel.isPlaying, initial: true) { _, playing in
                    if !playing { fullScreen.isPresented = false }
                }
            }
        }
        #endif
    }
    
    // MARK: - 播放器与详情主体布局

    private var detailKey: String { "\(video.sourceKey)-\(video.id)" }

    private func inlinePlayerView(url: String) -> some View {
        PlayerView(
            urlString: url,
            headers: viewModel.playbackHeaders,
            sourceSubtitles: viewModel.sourceSubtitles,
            startPosition: viewModel.currentPlaybackSeconds(),
            onProgressChanged: handlePlaybackProgress,
            onPlaybackEnded: playNextEpisodeIfNeeded,
            onToggleFullScreen: {
                openFullScreenPlayer()
            },
            canPlayNext: canPlayNextEpisode,
            onPlayNext: playNextEpisodeIfNeeded,
            systemController: sharedSystemController,
            vlcController: sharedVLCController,
            mpvController: sharedMPVController
        )
        .id("\(viewModel.selectedFlag)-\(viewModel.selectedEpisodeIndex)-\(url)")
        .background(Color.black)
    }

    private func verticalDetailBody(maxInlinePlayerHeight: CGFloat?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("detail-top")
                    if viewModel.isLoading {
                        ProgressView("正在读取剧集…").padding()
                    }
                    // 播放器区域
                    if showsInlinePlayer, viewModel.isPlaying, let url = viewModel.playUrl {
                        inlinePlayerView(url: url)
                            .aspectRatio(16/9, contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: maxInlinePlayerHeight)
                            #if !os(iOS)
                            .onTapGesture(count: 2) {
                                openFullScreenPlayer()
                            }
                            #endif
                    }

                    detailContentSections
                }
                .padding(.bottom, 40)
            }
            .onChange(of: viewModel.playUrl) { _, url in
                if url != nil { proxy.scrollTo("detail-top", anchor: .top) }
            }
        }
    }

    @ViewBuilder
    private var detailContentSections: some View {
        if let error = viewModel.errorMessage, !error.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(error)
                    .font(.callout)
            }
            .foregroundColor(.red.opacity(0.9))
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        // 视频信息
        videoInfoSection

        if let notice = viewModel.playbackNotice, viewModel.isPlaying {
            Label(notice.message, systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 8)
        }

        // 剧集列表
        if !viewModel.currentEpisodes.isEmpty {
            episodeSection
        }
    }

    /// iOS 横屏分栏下左侧播放器宽度：既保证 16:9 画面完整落在可视高度内，也为右侧选集保留足够空间。
    static func landscapePlayerWidth(for size: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        let idealHeightFitWidth = size.height * (16.0 / 9.0)
        return min(size.width * 0.62, max(size.width * 0.52, idealHeightFitWidth))
    }

    // MARK: - 影片信息与操作

    private var displayInfo: VodInfo {
        var info = viewModel.vodInfo ?? VodInfo.from(video: video, playFrom: "", playUrl: "")
        if info.name.isEmpty { info.name = video.name }
        if info.pic.isEmpty { info.pic = video.pic }
        return info
    }

    private var videoInfoSection: some View {
        DetailCinemaHeader(info: displayInfo, compact: viewModel.isPlaying) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { playButton; collectButton; downloadButton }
                VStack(alignment: .leading, spacing: 10) {
                    playButton
                    HStack(spacing: 10) { collectButton; downloadButton }
                }
            }
        }
    }

    @ViewBuilder
    private var playButton: some View {
        if !viewModel.isPlaying {
            Button {
                viewModel.selectEpisode(index: 0)
                saveHistoryForCurrentEpisode()
            } label: {
                Label("立即播放", systemImage: "play.fill")
            }
            .buttonStyle(DetailCinemaActionStyle(prominent: true, onArtwork: true))
            .disabled(viewModel.currentEpisodes.isEmpty)
        }
    }

    private var downloadButton: some View {
        Button { showDownloadSelection = true } label: {
            Label("下载", systemImage: "arrow.down.circle")
        }
        .buttonStyle(DetailCinemaActionStyle(onArtwork: !viewModel.isPlaying))
        .disabled(viewModel.currentEpisodes.isEmpty)
    }

    private var collectButton: some View {
        Button { toggleCollect() } label: {
            Label(isCollected ? "已收藏" : "收藏", systemImage: isCollected ? "checkmark" : "plus")
        }
        .buttonStyle(DetailCinemaActionStyle(onArtwork: !viewModel.isPlaying))
    }

    // MARK: - 线路选择
    
    private var flagSelector: some View {
        Menu {
            ForEach(viewModel.flags, id: \.self) { flag in
                Button {
                    viewModel.selectFlag(flag)
                    if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                } label: {
                    if viewModel.selectedFlag == flag {
                        Label(flag, systemImage: "checkmark")
                    } else { Text(flag) }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Text("线路").foregroundStyle(.secondary)
                Text(viewModel.selectedFlag).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 320, alignment: .trailing)
        .accessibilityLabel("播放线路：\(viewModel.selectedFlag)")
    }

    // MARK: - 清晰度选择
    
    private var qualitySelector: some View {
        HStack(spacing: 12) {
            Text("清晰度").font(.subheadline).foregroundStyle(.secondary)
            Menu {
                ForEach(viewModel.qualityOptions) { option in
                    Button {
                        viewModel.selectQuality(option)
                        if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                    } label: {
                        if viewModel.selectedQualityId == option.id {
                            Label(option.name, systemImage: "checkmark")
                        } else { Text(option.name) }
                    }
                }
            } label: {
                Label(viewModel.qualityOptions.first { $0.id == viewModel.selectedQualityId }?.name ?? "自动",
                      systemImage: "chevron.down")
                    .font(.subheadline).frame(minHeight: 44)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Spacer(minLength: 0)
        }
        .accessibilityLabel("视频清晰度")
    }

    // MARK: - 剧集列表
    
    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    episodeHeading
                    Spacer(minLength: 16)
                    if viewModel.flags.count > 1 { flagSelector }
                }
                VStack(alignment: .leading, spacing: 12) {
                    episodeHeading
                    if viewModel.flags.count > 1 { flagSelector }
                }
            }
            if viewModel.hasQualityChoices { qualitySelector }
            EpisodeListView(
                episodes: viewModel.currentEpisodes,
                selectedIndex: viewModel.selectedEpisodeIndex,
                onSelect: { index in
                    viewModel.selectEpisode(index: index)
                    saveHistoryForCurrentEpisode()
                },
                horizontalPadding: 0
            )
        }
        .padding(.horizontal, 28)
        .padding(.top, 28)
    }

    private var episodeHeading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(viewModel.currentEpisodes.count > 1 ? "剧集" : "播放资源")
                .font(.title2.bold())
            if viewModel.currentEpisodes.count > 1 {
                Text("共 \(viewModel.currentEpisodes.count) 集")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var canPlayNextEpisode: Bool {
        viewModel.selectedEpisodeIndex + 1 < viewModel.currentEpisodes.count
    }
    
    private func saveHistoryForCurrentEpisode(progressOverride: Double? = nil) {
        let episodeName = viewModel.vodInfo?.currentEpisode?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let episodeLabel = episodeName.isEmpty ? "第\(viewModel.selectedEpisodeIndex + 1)集" : episodeName
        let progress = max(progressOverride ?? viewModel.currentPlaybackSeconds(), 0)
        let timeLabel = progress > 0 ? Int(progress).durationString : ""
        let playNote = timeLabel.isEmpty ? episodeLabel : "\(episodeLabel) \(timeLabel)"
        
        let playbackState = VodPlaybackState(
            flag: viewModel.selectedFlag,
            episodeIndex: viewModel.selectedEpisodeIndex,
            progressSeconds: progress
        )
        
        Task { @MainActor in
            CacheStore.shared.addRecord(
                video,
                playNote: playNote,
                playbackState: playbackState,
                context: modelContext
            )
        }
    }
    
    private func handlePlaybackProgress(_ seconds: Double, _: Double?) {
        viewModel.observePlaybackEvidence(seconds: seconds, playing: sharedSystemController.isActuallyPlaying || sharedVLCController.isActuallyPlaying || sharedMPVController.isActuallyPlaying)
        viewModel.updatePlaybackProgress(seconds: seconds)
        persistHistoryIfNeeded(force: false, currentProgress: seconds)
    }
    
    private func persistHistoryIfNeeded(force: Bool, currentProgress: Double? = nil) {
        guard viewModel.isPlaying else { return }
        let progress = max(currentProgress ?? viewModel.currentPlaybackSeconds(), 0)
        guard progress.isFinite else { return }
        
        if !force && abs(progress - lastPersistedProgress) < 20 {
            return
        }
        
        lastPersistedProgress = progress
        saveHistoryForCurrentEpisode(progressOverride: progress)
    }
    
    private func restorePlaybackFromHistory() {
        guard var playbackState = CacheStore.shared.getPlaybackState(
            vodId: video.id,
            sourceKey: video.sourceKey,
            context: modelContext
        ) else { return }
        if let preferredPlaybackFlag,
           initialInfoCheckedAt.map({ Date().timeIntervalSince($0) < 60 }) == true,
           viewModel.flags.contains(preferredPlaybackFlag) {
            playbackState.flag = preferredPlaybackFlag
        }
        
        viewModel.applyPlaybackState(playbackState)
        lastPersistedProgress = max(playbackState.progressSeconds, 0)
    }
    
    private func refreshCollectState() {
        isCollected = CacheStore.shared.isCollected(
            vodId: video.id,
            sourceKey: video.sourceKey,
            context: modelContext
        )
    }
    
    private func toggleCollect() {
        if isCollected {
            CacheStore.shared.removeCollect(
                vodId: video.id,
                sourceKey: video.sourceKey,
                context: modelContext
            )
        } else {
            CacheStore.shared.addCollect(video, context: modelContext)
        }
        refreshCollectState()
    }
    
    private func playNextEpisodeIfNeeded() {
        var moved = false
        withAnimation {
            moved = viewModel.playNext()
        }
        
        if moved {
            saveHistoryForCurrentEpisode()
        }
    }
    
    private func openFullScreenPlayer() {
        #if os(iOS)
        guard viewModel.isPlaying, viewModel.playUrl != nil else { return }
        fullScreen.isPresented = true
        #else
        guard viewModel.playUrl != nil else { return }
        appState.enterPlayerFullScreen()
        
        if let window = NSApp.keyWindow ?? NSApp.mainWindow,
           window.styleMask.contains(.fullScreen) {
            showFullScreen = true
            return
        }
        
        pendingMacWindowFullScreen = requestMacWindowFullScreen(enter: true)
        if !pendingMacWindowFullScreen {
            showFullScreen = true
        }
        #endif
    }
    
    #if os(macOS)
    @discardableResult
    private func requestMacWindowFullScreen(enter: Bool) -> Bool {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return false }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        guard enter != isFullScreen else { return false }
        window.toggleFullScreen(nil)
        return true
    }
    
    private func closeMacFullScreenOverlay() {
        pendingMacWindowFullScreen = false
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if window?.styleMask.contains(.fullScreen) == true {
            requestMacWindowFullScreen(enter: false)
            return
        }
        showFullScreen = false
        appState.exitPlayerFullScreen()
    }
    #endif
}

/// 全屏播放器
struct FullScreenPlayerView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var sourceSubtitles: [SourceSubtitle] = []
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var systemController: SystemPlayerSessionController? = nil
    var vlcController: VLCPlayerController? = nil
    var mpvController: MPVPlayerController? = nil
    var onCloseRequested: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            
            PlayerView(
                urlString: urlString,
                headers: headers,
                sourceSubtitles: sourceSubtitles,
                startPosition: startPosition,
                onProgressChanged: onProgressChanged,
                onPlaybackEnded: onPlaybackEnded,
                onToggleFullScreen: {
                    closeFullScreen()
                },
                isFullScreen: true,
                canPlayNext: canPlayNext,
                onPlayNext: onPlayNext,
                systemController: systemController,
                vlcController: vlcController,
                mpvController: mpvController
            )
        }
    }

    private func closeFullScreen() {
        if let onCloseRequested {
            onCloseRequested()
        } else {
            dismiss()
        }
    }
}

#if os(iOS)
/// 全屏会话由发起页持有，独立于具体剧集和视频输出视图的生命周期。
enum PlayerFullScreenState {
    case inline, presenting, presented, dismissing

    var isPresented: Bool {
        get { self == .presenting || self == .presented }
        set {
            if newValue, self == .inline {
                self = .presenting
            } else if !newValue, isPresented {
                self = .dismissing
            }
        }
    }

    mutating func didAppear(isPortraitPhone: Bool) -> Bool {
        guard self == .presenting else { return false }
        self = .presented
        return isPortraitPhone
    }

    mutating func didDismiss() {
        self = .inline
    }
}

extension View {
    func playerFullScreenCover<Playback: View>(
        _ state: Binding<PlayerFullScreenState>,
        @ViewBuilder content: @escaping () -> Playback
    ) -> some View {
        modifier(PlayerFullScreenCover(state: state, playback: content))
    }
}

private struct PlayerFullScreenCover<Playback: View>: ViewModifier {
    @Binding var state: PlayerFullScreenState
    let playback: () -> Playback
    @State private var rotatedScene: UIWindowScene?

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $state.isPresented, onDismiss: didDismiss) {
            ZStack {
                Color.black.ignoresSafeArea()
                playback()
            }
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .background(PlayerPresentationObserver(onPresented: didPresent))
        }
    }

    private func didPresent(in scene: UIWindowScene) {
        let portraitPhone = scene.traitCollection.userInterfaceIdiom == .phone && scene.interfaceOrientation.isPortrait
        guard state.didAppear(isPortraitPhone: portraitPhone) else { return }
        rotatedScene = scene
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
    }

    private func didDismiss() {
        // 等系统完成关闭动画后再恢复方向和内联画面，不在播放器消失时反向旋转。
        if let scene = rotatedScene, scene.interfaceOrientation.isLandscape {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
        rotatedScene = nil
        state.didDismiss()
    }
}

/// 从全屏容器取得所属窗口，并等呈现动画结束后才请求旋转。
private struct PlayerPresentationObserver: UIViewControllerRepresentable {
    let onPresented: (UIWindowScene) -> Void

    func makeUIViewController(context: Context) -> Observer {
        let controller = Observer()
        controller.view.isUserInteractionEnabled = false
        controller.onPresented = onPresented
        return controller
    }

    func updateUIViewController(_ controller: Observer, context: Context) {
        controller.onPresented = onPresented
    }

    final class Observer: UIViewController {
        var onPresented: ((UIWindowScene) -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let scene = view.window?.windowScene { onPresented?(scene) }
        }
    }
}
#endif

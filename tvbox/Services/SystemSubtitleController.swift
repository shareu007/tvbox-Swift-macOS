import AVFoundation
import Combine

/// 跟随 AVPlayerItem 的字幕会话，内联与全屏共用，异步结果不能覆盖下一集。
/// 同时支持视频内嵌字幕轨、源/网盘自动发现的外挂字幕以及用户手动添加的本地/iCloud 字幕文件。
@MainActor
final class SystemSubtitleController: ObservableObject {
    private static let externalTrackBaseID = 10_000

    let state = SubtitleState()
    @Published private(set) var activeExternalCaption: String?

    private var item: AVPlayerItem?
    private var group: AVMediaSelectionGroup?
    private var options: [AVMediaSelectionOption] = []
    private var embeddedTracks: [SubtitleTrack] = []
    private var sourceSubtitles: [SourceSubtitle] = []
    private var localSubtitles: [(id: Int, track: SubtitleTrack, cues: [ExternalSubtitleCue])] = []
    private var loadedSourceCues: [Int: [ExternalSubtitleCue]] = [:]
    private var failedSourceIDs = Set<Int>()
    private var activeExternalCues: [ExternalSubtitleCue] = []
    private var lastPlaybackSeconds: Double = 0

    private var loadTask: Task<Void, Never>?
    private var externalLoadTask: Task<Void, Never>?
    private var statusObserver: NSKeyValueObservation?
    private var selectionObserver: NSObjectProtocol?
    private var generation = UUID()
    private var externalLoadToken = UUID()
    private var nextLocalTrackID = 20_000
    private let loadRemoteSubtitle: (SourceSubtitle) async throws -> SourceSubtitleFile

    init(
        loadRemoteSubtitle: @escaping (SourceSubtitle) async throws -> SourceSubtitleFile = {
            try await SourceSubtitleLoader().load($0)
        }
    ) {
        self.loadRemoteSubtitle = loadRemoteSubtitle
    }

    deinit {
        loadTask?.cancel()
        externalLoadTask?.cancel()
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
    }

    func bind(to item: AVPlayerItem) {
        guard self.item !== item else { return }
        let preservedSourceSubtitles = sourceSubtitles
        reset()
        self.sourceSubtitles = preservedSourceSubtitles
        self.item = item
        rebuildTrackList()
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            Task { @MainActor [weak self] in
                guard self?.item === item else { return }
                self?.scheduleRefresh()
            }
        }
        selectionObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateSelectedTrack() }
        }
        scheduleRefresh()
    }

    func setSourceSubtitles(_ subtitles: [SourceSubtitle]) {
        let limited = Array(subtitles.prefix(64))
        guard limited != sourceSubtitles else { return }
        sourceSubtitles = limited
        loadedSourceCues.removeAll()
        failedSourceIDs.removeAll()
        externalLoadTask?.cancel()
        externalLoadTask = nil
        if let selected = state.selectedTrackID, isSourceTrackID(selected) {
            activeExternalCues = []
            activeExternalCaption = nil
        }
        rebuildTrackList()
        applySelection()
    }

    /// 手动导入本地 / iCloud 字幕文件并立即启用。
    @discardableResult
    func addLocalSubtitle(url: URL) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              data.count <= SourceSubtitleLoader.maximumBytes else {
            state.statusMessage = "无法读取该字幕文件或文件过大（上限 8 MB）"
            return false
        }
        let cues = ExternalSubtitleParser.parse(data: data, fileExtension: url.pathExtension)
        guard !cues.isEmpty else {
            state.statusMessage = "未解析到有效字幕内容（支持 SRT / ASS / SSA / VTT）"
            return false
        }
        let id = nextLocalTrackID
        nextLocalTrackID += 1
        let title = url.deletingPathExtension().lastPathComponent
        let track = SubtitleTrack(
            id: id,
            title: title.isEmpty ? "外挂字幕" : "\(title)（外挂）",
            language: ExternalSubtitleParser.inferredLanguage(from: title)
        )
        localSubtitles.append((id: id, track: track, cues: cues))
        state.statusMessage = nil
        rebuildTrackList()
        select(.track(id))
        return true
    }

    func updateTime(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lastPlaybackSeconds = seconds
        guard !activeExternalCues.isEmpty else {
            if activeExternalCaption != nil { activeExternalCaption = nil }
            return
        }
        let next = ExternalSubtitleParser.activeText(in: activeExternalCues, at: seconds)
        if activeExternalCaption != next {
            activeExternalCaption = next
        }
    }

    func reset() {
        generation = UUID()
        externalLoadToken = UUID()
        loadTask?.cancel()
        loadTask = nil
        externalLoadTask?.cancel()
        externalLoadTask = nil
        statusObserver = nil
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        selectionObserver = nil
        item = nil
        group = nil
        options = []
        embeddedTracks = []
        sourceSubtitles = []
        localSubtitles = []
        loadedSourceCues = [:]
        failedSourceIDs = []
        activeExternalCues = []
        activeExternalCaption = nil
        lastPlaybackSeconds = 0
        state.reset()
    }

    func select(_ selection: SubtitleSelection) {
        if case .track(let id) = selection, !state.tracks.contains(where: { $0.id == id }) { return }
        if case .track(let id) = selection {
            failedSourceIDs.remove(id)
        }
        state.selection = selection
        state.statusMessage = nil
        applySelection()
    }

    private func scheduleRefresh() {
        loadTask?.cancel()
        guard let item else { return }
        let generation = generation
        loadTask = Task { [weak self] in
            do {
                let group = try await item.asset.loadMediaSelectionGroup(for: .legible)
                guard let self, !Task.isCancelled, self.generation == generation, self.item === item else { return }
                self.group = group
                self.options = group?.options.filter(\.isPlayable) ?? []
                self.embeddedTracks = self.options.enumerated().map { index, option in
                    SubtitleTrack(id: index, title: option.displayName,
                                  language: option.extendedLanguageTag ?? option.locale?.identifier,
                                  isForced: option.hasMediaCharacteristic(.containsOnlyForcedSubtitles))
                }
                self.rebuildTrackList()
                self.state.isLoading = false
                self.applySelection()
            } catch {
                guard let self, !Task.isCancelled, self.generation == generation else { return }
                self.state.isLoading = false
                if self.sourceSubtitles.isEmpty && self.localSubtitles.isEmpty {
                    self.state.unavailableMessage = "当前视频未内嵌字幕，可点上方“添加外挂字幕”导入"
                } else {
                    self.applySelection()
                }
            }
        }
    }

    private var sourceSubtitleTracks: [SubtitleTrack] {
        sourceSubtitles.enumerated().map { offset, subtitle in
            SubtitleTrack(
                id: Self.externalTrackBaseID + offset,
                title: subtitle.title,
                language: subtitle.language ?? ExternalSubtitleParser.inferredLanguage(from: subtitle.title)
            )
        }
    }

    private func rebuildTrackList() {
        let merged = embeddedTracks + sourceSubtitleTracks + localSubtitles.map(\.track)
        if state.tracks != merged {
            state.tracks = merged
        }
        if !merged.isEmpty {
            state.isLoading = false
        }
    }

    private func isSourceTrackID(_ id: Int) -> Bool {
        let index = id - Self.externalTrackBaseID
        return index >= 0 && index < sourceSubtitles.count
    }

    private func applySelection() {
        let defaultID = group?.defaultOption.flatMap { options.firstIndex(of: $0) }
        let desiredID = state.desiredTrackID(defaultID: defaultID)

        guard let desiredID else {
            externalLoadTask?.cancel()
            externalLoadTask = nil
            activeExternalCues = []
            activeExternalCaption = nil
            if let item, let group {
                item.select(nil, in: group)
            }
            state.selectedTrackID = nil
            return
        }

        // 本地手动导入的外挂字幕
        if let local = localSubtitles.first(where: { $0.id == desiredID }) {
            externalLoadTask?.cancel()
            externalLoadTask = nil
            if let item, let group { item.select(nil, in: group) }
            activeExternalCues = local.cues
            state.selectedTrackID = desiredID
            state.statusMessage = nil
            updateTime(lastPlaybackSeconds)
            return
        }

        // 源 / 夸克网盘自动提供的远程外挂字幕
        if isSourceTrackID(desiredID) {
            if let item, let group { item.select(nil, in: group) }
            if let cached = loadedSourceCues[desiredID] {
                activeExternalCues = cached
                state.selectedTrackID = desiredID
                state.statusMessage = nil
                updateTime(lastPlaybackSeconds)
                return
            }
            guard !failedSourceIDs.contains(desiredID) else { return }
            loadRemoteSubtitleTrack(id: desiredID)
            return
        }

        // 视频内嵌字幕轨
        externalLoadTask?.cancel()
        externalLoadTask = nil
        activeExternalCues = []
        activeExternalCaption = nil
        guard let item, let group else { return }
        item.select(options.indices.contains(desiredID) ? options[desiredID] : nil, in: group)
        updateSelectedTrack()
    }

    private func loadRemoteSubtitleTrack(id: Int) {
        let index = id - Self.externalTrackBaseID
        guard sourceSubtitles.indices.contains(index) else { return }
        let subtitle = sourceSubtitles[index]
        externalLoadTask?.cancel()
        let token = UUID()
        externalLoadToken = token
        state.statusMessage = "正在加载外挂字幕…"
        let loader = loadRemoteSubtitle
        externalLoadTask = Task { [weak self] in
            do {
                let file = try await loader(subtitle)
                let data = try Data(contentsOf: file.url)
                let cues = ExternalSubtitleParser.parse(data: data, fileExtension: file.url.pathExtension)
                guard let self, !Task.isCancelled, self.externalLoadToken == token else { return }
                guard !cues.isEmpty else {
                    self.failedSourceIDs.insert(id)
                    self.state.statusMessage = "外挂字幕内容为空或格式暂不支持"
                    return
                }
                self.loadedSourceCues[id] = cues
                self.state.statusMessage = nil
                self.applySelection()
            } catch {
                guard let self, !Task.isCancelled, self.externalLoadToken == token else { return }
                self.failedSourceIDs.insert(id)
                self.state.statusMessage = "外挂字幕加载失败，可重新选择重试"
            }
        }
    }

    private func updateSelectedTrack() {
        // 当前激活的是外挂字幕时，不被内嵌轨 nil 回调覆盖选中态。
        if let selected = state.selectedTrackID, selected >= Self.externalTrackBaseID {
            return
        }
        guard let item, let group else { return }
        state.selectedTrackID = item.currentMediaSelection.selectedMediaOption(in: group)
            .flatMap { options.firstIndex(of: $0) }
    }
}

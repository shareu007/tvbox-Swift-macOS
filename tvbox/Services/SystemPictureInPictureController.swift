import AVFoundation
import AVKit
import Combine

/// 系统播放器（AVPlayer）画中画控制器：支持 iOS / iPadOS 与 macOS。
/// 在内联播放器与全屏视图之间共享，并在开启画中画期间保护播放会话不被提前释放。
@MainActor
final class SystemPictureInPictureController: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published private(set) var isSupported: Bool
    @Published private(set) var isPossible = false
    @Published private(set) var isActive = false

    private var pipController: AVPictureInPictureController?
    private weak var attachedLayer: AVPlayerLayer?
    private var observations: [NSKeyValueObservation] = []
    private var deferredStopHandler: (() -> Void)?

    override init() {
        self.isSupported = AVPictureInPictureController.isPictureInPictureSupported()
        super.init()
    }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    /// 读取设置中的画中画开关（默认开启）。
    nonisolated static var isEnabledInSettings: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: HawkConfig.PLAY_PIP_ENABLED) == nil {
            return true
        }
        return defaults.bool(forKey: HawkConfig.PLAY_PIP_ENABLED)
    }

    /// iOS 开启画中画与后台音频前必须激活 playback 类别的音频会话。
    static func configureAudioSessionForPlayback() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback || session.mode != .moviePlayback {
                try session.setCategory(.playback, mode: .moviePlayback)
            }
            try session.setActive(true)
        } catch {
            #if DEBUG
            print("[PiP] Failed to configure AVAudioSession: \(error)")
            #endif
        }
        #endif
    }

    func attach(to layer: AVPlayerLayer) {
        let supported = AVPictureInPictureController.isPictureInPictureSupported()
        if isSupported != supported { isSupported = supported }
        guard supported else { return }
        if attachedLayer === layer, pipController != nil {
            return
        }
        // 画中画处于激活态时不能替换正在呈现浮窗的控制器。
        if isActive {
            return
        }

        teardownController()
        Self.configureAudioSessionForPlayback()
        guard let controller = AVPictureInPictureController(playerLayer: layer) else {
            isPossible = false
            return
        }
        controller.delegate = self
        #if os(iOS)
        controller.canStartPictureInPictureAutomaticallyFromInline = Self.isEnabledInSettings
        #endif
        attachedLayer = layer
        pipController = controller
        isPossible = controller.isPictureInPicturePossible
        isActive = controller.isPictureInPictureActive

        observations = [
            controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] ctrl, _ in
                let possible = ctrl.isPictureInPicturePossible
                Task { @MainActor [weak self] in
                    self?.isPossible = possible
                }
            },
            controller.observe(\.isPictureInPictureActive, options: [.new]) { [weak self] ctrl, _ in
                let active = ctrl.isPictureInPictureActive
                Task { @MainActor [weak self] in
                    self?.isActive = active
                }
            }
        ]
    }

    func detach(from layer: AVPlayerLayer) {
        guard attachedLayer === layer else { return }
        guard !isActive else { return }
        teardownController()
    }

    func setEnabled(_ enabled: Bool) {
        #if os(iOS)
        pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
        #endif
        if !enabled, let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
    }

    func toggle() {
        guard Self.isEnabledInSettings, let controller = pipController else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            Self.configureAudioSessionForPlayback()
            guard controller.isPictureInPicturePossible else { return }
            controller.startPictureInPicture()
        }
    }

    /// 若当前正处于画中画播放，则推迟释放播放器直到画中画关闭。
    func deferStopUntilPictureInPictureEnds(_ stopHandler: @escaping () -> Void) -> Bool {
        guard isActive else { return false }
        deferredStopHandler = stopHandler
        return true
    }

    func cancelDeferredStop() {
        deferredStopHandler = nil
    }

    func reset() {
        deferredStopHandler = nil
        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        teardownController()
    }

    private func teardownController() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        pipController?.delegate = nil
        pipController = nil
        attachedLayer = nil
        isPossible = false
        isActive = false
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.isActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isActive = false
            if let deferred = self.deferredStopHandler {
                self.deferredStopHandler = nil
                deferred()
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            self?.isActive = false
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor [weak self] in
            self?.deferredStopHandler = nil
            completionHandler(true)
        }
    }
}

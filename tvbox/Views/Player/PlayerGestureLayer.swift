#if os(iOS)
import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

// MARK: - Gesture Mode Enum

/// 手势模式枚举 - 表示当前激活的手势类型
enum PlayerGestureMode: Equatable {
    case none
    case seeking(offset: Double)
    case adjustingBrightness(delta: CGFloat)
    case adjustingVolume(delta: CGFloat)
}

// MARK: - Hidden System Volume Bridge

/// 通过隐藏的 MPVolumeView 控制系统硬件音量（同时抑制系统默认大弹窗）。
@MainActor
final class SystemVolumeBridge: ObservableObject {
    fileprivate weak var slider: UISlider?

    var currentVolume: CGFloat {
        if let slider {
            return CGFloat(slider.value)
        }
        return CGFloat(AVAudioSession.sharedInstance().outputVolume)
    }

    func setVolume(_ value: CGFloat) {
        let clamped = Float(max(0.0, min(1.0, value)))
        guard let slider else { return }
        if abs(slider.value - clamped) > 0.001 {
            slider.setValue(clamped, animated: false)
            slider.sendActions(for: .valueChanged)
        }
    }
}

private struct HiddenSystemVolumeView: UIViewRepresentable {
    let bridge: SystemVolumeBridge

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        bindSlider(in: view)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        bindSlider(in: uiView)
    }

    private func bindSlider(in view: MPVolumeView) {
        if let slider = view.subviews.compactMap({ $0 as? UISlider }).first {
            bridge.slider = slider
        } else {
            DispatchQueue.main.async {
                if let slider = view.subviews.compactMap({ $0 as? UISlider }).first {
                    bridge.slider = slider
                }
            }
        }
    }
}

// MARK: - Native UIKit Gesture Surface

/// 使用原生 UIGestureRecognizer 处理单击、双击、拖动、捏合与长按，
/// 彻底避免 SwiftUI 多手势叠加导致单击呼出控制栏失效的问题。
private struct PlayerGestureTouchSurface: UIViewRepresentable {
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    let onPanBegan: (CGPoint, CGSize) -> Void
    let onPanChanged: (CGSize, CGSize) -> Void
    let onPanEnded: () -> Void
    let onPinchChanged: (CGFloat) -> Void
    let onPinchEnded: (CGFloat) -> Void
    let onLongPressChanged: (Bool) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onSingleTap: () -> Void
        var onDoubleTap: () -> Void
        var onPanBegan: (CGPoint, CGSize) -> Void
        var onPanChanged: (CGSize, CGSize) -> Void
        var onPanEnded: () -> Void
        var onPinchChanged: (CGFloat) -> Void
        var onPinchEnded: (CGFloat) -> Void
        var onLongPressChanged: (Bool) -> Void

        private var isLongPressing = false

        init(
            onSingleTap: @escaping () -> Void,
            onDoubleTap: @escaping () -> Void,
            onPanBegan: @escaping (CGPoint, CGSize) -> Void,
            onPanChanged: @escaping (CGSize, CGSize) -> Void,
            onPanEnded: @escaping () -> Void,
            onPinchChanged: @escaping (CGFloat) -> Void,
            onPinchEnded: @escaping (CGFloat) -> Void,
            onLongPressChanged: @escaping (Bool) -> Void
        ) {
            self.onSingleTap = onSingleTap
            self.onDoubleTap = onDoubleTap
            self.onPanBegan = onPanBegan
            self.onPanChanged = onPanChanged
            self.onPanEnded = onPanEnded
            self.onPinchChanged = onPinchChanged
            self.onPinchEnded = onPinchEnded
            self.onLongPressChanged = onLongPressChanged
        }

        @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            onSingleTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            onDoubleTap()
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard !isLongPressing, let view = recognizer.view else { return }
            let translation = recognizer.translation(in: view)
            let size = view.bounds.size
            switch recognizer.state {
            case .began:
                let startLocation = recognizer.location(in: view)
                onPanBegan(startLocation, size)
                onPanChanged(CGSize(width: translation.x, height: translation.y), size)
            case .changed:
                onPanChanged(CGSize(width: translation.x, height: translation.y), size)
            case .ended, .cancelled, .failed:
                onPanEnded()
            default:
                break
            }
        }

        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            guard !isLongPressing else { return }
            switch recognizer.state {
            case .began, .changed:
                onPinchChanged(recognizer.scale)
            case .ended, .cancelled, .failed:
                onPinchEnded(recognizer.scale)
            default:
                break
            }
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                isLongPressing = true
                onLongPressChanged(true)
            case .ended, .cancelled, .failed:
                if isLongPressing {
                    isLongPressing = false
                    onLongPressChanged(false)
                }
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // 不与外层 ScrollView 同时响应，避免在竖屏滑动调亮度/音量时带偏页面滚动；
            // 单击/双击/拖动/捏合/长按之间彼此互斥，保证状态明确。
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSingleTap: onSingleTap,
            onDoubleTap: onDoubleTap,
            onPanBegan: onPanBegan,
            onPanChanged: onPanChanged,
            onPanEnded: onPanEnded,
            onPinchChanged: onPinchChanged,
            onPinchEnded: onPinchEnded,
            onLongPressChanged: onLongPressChanged
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        singleTap.require(toFail: doubleTap)

        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePan(_:))
        )
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator

        let pinch = UIPinchGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePinch(_:))
        )
        pinch.delegate = context.coordinator

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 15
        longPress.delegate = context.coordinator

        // 快速单击不应等待长按失败；长按失败条件由 UIKit 自动按时长判断。
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        view.addGestureRecognizer(longPress)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onDoubleTap = onDoubleTap
        context.coordinator.onPanBegan = onPanBegan
        context.coordinator.onPanChanged = onPanChanged
        context.coordinator.onPanEnded = onPanEnded
        context.coordinator.onPinchChanged = onPinchChanged
        context.coordinator.onPinchEnded = onPinchEnded
        context.coordinator.onLongPressChanged = onLongPressChanged
    }
}

// MARK: - PlayerGestureLayer

/// 播放器手势交互层 - 覆盖在播放器上方的透明手势识别层
/// 支持：
/// - 单击：可靠呼出 / 隐藏播放控制栏
/// - 双击：播放 / 暂停
/// - 水平滑动：快进 / 快退（带进度条与时间差提示）
/// - 左侧上下滑动：实时调节屏幕亮度
/// - 右侧上下滑动：实时调节系统音量
/// - 长按屏幕：2.0x 倍速快进，松手恢复原倍速
/// - 双指捏合：画面缩放（1.0x ~ 3.0x）
struct PlayerGestureLayer: View {
    // MARK: - Callbacks
    /// 提交指示器显示的绝对时间，避免松手时叠加播放期间流逝的时间。
    let onSeek: (Double) -> Void
    let onTogglePlayPause: () -> Void
    let onToggleControls: () -> Void
    let onZoomChanged: (CGFloat) -> Void
    var onFastForwardChanged: ((Bool) -> Void)? = nil
    var onVolumeChanged: ((CGFloat) -> Void)? = nil

    // MARK: - Properties
    let currentTime: Double
    let duration: Double

    // MARK: - State
    private enum LockedDragAxis {
        case horizontal
        case brightness
        case volume
    }

    @StateObject private var volumeBridge = SystemVolumeBridge()
    @State private var gestureMode: PlayerGestureMode = .none
    @State private var lockedAxis: LockedDragAxis?
    @State private var zoomScale: CGFloat = 1.0
    @State private var activeZoomScale: CGFloat?
    @State private var showIndicator = false
    @State private var dragStartX: CGFloat = 0
    @State private var dragStartTime: Double = 0
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: CGFloat = 0.5
    @State private var displayedBrightness: CGFloat = 0.5
    @State private var displayedVolume: CGFloat = 0.5
    @State private var isFastForwarding = false

    // MARK: - Pure Computation Functions

    /// 根据起始位置和滑动方向确定手势类型
    static func classifyGesture(
        startX: CGFloat,
        containerWidth: CGFloat,
        translation: CGSize,
        threshold: CGFloat = 10
    ) -> PlayerGestureMode {
        let absH = abs(translation.width)
        let absV = abs(translation.height)

        // 水平优先判定（快进快退）
        if absH > absV && absH > threshold {
            let safeWidth = max(containerWidth, 1)
            let normalizedOffset = translation.width / safeWidth
            let offset = Double(normalizedOffset) * 120.0 // 滑满屏幕 = 120秒
            return .seeking(offset: offset)
        }

        // 垂直判定：左半区域 = 亮度，右半区域 = 音量
        if absV > threshold {
            let isLeftHalf = startX < containerWidth / 2
            let delta = -translation.height / 300.0 // 向上为正
            if isLeftHalf {
                return .adjustingBrightness(delta: delta)
            } else {
                return .adjustingVolume(delta: delta)
            }
        }

        return .none
    }

    /// 计算快进快退目标时间（带边界钳制）
    static func computeSeekTarget(
        currentTime: Double,
        offset: Double,
        duration: Double
    ) -> Double {
        let target = currentTime + offset
        return max(0, min(target, duration))
    }

    /// 钳制调节值到 [0, 1] 范围
    static func clampAdjustment(
        currentValue: CGFloat,
        delta: CGFloat
    ) -> CGFloat {
        return max(0.0, min(1.0, currentValue + delta))
    }

    /// 钳制缩放值到 [minZoom, maxZoom] 范围
    static func clampZoom(
        scale: CGFloat,
        minZoom: CGFloat = 1.0,
        maxZoom: CGFloat = 3.0
    ) -> CGFloat {
        return max(minZoom, min(maxZoom, scale))
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            HiddenSystemVolumeView(bridge: volumeBridge)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)

            PlayerGestureTouchSurface(
                onSingleTap: {
                    onToggleControls()
                },
                onDoubleTap: {
                    HapticManager.shared.lightImpact()
                    onTogglePlayPause()
                },
                onPanBegan: { startLocation, _ in
                    dragStartX = startLocation.x
                    dragStartTime = currentTime
                    dragStartBrightness = currentScreenBrightness()
                    dragStartVolume = volumeBridge.currentVolume
                    lockedAxis = nil
                },
                onPanChanged: { translation, containerSize in
                    handlePanChanged(translation: translation, containerSize: containerSize)
                },
                onPanEnded: {
                    handlePanEnded()
                },
                onPinchChanged: { scale in
                    let newScale = Self.clampZoom(scale: scale * zoomScale)
                    activeZoomScale = newScale
                    onZoomChanged(newScale)
                    lockedAxis = nil
                    gestureMode = .none
                    if !showIndicator {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showIndicator = true
                        }
                    }
                },
                onPinchEnded: { scale in
                    let finalScale = Self.clampZoom(scale: scale * zoomScale)
                    zoomScale = finalScale < 1.05 ? 1.0 : finalScale
                    activeZoomScale = nil
                    onZoomChanged(zoomScale)
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showIndicator = false
                    }
                },
                onLongPressChanged: { active in
                    guard onFastForwardChanged != nil else { return }
                    if active {
                        guard !isFastForwarding, lockedAxis == nil else { return }
                        isFastForwarding = true
                        HapticManager.shared.lightImpact()
                        onFastForwardChanged?(true)
                    } else if isFastForwarding {
                        isFastForwarding = false
                        onFastForwardChanged?(false)
                    }
                }
            )
        }
        .overlay { gestureIndicatorOverlay }
        .overlay(alignment: .top) { fastForwardBanner }
        .onDisappear {
            if isFastForwarding {
                isFastForwarding = false
                onFastForwardChanged?(false)
            }
        }
    }

    // MARK: - Pan Handling

    private func handlePanChanged(translation: CGSize, containerSize: CGSize) {
        guard !isFastForwarding else { return }

        if lockedAxis == nil {
            let initialMode = Self.classifyGesture(
                startX: dragStartX,
                containerWidth: containerSize.width,
                translation: translation
            )
            switch initialMode {
            case .seeking:
                lockedAxis = .horizontal
                HapticManager.shared.lightImpact()
            case .adjustingBrightness:
                lockedAxis = .brightness
                HapticManager.shared.lightImpact()
            case .adjustingVolume:
                lockedAxis = .volume
                HapticManager.shared.lightImpact()
            case .none:
                return
            }
        }

        guard let axis = lockedAxis else { return }
        let safeWidth = max(containerSize.width, 1)
        let verticalScale = max(min(containerSize.height * 0.75, 280), 160)

        switch axis {
        case .horizontal:
            let offset = Double(translation.width / safeWidth) * 120.0
            gestureMode = .seeking(offset: offset)
        case .brightness:
            let delta = -translation.height / verticalScale
            let target = Self.clampAdjustment(currentValue: dragStartBrightness, delta: delta)
            displayedBrightness = target
            setScreenBrightness(target)
            gestureMode = .adjustingBrightness(delta: delta)
        case .volume:
            let delta = -translation.height / verticalScale
            let target = Self.clampAdjustment(currentValue: dragStartVolume, delta: delta)
            displayedVolume = target
            volumeBridge.setVolume(target)
            onVolumeChanged?(target)
            gestureMode = .adjustingVolume(delta: delta)
        }

        if !showIndicator {
            withAnimation(.easeInOut(duration: 0.15)) {
                showIndicator = true
            }
        }
    }

    private func handlePanEnded() {
        if case .seeking(let offset) = gestureMode {
            if duration > 0 {
                let target = Self.computeSeekTarget(
                    currentTime: dragStartTime,
                    offset: offset,
                    duration: duration
                )
                onSeek(target)
            } else {
                onSeek(max(0, dragStartTime + offset))
            }
        }

        lockedAxis = nil
        gestureMode = .none
        withAnimation(.easeInOut(duration: 0.2)) {
            showIndicator = false
        }
    }

    // MARK: - Fast Forward Banner

    @ViewBuilder
    private var fastForwardBanner: some View {
        if isFastForwarding {
            HStack(spacing: 6) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 12, weight: .bold))
                Text("2.0x 倍速播放中")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.black.opacity(0.68), in: Capsule())
            .padding(.top, 14)
            .transition(.opacity.combined(with: .scale(scale: 0.95)))
            .allowsHitTesting(false)
        }
    }

    // MARK: - Gesture Indicator Overlay

    @ViewBuilder
    private var gestureIndicatorOverlay: some View {
        if showIndicator {
            VStack(spacing: 8) {
                indicatorContent
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var indicatorContent: some View {
        if let activeZoomScale {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.title3.weight(.semibold))
                .foregroundColor(.white)
            Text(String(format: "%.1fx", activeZoomScale))
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundColor(.white)
        } else {
            switch gestureMode {
            case .seeking(let offset):
                let hasDuration = duration > 0
                let target = hasDuration
                    ? Self.computeSeekTarget(currentTime: dragStartTime, offset: offset, duration: duration)
                    : max(0, dragStartTime + offset)
                let deltaSeconds = Int((target - dragStartTime).rounded())
                let deltaText = deltaSeconds >= 0 ? "+\(deltaSeconds)s" : "\(deltaSeconds)s"
                HStack(spacing: 6) {
                    Image(systemName: deltaSeconds >= 0 ? "forward.fill" : "backward.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                    Text(deltaText)
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.9))
                }
                Text(hasDuration ? "\(formatTime(target)) / \(formatTime(duration))" : formatTime(target))
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundColor(.white)
                if hasDuration {
                    progressBar(value: CGFloat(target / max(duration, 1)), tint: .white)
                }

            case .adjustingBrightness:
                Image(systemName: displayedBrightness < 0.35 ? "sun.min.fill" : "sun.max.fill")
                    .font(.title2)
                    .foregroundColor(.yellow)
                progressBar(value: displayedBrightness, tint: .yellow)
                Text("亮度 \(Int((displayedBrightness * 100).rounded()))%")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white)

            case .adjustingVolume:
                Image(systemName: volumeIcon(for: displayedVolume))
                    .font(.title2)
                    .foregroundColor(.white)
                progressBar(value: displayedVolume, tint: .white)
                Text("音量 \(Int((displayedVolume * 100).rounded()))%")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white)

            case .none:
                EmptyView()
            }
        }
    }

    private func progressBar(value: CGFloat, tint: Color) -> some View {
        let clamped = max(0, min(1, value))
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.25))
                .frame(width: 120, height: 4)
            Capsule()
                .fill(tint)
                .frame(width: max(4, 120 * clamped), height: 4)
        }
    }

    private func volumeIcon(for level: CGFloat) -> String {
        if level <= 0.01 { return "speaker.slash.fill" }
        if level < 0.45 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    // MARK: - Screen Brightness Helpers

    private func activeScreen() -> UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.screen
            ?? UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.screen }
                .first
    }

    private func currentScreenBrightness() -> CGFloat {
        activeScreen()?.brightness ?? 0.5
    }

    private func setScreenBrightness(_ value: CGFloat) {
        activeScreen()?.brightness = max(0.0, min(1.0, value))
    }

    // MARK: - Helpers

    private func formatTime(_ seconds: Double) -> String {
        let totalSeconds = Int(max(0, seconds))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%02d:%02d", minutes, secs)
        }
    }
}
#endif

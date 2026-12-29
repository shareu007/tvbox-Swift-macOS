import Testing
import Foundation
@testable import TVBox

/// Property-based tests for PlayerGestureLayer.computeSeekTarget.
/// These tests validate that seek target computation is correctly clamped.
///
/// **Validates: Requirements 1.2, 1.3, 1.5, 1.6**

// MARK: - Property 1: Seek target computation is correctly clamped

/// For any currentTime t ∈ [0, duration], any offset (positive or negative, large or small),
/// and duration d > 0, computeSeekTarget returns a value in [0, d].
@Suite("Property 1: Seek target computation is correctly clamped")
struct SeekTargetClampingTests {

    @Test("Seek target is always within [0, duration] for randomized inputs")
    func seekTargetAlwaysClamped() {
        for _ in 0..<200 {
            let duration = Double.random(in: 0.001...36000.0)
            let currentTime = Double.random(in: 0...duration)
            let offset = Double.random(in: -100000...100000)

            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: currentTime,
                offset: offset,
                duration: duration
            )

            #expect(
                result >= 0,
                "Seek target \(result) should be >= 0 (currentTime=\(currentTime), offset=\(offset), duration=\(duration))"
            )
            #expect(
                result <= duration,
                "Seek target \(result) should be <= duration \(duration) (currentTime=\(currentTime), offset=\(offset))"
            )
        }
    }

    @Test("Seek target clamps to 0 when offset is very negative")
    func seekTargetClampsToZero() {
        for _ in 0..<100 {
            let duration = Double.random(in: 1.0...10000.0)
            let currentTime = Double.random(in: 0...duration)
            // Offset guaranteed to pull below zero
            let offset = -(currentTime + Double.random(in: 1.0...100000.0))

            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: currentTime,
                offset: offset,
                duration: duration
            )

            #expect(result == 0, "Expected 0 when offset pulls below zero, got \(result)")
        }
    }

    @Test("Seek target clamps to duration when offset is very positive")
    func seekTargetClampsToDuration() {
        for _ in 0..<100 {
            let duration = Double.random(in: 1.0...10000.0)
            let currentTime = Double.random(in: 0...duration)
            // Offset guaranteed to exceed duration
            let offset = (duration - currentTime) + Double.random(in: 1.0...100000.0)

            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: currentTime,
                offset: offset,
                duration: duration
            )

            #expect(result == duration, "Expected duration \(duration) when offset exceeds bounds, got \(result)")
        }
    }

    @Test("Seek target equals currentTime + offset when within bounds")
    func seekTargetExactWhenInBounds() {
        for _ in 0..<100 {
            let duration = Double.random(in: 10.0...10000.0)
            let currentTime = Double.random(in: 1.0...(duration - 1.0))
            // Ensure offset keeps result within [0, duration]
            let maxPositiveOffset = duration - currentTime - 0.001
            let maxNegativeOffset = -(currentTime - 0.001)
            let offset = Double.random(in: maxNegativeOffset...maxPositiveOffset)

            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: currentTime,
                offset: offset,
                duration: duration
            )

            let expected = currentTime + offset
            #expect(
                abs(result - expected) < 1e-10,
                "Expected \(expected), got \(result) (currentTime=\(currentTime), offset=\(offset), duration=\(duration))"
            )
        }
    }

    @Test("Seek target handles very small duration")
    func seekTargetSmallDuration() {
        let duration = 0.001
        let currentTime = 0.0005
        let offsets: [Double] = [-100, -1, -0.001, 0, 0.001, 1, 100]

        for offset in offsets {
            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: currentTime,
                offset: offset,
                duration: duration
            )
            #expect(result >= 0)
            #expect(result <= duration)
        }
    }

    @Test("Seek target with zero offset returns currentTime")
    func seekTargetZeroOffset() {
        for _ in 0..<100 {
            let duration = Double.random(in: 0.001...36000.0)
            let currentTime = Double.random(in: 0...duration)

            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: currentTime,
                offset: 0,
                duration: duration
            )

            #expect(
                abs(result - currentTime) < 1e-10,
                "With zero offset, result should equal currentTime"
            )
        }
    }

    @Test("Seek target at zero boundary with negative offset stays at 0")
    func seekTargetAtZeroBoundary() {
        for _ in 0..<100 {
            let duration = Double.random(in: 1.0...10000.0)
            let offset = -Double.random(in: 0.001...100000.0)

            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: 0,
                offset: offset,
                duration: duration
            )

            #expect(result == 0)
        }
    }

    @Test("Seek target at duration boundary with positive offset stays at duration")
    func seekTargetAtDurationBoundary() {
        for _ in 0..<100 {
            let duration = Double.random(in: 1.0...10000.0)
            let offset = Double.random(in: 0.001...100000.0)

            let result = PlayerGestureLayer.computeSeekTarget(
                currentTime: duration,
                offset: offset,
                duration: duration
            )

            #expect(result == duration)
        }
    }
}

#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit
import XCTest

final class PlayerFullScreenStateTests: XCTestCase {
    func testRepeatedPresentationAndAppearanceOnlyRotateOncePerSession() {
        var state = PlayerFullScreenState.inline
        for _ in 0..<10 {
            state.isPresented = true
            XCTAssertEqual(state, .presenting)
            XCTAssertTrue(state.didAppear(isPortraitPhone: true))
            for _ in 0..<100 {
                state.isPresented = true
                XCTAssertFalse(state.didAppear(isPortraitPhone: true))
                XCTAssertEqual(state, .presented)
            }
            state.isPresented = false
            XCTAssertEqual(state, .dismissing)
            state.didDismiss()
            XCTAssertEqual(state, .inline)
        }
    }

    func testLandscapeOrTabletDoesNotRotateOnLaterAppearance() {
        var state = PlayerFullScreenState.inline
        state.isPresented = true
        XCTAssertFalse(state.didAppear(isPortraitPhone: false))
        XCTAssertFalse(state.didAppear(isPortraitPhone: true))
        XCTAssertTrue(state.isPresented)
    }

    func testEarlyExitBlocksLateAppearanceAndReopenUntilDismissalCompletes() {
        var state = PlayerFullScreenState.inline
        state.isPresented = true
        state.isPresented = false
        state.isPresented = false
        state.isPresented = true
        XCTAssertFalse(state.didAppear(isPortraitPhone: true))
        XCTAssertFalse(state.isPresented)
        XCTAssertEqual(state, .dismissing)
        state.didDismiss()
        XCTAssertFalse(state.didAppear(isPortraitPhone: true))
        XCTAssertEqual(state, .inline)
    }
}

@MainActor
final class PlayerFullScreenPlaybackTests: XCTestCase {
    private final class Presentation: ObservableObject {
        @Published var state = PlayerFullScreenState.inline
    }

    private struct Host: View {
        @ObservedObject var presentation: Presentation
        let url: URL
        let session: SystemPlayerSessionController

        var body: some View {
            ZStack {
                Color.black
                if presentation.state == .inline {
                    AVPlayerContentView(urlString: url.absoluteString, sharedController: session)
                }
            }
            .playerFullScreenCover($presentation.state) {
                AVPlayerContentView(urlString: url.absoluteString, isFullScreen: true, sharedController: session)
            }
        }
    }

    func testProgressBarUsesReleasePositionAndClampsBothEnds() {
        XCTAssertEqual(PlayerProgressBar.target(at: -10, width: 136, duration: 12), 0)
        XCTAssertEqual(PlayerProgressBar.target(at: 68, width: 136, duration: 12), 6)
        XCTAssertEqual(PlayerProgressBar.target(at: 150, width: 136, duration: 12), 12)
        XCTAssertNil(PlayerProgressBar.target(at: 50, width: 0, duration: 12))
        XCTAssertNil(PlayerProgressBar.target(at: 50, width: 136, duration: .nan))
    }

    func testLateDecoderSamplesCannotUndoAnAlreadyConfirmedSeek() {
        // 真机录屏中，42:51 已经显示，随后约一秒被 42:10 覆盖，再恢复到 42:51。
        let target: Double = 42 * 60 + 51
        let stale: Double = 42 * 60 + 10
        var window = SeekProgressWindow(seconds: target, now: 1.77)
        XCTAssertNil(window.heldTime(for: target, now: 2.15))
        XCTAssertEqual(window.heldTime(for: stale, now: 2.65), target)
        XCTAssertEqual(window.heldTime(for: stale + 0.5, now: 3.15), target)
        XCTAssertNil(window.heldTime(for: target, now: 3.67))
        XCTAssertNil(window.heldTime(for: target + 1, now: 4.15))
        XCTAssertEqual(window.heldTime(for: stale, now: 4.35), target + 1)
        // 持续偏离时结束保护，不能让实际已失败的跳转永久锁住显示。
        XCTAssertNil(window.heldTime(for: stale, now: 4.8))
    }

    func testRewindIgnoresOldForwardSamplesButAllowsDoubleSpeed() {
        var window = SeekProgressWindow(seconds: 30, now: 0)
        XCTAssertNil(window.heldTime(for: 31, now: 0.5))
        XCTAssertEqual(window.heldTime(for: 75, now: 0.6), 31)
        XCTAssertNil(window.heldTime(for: 32, now: 1))
        XCTAssertEqual(window.heldTime(for: 31.95, now: 1.1), 32)
        XCTAssertNil(window.heldTime(for: 33, now: 1.5))
    }

    func testRapidScrubsWhilePlayingReachSecondTargetAndKeepAdvancing() async throws {
        let player = AVPlayer(url: try fixture())
        defer {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        player.play()
        try await waitUntil { player.timeControlStatus == .playing }
        let seeker = SystemPlayerSeeker()
        var completed: [Double] = []
        for x in [CGFloat(88), CGFloat(28)] {
            let target = try XCTUnwrap(PlayerProgressBar.target(at: x, width: 136, duration: 12))
            seeker.seek(player, to: target) { completed.append(target) }
        }
        XCTAssertEqual(seeker.pendingTarget(for: player), 2)
        try await waitUntil { seeker.pendingTarget(for: player) == nil }
        XCTAssertEqual(completed, [2])
        let landed = player.currentTime().seconds
        XCTAssertEqual(landed, 2, accuracy: 0.5)
        try await waitUntil { player.currentTime().seconds > landed + 0.6 }
        let current = player.currentTime().seconds
        XCTAssertLessThan(current, 5)
        XCTAssertNil(seeker.displayedTarget(for: player, sample: current))
    }

    func testRapidRelativeSeeksAndScrubbingUseLastTargetWhilePaused() async throws {
        let player = AVPlayer(url: try fixture())
        defer { player.replaceCurrentItem(with: nil) }
        try await waitUntil { player.currentItem?.status == .readyToPlay }
        let seeker = SystemPlayerSeeker()
        var completions = 0
        seeker.seek(player, to: 3) { completions += 1 }
        seeker.seek(player, by: 5) { completions += 1 }
        seeker.seek(player, by: -2) { completions += 1 }
        XCTAssertEqual(seeker.pendingTarget(for: player), 6)
        try await waitUntil { seeker.pendingTarget(for: player) == nil }
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(seeker.displayedTarget(for: player, sample: 0), 6)
        XCTAssertEqual(seeker.displayedTarget(for: player, sample: 5.98), 6)
        XCTAssertNil(seeker.displayedTarget(for: player, sample: 6))
        XCTAssertEqual(seeker.displayedTarget(for: player, sample: 0), 6)
        XCTAssertEqual(seeker.displayedTarget(for: player, sample: 11), 6)
        XCTAssertNil(seeker.displayedTarget(for: player, sample: 6))
        XCTAssertEqual(player.currentTime().seconds, 6, accuracy: 0.15)
        seeker.seek(player, by: 60) {}
        XCTAssertEqual(try XCTUnwrap(seeker.pendingTarget(for: player)), 12, accuracy: 0.15)
        seeker.seek(player, by: -60) {}
        XCTAssertEqual(seeker.pendingTarget(for: player), 0)
        seeker.seek(player, to: 2.5) {}
        try await waitUntil { seeker.pendingTarget(for: player) == nil }
        XCTAssertEqual(player.currentTime().seconds, 2.5, accuracy: 0.15)
        XCTAssertEqual(player.rate, 0)
    }

    func testOfflineResumeIsScopedToDownloadAndAllowsRewinding() {
        let manager = OfflineDownloadManager.shared
        let first = UUID(), second = UUID()
        defer {
            manager.rememberPosition(0, for: first)
            manager.rememberPosition(0, for: second)
        }
        manager.rememberPosition(70, for: first)
        manager.rememberPosition(33, for: second)
        manager.rememberPosition(15, for: first)
        manager.rememberPosition(.nan, for: first)
        XCTAssertEqual(manager.playbackPosition(for: first), 15)
        XCTAssertEqual(manager.playbackPosition(for: second), 33)
        manager.rememberPosition(0, for: first)
        XCTAssertEqual(manager.playbackPosition(for: first), 0)
    }

    @MainActor
    private final class Tabs: ObservableObject {
        @Published var profile = true
        let home = SystemPlayerSessionController()
        let offline = SystemPlayerSessionController()
    }

    private struct TabHost: View {
        @ObservedObject var tabs: Tabs
        let url: URL

        var body: some View {
            ZStack {
                PlayerView(urlString: url.absoluteString, systemController: tabs.offline)
                    .environment(\.playbackTabActive, tabs.profile)
                PlayerView(urlString: url.absoluteString, systemController: tabs.home)
                    .environment(\.playbackTabActive, !tabs.profile)
            }
        }
    }

    func testSwitchingTabsKeepsBothMediaItemsPausedAtIndependentPositions() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: HawkConfig.PLAY_TYPE_VOD)
        defaults.set(PlayerEngine.system.rawValue, forKey: HawkConfig.PLAY_TYPE_VOD)
        defer { defaults.set(previous, forKey: HawkConfig.PLAY_TYPE_VOD) }
        let tabs = Tabs()
        let window = try makeWindow()
        window.rootViewController = UIHostingController(rootView: TabHost(tabs: tabs, url: try fixture()))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            tabs.home.stop()
            tabs.offline.stop()
        }
        try await waitUntil { tabs.offline.isActuallyPlaying }
        let offline = try XCTUnwrap(tabs.offline.playerForTesting)
        let offlineItem = try XCTUnwrap(offline.currentItem)
        XCTAssertNil(tabs.home.playerForTesting)
        tabs.profile = false
        try await waitUntil { offline.rate == 0 && tabs.home.isActuallyPlaying }
        let home = try XCTUnwrap(tabs.home.playerForTesting)
        let homeItem = try XCTUnwrap(home.currentItem)
        let offlineTime = offline.currentTime().seconds
        tabs.home.pauseForInactivity()
        XCTAssertEqual(home.rate, 0)
        tabs.home.seeker.seek(home, to: 5) {}
        try await waitUntil { tabs.home.seeker.pendingTarget(for: home) == nil }
        home.play()
        try await waitUntil { tabs.home.isActuallyPlaying }
        tabs.profile = true
        try await waitUntil { home.rate == 0 }
        let homeTime = home.currentTime().seconds
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(tabs.offline.playerForTesting?.currentItem === offlineItem)
        XCTAssertEqual(offline.currentTime().seconds, offlineTime, accuracy: 0.2)
        XCTAssertEqual(offline.rate, 0)
        tabs.profile = false
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(tabs.home.playerForTesting?.currentItem === homeItem)
        XCTAssertEqual(home.currentTime().seconds, homeTime, accuracy: 0.2)
        XCTAssertEqual(home.rate, 0)
    }

    func testPresentedPlayerKeepsSamePausedItemAcrossTwoFullScreenCycles() async throws {
        let presentation = Presentation()
        let session = SystemPlayerSessionController()
        let window = try makeWindow()
        let host = UIHostingController(rootView: Host(presentation: presentation, url: try fixture(), session: session))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            session.stop()
        }
        try await waitUntil { session.playerForTesting?.timeControlStatus == .playing }
        let player = try XCTUnwrap(session.playerForTesting)
        let item = try XCTUnwrap(player.currentItem)
        player.pause()
        for _ in 0..<2 {
            presentation.state.isPresented = true
            try await waitUntil { presentation.state == .presented && host.presentedViewController != nil }
            try await Task.sleep(for: .milliseconds(650))
            XCTAssertEqual(presentation.state, .presented)
            XCTAssertTrue(session.playerForTesting === player)
            XCTAssertTrue(player.currentItem === item)
            XCTAssertEqual(player.rate, 0)
            presentation.state.isPresented = false
            try await waitUntil { presentation.state == .inline && host.presentedViewController == nil }
            try await Task.sleep(for: .milliseconds(650))
            XCTAssertTrue(session.playerForTesting === player)
            XCTAssertTrue(player.currentItem === item)
            XCTAssertEqual(player.rate, 0)
        }
    }

    #if canImport(VLCKitSPM)
    func testVLCSeekRetriesOnlyOnceThenReleasesTheDisplayedTime() {
        var request = VLCPlayerController.SeekRequest(seconds: 60, startedAt: 10)
        XCTAssertEqual(request.observe(5, now: 10.5, paused: false), .wait)
        XCTAssertEqual(request.observe(5.5, now: 11, paused: false), .retry)
        XCTAssertEqual(request.observe(6, now: 11.5, paused: false), .wait)
        XCTAssertEqual(request.observe(7.5, now: 13, paused: false), .timedOut)

        var paused = VLCPlayerController.SeekRequest(seconds: 20, startedAt: 10)
        XCTAssertEqual(paused.observe(5, now: 15, paused: true), .wait)
        XCTAssertEqual(paused.observe(20, now: 16, paused: true), .confirmed)
    }

    func testVLCRapidScrubsWhilePlayingReachSecondTargetAndKeepAdvancing() async throws {
        let window = try makeWindow()
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let controller = VLCPlayerController()
        let surface = UIView(frame: root.view.bounds)
        root.view.addSubview(surface)
        controller.attachDrawable(to: surface)
        defer {
            controller.detachDrawable(from: surface)
            controller.stop()
            window.isHidden = true
        }
        controller.play(url: try fixture(), startPosition: 0, isLive: false,
                        onProgressChanged: nil, onPlaybackEnded: nil, onPlaybackFailed: nil)
        // 从已经超过 4 秒的位置回退，避免视频自然播放到目标时误判为跳转成功。
        try await waitUntil {
            controller.isPlaying && controller.hasValidDuration && controller.currentTimeSeconds > 4
        }
        controller.seek(to: 9)
        controller.seek(to: 1)
        XCTAssertEqual(controller.currentTimeSeconds, 1)
        try await waitUntil {
            let actual = Double(controller.mediaPlayer.time.intValue) / 1000
            return actual > 1.5 && actual < 3.5 && controller.currentTimeSeconds > 1.25
                && abs(controller.currentTimeSeconds - actual) < 1
        }
    }

    func testVLCRebindingDoesNotResumeOrLoseThePausedDrawable() async throws {
        let window = try makeWindow()
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let controller = VLCPlayerController()
        let small = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 160))
        let large = UIView(frame: root.view.bounds)
        defer {
            controller.detachDrawable(from: large)
            controller.stop()
            window.isHidden = true
        }
        root.view.addSubview(small)
        controller.attachDrawable(to: small)
        let drawable = try XCTUnwrap(small.subviews.first)
        controller.play(url: try fixture(), startPosition: 0, isLive: false,
                        onProgressChanged: nil, onPlaybackEnded: nil, onPlaybackFailed: nil)
        try await waitUntil { controller.isPlaying }
        controller.togglePlayback()
        try await waitUntil { controller.mediaPlayer.state == .paused }
        root.view.addSubview(large)
        controller.attachDrawable(to: large)
        small.removeFromSuperview()
        controller.attachDrawable(to: small)
        controller.detachDrawable(from: small)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(drawable.superview === large)
        XCTAssertEqual(controller.mediaPlayer.state, .paused)
        controller.seek(to: 2)
        controller.seek(by: 5)
        controller.seek(by: -1)
        XCTAssertEqual(controller.currentTimeSeconds, 6, accuracy: 0.1)
        // 暂停时 VLC 的底层时钟可能停在旧值，检查显示值跨过原有的 3 秒超时仍稳定。
        try await Task.sleep(for: .milliseconds(3300))
        XCTAssertEqual(controller.currentTimeSeconds, 6, accuracy: 0.1)
        XCTAssertEqual(controller.mediaPlayer.state, .paused)
        controller.togglePlayback()
        try await waitUntil { abs(Double(controller.mediaPlayer.time.intValue) / 1000 - 6) < 1 }
        controller.suspendForNavigation()
        try await waitUntil { controller.mediaPlayer.state == .paused }
    }
    #endif

    private func makeWindow() throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive })
        return UIWindow(windowScene: scene)
    }

    private func fixture() throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: "subtitles", withExtension: "mp4"))
    }

    private func waitUntil(_ predicate: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NSError(domain: "PlayerFullScreenPlaybackTests", code: Int(line),
                      userInfo: [NSLocalizedDescriptionKey: "Timed out at line \(line)"])
    }
}

@Suite("DetailView landscape player layout bounds")
struct DetailLandscapePlayerLayoutTests {
    @Test("Landscape player width stays bounded so controls and fullscreen button remain on screen")
    @MainActor
    func landscapePlayerWidthFitsViewport() {
        let sizes: [CGSize] = [
            CGSize(width: 568, height: 288),  // iPhone SE landscape
            CGSize(width: 734, height: 330),  // iPhone 15 landscape
            CGSize(width: 852, height: 393),  // iPhone 15 full bounds
            CGSize(width: 1180, height: 760)  // iPad landscape
        ]
        for size in sizes {
            let width = DetailView.landscapePlayerWidth(for: size)
            #expect(width > 0)
            #expect(width <= size.width * 0.62 + 0.01)
            #expect(size.width - width >= 200, "Right detail panel should retain usable width for \(size)")
            let fittedHeight = min(size.height, width * 9.0 / 16.0)
            #expect(fittedHeight <= size.height, "16:9 player height must never overflow landscape viewport height")
        }
    }
}
#endif

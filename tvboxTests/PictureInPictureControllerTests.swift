import AVFoundation
import XCTest
@testable import TVBox

@MainActor
final class PictureInPictureControllerTests: XCTestCase {
    func testInactiveControllerDoesNotDeferPlayerStop() {
        let controller = SystemPictureInPictureController()
        var stopCalled = false
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(controller.deferStopUntilPictureInPictureEnds {
            stopCalled = true
        })
        XCTAssertFalse(stopCalled)
    }

    func testAttachAndDetachManagePlayerLayerSafely() {
        let controller = SystemPictureInPictureController()
        let layer = AVPlayerLayer(player: AVPlayer())
        controller.attach(to: layer)
        controller.detach(from: layer)
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(controller.isPossible)
    }

    func testSessionControllerStopsNormallyWhenPictureInPictureIsInactive() {
        let session = SystemPlayerSessionController()
        let player = AVPlayer()
        session.setPlayer(player, urlString: "https://example.test/demo.mp4", headers: [:])
        XCTAssertNotNil(session.playerForTesting)
        session.stopIfNotInPictureInPicture()
        XCTAssertNil(session.playerForTesting)
    }

    func testSettingsTogglePersistsPictureInPicturePreference() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: HawkConfig.PLAY_PIP_ENABLED)
        defer {
            if let previous {
                defaults.set(previous, forKey: HawkConfig.PLAY_PIP_ENABLED)
            } else {
                defaults.removeObject(forKey: HawkConfig.PLAY_PIP_ENABLED)
            }
        }

        defaults.removeObject(forKey: HawkConfig.PLAY_PIP_ENABLED)
        XCTAssertTrue(SystemPictureInPictureController.isEnabledInSettings)

        let settings = SettingsViewModel()
        XCTAssertTrue(settings.isPictureInPictureEnabled)

        settings.setPictureInPictureEnabled(false)
        XCTAssertFalse(settings.isPictureInPictureEnabled)
        XCTAssertFalse(SystemPictureInPictureController.isEnabledInSettings)

        settings.setPictureInPictureEnabled(true)
        XCTAssertTrue(settings.isPictureInPictureEnabled)
        XCTAssertTrue(SystemPictureInPictureController.isEnabledInSettings)
    }

    #if os(iOS)
    func testAppInfoPlistDeclaresBackgroundAudioForPictureInPicture() throws {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        XCTAssertEqual(modes?.contains("audio"), true)
    }
    #endif
}

import SwiftUI
import XCTest
@testable import Flim

final class CaptureDeliveryTests: XCTestCase {
    @MainActor func testLateCapturesKeepTheirOwnDeliveryAndAreConsumedOnce() {
        let model = CameraViewModel()
        let firstRoll = UUID(), secondRoll = UUID()
        var delivered: [(UUID, Data)] = []
        model.rememberCaptureDelivery({ delivered.append((firstRoll, $0)) }, forSettingsID: 10)
        model.rememberCaptureDelivery({ delivered.append((secondRoll, $0)) }, forSettingsID: 11)
        model.onPhotoCapture = { _ in XCTFail("must not use a replacement global callback") }
        model.takeCaptureDelivery(forSettingsID: 11)?(Data([2]))
        model.takeCaptureDelivery(forSettingsID: 10)?(Data([1]))
        XCTAssertEqual(delivered.map(\.0), [secondRoll, firstRoll])
        XCTAssertEqual(delivered.map(\.1), [Data([2]), Data([1])])
        XCTAssertNil(model.takeCaptureDelivery(forSettingsID: 10))
        XCTAssertNil(model.takeCaptureDelivery(forSettingsID: 999))
    }
}

/// `faceRectsAreSettled`, the gate on how often the viewfinder's face rectangles redraw.
///
/// Face metadata arrives at the video frame rate and jitters even on a still subject, so
/// publishing every frame would invalidate the whole camera view 30-60 times a second.
final class CameraPreviewTests: XCTestCase {

    private let face = CGRect(x: 100, y: 100, width: 80, height: 80)

    func testIdenticalRectsAreSettled() {
        XCTAssertTrue(faceRectsAreSettled([face], [face]))
    }

    func testNoFacesEitherSideIsSettled() {
        // The common case while pointing at a wall; must not churn.
        XCTAssertTrue(faceRectsAreSettled([], []))
    }

    func testSubPixelJitterIsSettled() {
        let jittered = CGRect(x: 102, y: 98, width: 81, height: 79)
        XCTAssertTrue(faceRectsAreSettled([jittered], [face]))
    }

    func testRealMovementIsNotSettled() {
        let moved = CGRect(x: 140, y: 100, width: 80, height: 80)
        XCTAssertFalse(faceRectsAreSettled([moved], [face]))
    }

    func testResizeBeyondToleranceIsNotSettled() {
        // Someone walking towards the camera changes size more than position.
        let closer = CGRect(x: 100, y: 100, width: 120, height: 120)
        XCTAssertFalse(faceRectsAreSettled([closer], [face]))
    }

    func testAFaceAppearingIsNotSettled() {
        XCTAssertFalse(faceRectsAreSettled([face], []))
    }

    func testAFaceDisappearingIsNotSettled() {
        // Must always redraw, or a rectangle would be left hanging over an empty scene.
        XCTAssertFalse(faceRectsAreSettled([], [face]))
    }

    func testASecondFaceJoiningIsNotSettled() {
        let other = CGRect(x: 300, y: 120, width: 70, height: 70)
        XCTAssertFalse(faceRectsAreSettled([face, other], [face]))
    }

    func testOneFaceMovingWithinAGroupIsNotSettled() {
        let other = CGRect(x: 300, y: 120, width: 70, height: 70)
        let otherMoved = CGRect(x: 340, y: 120, width: 70, height: 70)
        XCTAssertFalse(faceRectsAreSettled([face, otherMoved], [face, other]))
    }
}

/// `CameraViewModel.captureCallbackOutcome`: a finished capture always delivers its photo, and
/// the generation only decides which capture owns the shutter's UI state (audit C-2, 1.6.1).
final class CaptureCallbackOutcomeTests: XCTestCase {

    /// The ordinary case: the capture that owns the shutter finishes and delivers.
    func testCurrentCaptureDeliversAndOwnsTheUI() {
        let outcome = CameraViewModel.captureCallbackOutcome(expectedGeneration: 1, currentGeneration: 1, hasData: true)
        XCTAssertEqual(outcome, .init(deliversPhoto: true, ownsCaptureUI: true))
    }

    /// The dropped-shot bug: the watchdog let a second tap through while the first shot was still
    /// processing, so its callback arrives a generation late. The photo must still be delivered,
    /// but the shutter state belongs to the newer capture and is left alone.
    func testLateFirstShotIsDeliveredWithoutTouchingTheNewerCapturesUI() {
        let outcome = CameraViewModel.captureCallbackOutcome(expectedGeneration: 1, currentGeneration: 2, hasData: true)
        XCTAssertEqual(outcome, .init(deliversPhoto: true, ownsCaptureUI: false))
    }

    /// Both shots in that sequence are kept, each exactly once: one callback per capture, and
    /// every callback with bytes delivers.
    func testFirstAndSecondShotAreEachDeliveredOnce() {
        var delivered: [Int] = []
        var uiOwners: [Int] = []
        // Tap 1 (generation 1), watchdog clears the shutter, tap 2 (generation 2), then the
        // callbacks arrive in order.
        let current = 2
        for generation in [1, 2] {
            let outcome = CameraViewModel.captureCallbackOutcome(expectedGeneration: generation,
                                                                 currentGeneration: current, hasData: true)
            if outcome.deliversPhoto { delivered.append(generation) }
            if outcome.ownsCaptureUI { uiOwners.append(generation) }
        }
        XCTAssertEqual(delivered, [1, 2])
        XCTAssertEqual(uiOwners, [2])
    }

    /// No bytes, nothing to deliver; the failure is reported only by the capture that owns the UI.
    func testFailedCaptureDeliversNothing() {
        XCTAssertEqual(CameraViewModel.captureCallbackOutcome(expectedGeneration: 3, currentGeneration: 3, hasData: false),
                       .init(deliversPhoto: false, ownsCaptureUI: true))
        XCTAssertEqual(CameraViewModel.captureCallbackOutcome(expectedGeneration: 2, currentGeneration: 3, hasData: false),
                       .init(deliversPhoto: false, ownsCaptureUI: false))
    }

    /// An unrecorded settings ID fails open, as it always has: deliver, and own the UI.
    func testUnknownGenerationFailsOpen() {
        XCTAssertEqual(CameraViewModel.captureCallbackOutcome(expectedGeneration: nil, currentGeneration: 5, hasData: true),
                       .init(deliversPhoto: true, ownsCaptureUI: true))
    }
}

/// The keyboard on a sheet over the camera must not turn the camera into the open Duo's layout:
/// that swaps the viewfinder for a new one behind the sheet, and building it froze the app for
/// nine seconds while people captioned a post (1.7.15 freeze reports, 2026-12-23 and 12-25).
@MainActor
final class CameraKeyboardLayoutTests: XCTestCase {
    func testAKeyboardOverTheCameraNeverRebuildsTheViewfinder() async throws {
        let start = Date()
        let auth = AuthService()
        let root = CameraView()
            .environment(auth)
            .environment(PhotoService())
            .environment(RollService())
            .environment(NotificationService())
            .environment(NetworkMonitor())
        let host = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        // A 13 Pro, the size of one of the phones that froze.
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(builds(since: start), ["camera view build desk"], "the phone's viewfinder, once")

        // What a keyboard leaves of a 390pt wide phone: less height than width. The side inset is
        // the Duo simulator's own column, taken back out so the space is a phone's.
        let side = host.view.safeAreaInsets.right
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 47, left: 0, bottom: 420, right: -side)
        try await Task.sleep(for: .milliseconds(600))
        let left = host.view.bounds.inset(by: host.view.safeAreaInsets)
        XCTAssertGreaterThan(left.width, left.height, "the test no longer makes the space it is about")
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 47, left: 0, bottom: 0, right: -side)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(builds(since: start), ["camera view build desk"], "the keyboard rebuilt the viewfinder")
    }

    private func builds(since start: Date) -> [String] {
        EventTrail.shared.flush()
        return EventTrail.shared.events(from: start, to: Date()).map(\.e).filter { $0.hasPrefix("camera view build ") }
    }
}

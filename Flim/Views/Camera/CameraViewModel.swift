import AVFoundation
import CoreMedia
import Observation
import SwiftUI
import UIKit
import os

/// Main-actor isolated, like `PhotoService` and `DarkroomViewModel`.
///
/// This was the one `@Observable` view model left with no class-level isolation: only
/// `start()`, `capturePhoto()` and `startCaptureWatchdog` were individually marked `@MainActor`,
/// which left `focus(atDevicePoint:viewPoint:)` and the `AVCapturePhotoCaptureDelegate` callbacks
/// free to write tracked `@Observable` properties (`focusReticle`, `flashOpacity`, `isCapturing`,
/// `capturedData`) from whatever thread AVFoundation happened to call back on. `focus(...)`'s own
/// `Task { ... }` resumed on an arbitrary executor after its sleep and wrote `focusReticle` there;
/// `photoOutput(_:willCapturePhotoFor:)` read `isFront`/`flashMode` synchronously on AVFoundation's
/// delegate queue, one line above its own documented `@MainActor` hop. That is the same bug class
/// as the crash written up at the top of `DarkroomViewModel.swift`: a background thread mutating
/// state SwiftUI is reading on the main thread inside `libswiftObservation`.
///
/// Isolating the whole type makes the compiler enforce the hop instead of trusting every call site
/// to remember it. The genuinely off-main entry point is the `AVCapturePhotoCaptureDelegate`
/// conformance below, which AVFoundation invokes on its own queue, not main, those methods are
/// `nonisolated`, with an explicit hop where they need tracked state. `startRunning()`/
/// `stopRunning()` stay main-actor isolated like everything else here; they already hand the
/// actual blocking `session.startRunning()`/`stopRunning()` call to a detached task rather than
/// running it themselves, so being called from the main actor costs nothing more than kicking that
/// task off. `previewAspectRatio` stays `nonisolated` too: it is deliberately lock-protected,
/// written from the preview view's own main-thread layout pass and read from the capture
/// delegate's queue, and that cross-thread contract predates this change and is unrelated to
/// `@Observable` tracking.
@MainActor
@Observable
final class CameraViewModel: NSObject {
    /// `nonisolated` because `startRunning()`/`stopRunning()` call into it from a detached task
    /// (session start/stop are blocking calls that must never run on the main actor), and the
    /// capture delegate callbacks below reference it off-main too. `AVCaptureSession` manages its
    /// own internal synchronization for this kind of use; nothing here reassigns the reference
    /// after `init`, so the only thing crossing actors is the sharing of that one fixed instance.
    nonisolated let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    /// Face detection, purely to draw the viewfinder's focus rectangles. Nothing about capture or
    /// the film look reads this.
    let metadataOutput = AVCaptureMetadataOutput()

    /// Detected faces as rects in the PREVIEW VIEW's own coordinate space, already converted from
    /// the metadata coordinate space (which is buffer-relative, and mirrored on the front camera)
    /// by `CameraPreview`, the only place that owns the preview layer needed to do it.
    var faceRects: [CGRect] = []

    /// The viewfinder's layer, handed over by `CameraPreview`, so the preview can turn with the
    /// interface. FLIM is portrait-only on a phone, but the Duo's open display ignores that and
    /// turns the interface anyway; with the connection left at its default angle, the open Duo held
    /// upright showed the scene on its side (Ricky's Duo, build 493).
    @ObservationIgnored private weak var previewLayer: AVCaptureVideoPreviewLayer?
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var rotationObservation: NSKeyValueObservation?

    var flashOpacity: Double = 0
    var isCapturing = false
    /// The last capture's own bytes, exactly as `AVCapturePhotoOutput` delivered them. Uncropped
    /// and un-re-encoded since 2026-09-21: the crop happens once inside the capture pipeline now,
    /// where the decoded frame also feeds the grade and the classifier.
    var capturedData: Data?
    var onPhotoCapture: ((Data) -> Void)?
    // A completion belongs to the shutter request, not whichever screen/roll is current when
    // AVFoundation eventually returns. Retained across watchdog recovery for late captures.
    @ObservationIgnored private var captureDeliveries: [Int64: (Data) -> Void] = [:]

    func rememberCaptureDelivery(_ delivery: @escaping (Data) -> Void, forSettingsID id: Int64) {
        captureDeliveries[id] = delivery
    }

    func takeCaptureDelivery(forSettingsID id: Int64) -> ((Data) -> Void)? {
        captureDeliveries.removeValue(forKey: id)
    }

    /// Bumped at the start of every `capturePhoto()` call so the watchdog Task it starts can
    /// tell whether it's still describing the current capture by the time it wakes up, see
    /// `capturePhoto()` for why this matters.
    private var captureGeneration = 0

    /// True between `willCapturePhotoFor` (exposure beginning) and `didCapturePhotoFor` (exposure
    /// done). The watchdog reads this so it never tears down the screen flash while the sensor is
    /// genuinely mid-exposure, which would darken the shot it was lighting.
    private var isExposing = false

    /// Hardware flash mode for the LED (distinct from `flashOpacity`, the on-screen
    /// shutter blink). Off by default; the camera UI cycles Off → Auto → On.
    var flashMode: AVCaptureDevice.FlashMode = .off

    /// Whether this device/camera actually has a flash to toggle.
    var isFlashSupported: Bool { output.supportedFlashModes.contains(.on) }

    enum Permission { case unknown, authorized, denied }
    var permission: Permission = .unknown

    /// Guards `Activation.log(.cameraAuthorized)` against firing on every single tab visit.
    /// `start()` runs on every `CameraView` appearance (see that file's own comment on
    /// `startCameraFlow()`), so without this an instance that lives for the whole app session
    /// would fire one RPC per tab switch back to Camera. The server already dedupes per
    /// (user, event), so this is purely a call-volume optimization, not a correctness guard,
    /// which is why it is safe to key on an in-memory, per-instance flag rather than a
    /// persisted one: it resets on every fresh launch (one harmless extra call, dropped by the
    /// server's own dedupe) instead of surviving a reinstall or account switch the way a
    /// `UserDefaults`-backed flag would, which is exactly the "local flag that lies" failure
    /// mode the other activation events avoid by leaning on server-side dedupe in the first
    /// place.
    private var hasLoggedCameraAuthorized = false
    /// Same once-per-process guards as `hasLoggedCameraAuthorized`. The server dedupes these
    /// anyway (activation_events is uniquely indexed on user and event), so these only exist to
    /// keep a tab cycle or a burst of shots from making a round trip each time.
    private var hasLoggedCameraReady = false
    private var hasLoggedShutterTapped = false

    // MARK: - Interruption state

    /// True while the viewfinder cannot show frames or take a shot: AVFoundation interrupted the
    /// session (another app took the camera, system pressure, Split View), or a runtime error
    /// stopped it and a restart has not brought it back yet. The view dims the viewfinder, says
    /// why, and disables the shutter while this holds. Without it a stolen camera froze the last
    /// frame and `capturePhoto()` returned silently on `guard session.isRunning`.
    private(set) var isInterrupted = false
    /// One line saying why the camera is unavailable. `nil` whenever `isInterrupted` is false.
    private(set) var interruptionReason: String?
    /// True when the unavailability came from a runtime error AVFoundation will not recover from
    /// by itself, so the view offers a retry. An interruption ends on its own and needs none.
    private(set) var canRetryCamera = false
    /// In-flight guard for `retryCamera()` and the automatic restarts. Read by the view so a
    /// retry in flight reads as one and cannot be tapped twice.
    private(set) var isRestartingSession = false
    /// What the Camera tab currently wants: set by `startRunning()` (tab appears) and cleared by
    /// `stopRunning()` (tab disappears). The recovery paths below only restart the session while
    /// this is true, so a phone call ending while someone is on the Feed never turns the camera
    /// back on behind their back. Recovery never decides by itself when the camera should run.
    private var wantsSessionRunning = false
    /// The session notification observers, one Task per notification, each scoped to this
    /// view model's own `session` object. Installed once from `configure()` and cancelled in
    /// `deinit`. Lock-guarded and `nonisolated` so `deinit`, which is not main-actor isolated,
    /// can reach it.
    nonisolated private let sessionObserverTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

    /// Which camera is active. Front has no hardware LED, but `isFlashSupported` below still
    /// shows the flash toggle for it: `output.supportedFlashModes` includes `.on` for the front
    /// camera on this hardware too, which is what lets "flash on" resolve to iOS's own front
    /// screen-flash sequence in `capturePhoto()`.
    var cameraPosition: AVCaptureDevice.Position = .back
    var isFront: Bool { cameraPosition == .front }

    /// Backing storage for `previewAspectRatio`, guarded by a lock: written from the main
    /// thread (`CameraPreview.PreviewView.layoutSubviews`) and read from
    /// `AVCapturePhotoOutput`'s delegate queue in `photoOutput(_:didFinishProcessingPhoto:error:)`
    ///, this file already documents elsewhere that delegate callbacks arrive off-main (see
    /// the flash-overlay handling above), so this cross-thread value needs the same kind of
    /// synchronization, unlike the plain properties above that are only ever mutated from
    /// inside a `Task { @MainActor in ... }` hop. `nonisolated` for the same reason: the lock,
    /// not the main actor, is what makes this one safe to touch from either side.
    nonisolated private let previewAspectRatioLock = OSAllocatedUnfairLock<CGFloat?>(initialState: nil)

    /// Live aspect ratio (width / height) the boxed (3:4) `.resizeAspectFill` viewfinder is
    /// actually showing on screen right now, pushed up from `CameraPreview`'s real view
    /// bounds every layout pass (mirrors how `excludedRegions` is threaded from the view
    /// layer, rather than sourced from a `UIScreen` constant). `nil` until the preview has
    /// laid out at least once. Used to crop the captured photo down to what was framed,
    /// see `photoOutput(_:didFinishProcessingPhoto:error:)`. Deliberately NOT `@Observable`-
    /// tracked in the way that matters here, since it is written and read from off-main threads
    /// (this class's own main-actor isolation does not apply to it, see the lock above).
    nonisolated var previewAspectRatio: CGFloat? {
        get { previewAspectRatioLock.withLock { $0 } }
        set { previewAspectRatioLock.withLock { $0 = newValue } }
    }

    /// Maps an in-flight capture's own `AVCapturePhotoSettings.uniqueID` to the `captureGeneration`
    /// it was taken under, so `photoOutput(_:didFinishProcessingPhoto:error:)` can tell a callback
    /// for the capture actually in flight now from a late callback for one the watchdog already
    /// gave up on (see `captureGeneration`). Keyed by uniqueID rather than just reading
    /// `captureGeneration` directly, because more than one capture can be in flight at once here:
    /// the watchdog resets `isCapturing` and lets the user shoot again while an abandoned capture's
    /// delegate call is still outstanding, so a single "current generation" value could not tell
    /// the two apart once a THIRD shot starts, it would already have moved past the second one too.
    /// Lock-protected for the same reason `previewAspectRatio` is: this delegate method is called
    /// off the main actor.
    nonisolated private let captureGenerationLock = OSAllocatedUnfairLock<[Int64: Int]>(initialState: [:])

    private nonisolated func rememberCaptureGeneration(_ generation: Int, forSettingsID id: Int64) {
        captureGenerationLock.withLock { $0[id] = generation }
    }

    /// Looks up and forgets the generation a given capture's settings ID was taken under. Removed
    /// on read so this map can't grow across a long session of shooting.
    private nonisolated func takeCaptureGeneration(forSettingsID id: Int64) -> Int? {
        captureGenerationLock.withLock { $0.removeValue(forKey: id) }
    }

    /// What one finished capture callback may do.
    struct CaptureCallbackOutcome: Equatable {
        /// Hand the bytes to the capture pipeline. True whenever there are bytes.
        let deliversPhoto: Bool
        /// Reset `isCapturing` and the overlay, and report a failed capture. Only the capture
        /// that currently owns the shutter may.
        let ownsCaptureUI: Bool
    }

    /// The rule for a `didFinishProcessingPhoto` callback. The photo is ALWAYS delivered when
    /// there is one; the generation gates only the UI writes.
    ///
    /// It used to gate both. The watchdog clears `isCapturing` three seconds after the tap even
    /// when the exposure is done and only processing is still running (a dim-room flash shot),
    /// so a second tap bumped the generation and the first shot's bytes, which arrived after the
    /// shutter sound, were thrown away: a photo the person heard being taken, gone. Each callback
    /// belongs to its own capture, with its own settings ID, and fires once, so delivering every
    /// one keeps both shots and saves neither twice. Only the shutter state is shared, and the
    /// newer capture owns it.
    nonisolated static func captureCallbackOutcome(expectedGeneration: Int?, currentGeneration: Int,
                                                   hasData: Bool) -> CaptureCallbackOutcome {
        CaptureCallbackOutcome(deliversPhoto: hasData,
                               ownsCaptureUI: expectedGeneration == nil || expectedGeneration == currentGeneration)
    }

    deinit {
        sessionObserverTasks.withLock { $0.forEach { $0.cancel() } }
    }

    // MARK: - Setup

    /// The Camera tab is on screen and wants frames. Called by the view synchronously, in the
    /// same turn as its appear, BEFORE it spawns the asynchronous `start()`: a disappear that
    /// lands while `start()` is still waiting to run (a cold launch that a push routes straight
    /// to the Feed, or a tab switch within a beat) clears this again, and `start()` then
    /// configures without running the session. Before this, `start()` itself was what said
    /// "wanted", so it overrode a disappear that had already happened and the camera ran behind
    /// the Feed with the green dot on.
    func markSessionWanted() {
        wantsSessionRunning = true
    }

    /// Requests camera access (if needed), then configures + starts the session, provided the tab
    /// still wants it (`markSessionWanted`). Sets `permission` so the UI can show a "grant access"
    /// state instead of a black screen.
    @MainActor
    func start() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permission = .authorized
            if !hasLoggedCameraAuthorized {
                hasLoggedCameraAuthorized = true
                Activation.log(.cameraAuthorized)
            }
        case .notDetermined:
            permission = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
            // The coach never draws over a denied camera, and the notification primer waits
            // for the coach; this lets it go ahead (`cameraCoachIsSettled`).
            if permission == .denied { NotificationCenter.default.post(name: .cameraAccessRefused, object: nil) }
        default:
            permission = .denied
        }
        guard permission == .authorized else { return }
        configure()
        // The tab was left while this was pending (see `markSessionWanted`).
        guard wantsSessionRunning else { return }
        startRunning()
    }

    func configure() {
        // Ahead of the input guard: idempotent on its own, and a configure that failed to add an
        // input (and so runs again next time) must not have skipped the observers.
        installSessionObservers()
        guard session.inputs.isEmpty else { return }

        session.beginConfiguration()
        session.sessionPreset = .photo
        // Output added before the input so `applyCaptureResolutionPolicy(for:)` below (called
        // from `addVideoInput`) can set `output.maxPhotoDimensions` against an output that's
        // already attached.
        if session.canAddOutput(output) {
            session.addOutput(output)
        }
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
        }
        addVideoInput()
        session.commitConfiguration()
        enableFaceMetadata()
        followInterfaceRotation()
    }

    /// Called by `CameraPreview` once its layer exists, which can be before or after `configure`.
    func attachPreview(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        followInterfaceRotation()
    }

    /// Keeps the viewfinder level with the interface for the current lens, and rebuilt whenever the
    /// lens changes (a coordinator belongs to one device). On a phone the interface is always
    /// portrait, so the angle stays where it always was; only a turned interface (the open Duo)
    /// moves it.
    private func followInterfaceRotation() {
        rotationObservation = nil
        rotationCoordinator = nil
        guard let device = currentDevice, let layer = previewLayer else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator
        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor in self?.applyPreviewRotation(angle) }
        }
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    /// The saved photo takes the viewfinder's angle, not the horizon's: what the frame showed is
    /// the photo, so a shot from the open Duo held upright comes out as it looked, and a phone,
    /// whose viewfinder never turns, keeps exactly the angle it always had.
    private func matchCaptureToPreview() {
        guard let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview,
              let connection = output.connection(with: .video),
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    /// Requests face metadata for the viewfinder's focus rectangles.
    ///
    /// Must run AFTER the video input is in place and the configuration is committed.
    /// `availableMetadataObjectTypes` is derived from the output's active CONNECTION, not merely
    /// from having joined a session, so while the session still has no input the list is empty.
    /// The guard below is required (assigning an unsupported type raises), but asked too early it
    /// silently answers "no faces here" on every device, which is exactly how the first version of
    /// this shipped with face detection permanently disabled. Hence: after the input, after the
    /// commit, every time the session is reconfigured.
    private func enableFaceMetadata() {
        guard metadataOutput.availableMetadataObjectTypes.contains(.face) else { return }
        metadataOutput.metadataObjectTypes = [.face]
    }

    private func addVideoInput() {
        guard let device = bestDevice(for: cameraPosition),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)
        // Format first, zoom baseline second: reassigning `activeFormat` inside
        // `configurePreviewFormat` can reset the device's raw `videoZoomFactor`, so setting
        // the "open on the main lens" zoom before that would get silently clobbered back to
        // the ultra-wide's 1.0 raw factor on devices where the format swap actually happens.
        configurePreviewFormat(for: device)
        // After the preview format is settled, not before: this reads `supportedMaxPhotoDimensions`
        // off whatever format is active at this point, so it must run once `configurePreviewFormat`
        // is done choosing (or not choosing) one. Unconditional, unlike the call above: resolution
        // is a deliberate policy, not a side effect of whether a fast preview format existed.
        applyCaptureResolutionPolicy(for: device)
        configureZoomBaseline(for: device)
        resumeContinuousFocus(on: device)
    }

    /// Puts the device back into CONTINUOUS focus + exposure, metering at the centre.
    ///
    /// Set explicitly rather than relying on the device default, and re-applied after every
    /// tap-to-focus (see `subjectAreaDidChange`) and on every lens flip. `focus(atDevicePoint:)`
    /// uses `.autoFocus`/`.autoExpose`, which are ONE-SHOT modes: the device converges once and
    /// then holds that focus distance and exposure indefinitely. Nothing used to restore
    /// continuous afterwards, so a single tap on the viewfinder locked focus for the rest of the
    /// session, and any later shot framed at a different distance came out soft.
    private func resumeContinuousFocus(on device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        if device.isFocusPointOfInterestSupported {
            device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
        }
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposurePointOfInterestSupported {
            device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        // Only meaningful while a one-shot lock is in effect; turned on by a tap, off here.
        device.isSubjectAreaChangeMonitoringEnabled = false
        device.unlockForConfiguration()
    }

    /// The `.photo` preset's default format pick optimizes for full-resolution stills, not
    /// a smooth preview, on most devices that pick tops out at 24-30fps, which read as
    /// visibly choppier panning next to Lapse's 60fps viewfinder. This looks for a format
    /// that is a PARITY match for that `.photo` baseline (same or better photo resolution,
    /// same field of view, same pixel format, and, for virtual multi-lens devices, the
    /// same constituent-lens zoom breakpoints) and only differs in frame rate. That keeps
    /// the fast path structurally identical to the default pick, just faster: it can never
    /// silently drop a lens (0.5× pill disappearing), narrow the field of view, change the
    /// pixel format (e.g. HDR x420 vs 420f), pick a format whose live video stream is a
    /// pathologically small fraction of what it advertises for stills (a format can claim a
    /// full-res `supportedMaxPhotoDimensions` while actually streaming a tiny binned/upscaled
    /// preview, the still photo looks fine but the live feed reads as pixelated), or win a
    /// tie by undocumented array order, because a non-matching format is never a candidate in
    /// the first place. If nothing beats the baseline's frame rate under those constraints,
    /// this leaves `.photo`'s own pick alone, preview smoothness is never traded for photo
    /// quality, zoom behavior, or live resolution.
    private func configurePreviewFormat(for device: AVCaptureDevice) {
        // The `.photo` preset's own pick, captured before anything is touched, every
        // candidate below is compared against THIS, not the global best across formats.
        let baseline = device.activeFormat
        let baselineSwitchOverFactors = device.virtualDeviceSwitchOverVideoZoomFactors
        guard let baselinePhotoArea = baseline.supportedMaxPhotoDimensions
            .map({ Int($0.width) * Int($0.height) }).max() else { return }
        let baselineFOV = baseline.videoFieldOfView
        let baselineSubType = baseline.formatDescription.mediaSubType

        let candidates = device.formats.filter { format in
            let photoArea = format.supportedMaxPhotoDimensions
                .map { Int($0.width) * Int($0.height) }.max() ?? 0
            guard photoArea >= baselinePhotoArea else { return false }
            guard abs(format.videoFieldOfView - baselineFOV) < 0.1 else { return false }
            guard format.formatDescription.mediaSubType == baselineSubType else { return false }
            // Self-referential check, not a cross-format one: a format is only suspect when
            // ITS OWN live video stream is a pathologically small fraction of ITS OWN
            // advertised photo size, the literal signature of "advertises big stills,
            // streams a tiny binned/upscaled preview." Comparing against some OTHER format's
            // (e.g. the baseline's) video area would wrongly punish legitimate high-frame-rate
            // formats that bin their video proportionally to go faster, which is normal and
            // healthy on modern sensors, not a bug.
            // Floor set below (not at) the most common legitimate binning ratio: standard 2x2
            // sensor binning is an exact 4x area reduction (ratio 0.25), so a hard 0.25 cutoff
            // would sit exactly on that boundary with no room for aspect-crop/stabilization
            // rounding to knock a healthy format fractionally under it. 0.15 clears the reported
            // pathological case by a wide margin (~480p video against ~12MP+ photo is ~0.028,
            // roughly 5x below this floor) while giving 2x2-binned formats (~0.25) real headroom.
            // A 3x3-binned format (~0.111) still fails this floor and falls back to a slower
            // candidate or .photo; that is an acceptable tradeoff, since this check exists to
            // guarantee "never pixelated" over "always the fastest possible format on every
            // sensor," and the fallback path is always the safe, previously-shipped behavior.
            let videoDimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let videoArea = Int(videoDimensions.width) * Int(videoDimensions.height)
            guard Double(videoArea) >= Double(photoArea) * 0.15 else { return false }
            return true
        }
        guard let target = candidates.max(by: {
            ($0.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0) <
            ($1.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
        }) else { return }

        let ceiling = target.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        guard ceiling > 30.5 else { return }
        let targetFPS = min(ceiling, 60)
        // The candidate must actually declare support for the fps we're about to request, 
        // `maxFrameRate` alone doesn't guarantee every rate up to it is achievable.
        guard target.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= targetFPS && targetFPS <= $0.maxFrameRate
        }) else { return }

        guard (try? device.lockForConfiguration()) != nil else { return }
        // Manual format selection needs input-priority, `.photo` would otherwise snap the
        // format back to its own pick the moment configuration commits.
        session.sessionPreset = .inputPriority
        device.activeFormat = target
        // The constituent-lens switch-over breakpoints can only be verified once the format
        // is actually active, this is a no-op equality check on non-virtual devices (both
        // arrays are empty). If activating the format changed them, the 0.5×/1×/2× pill
        // mapping would silently break, so revert to the untouched baseline instead.
        guard device.virtualDeviceSwitchOverVideoZoomFactors == baselineSwitchOverFactors else {
            device.activeFormat = baseline
            device.unlockForConfiguration()
            session.sessionPreset = .photo
            return
        }
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: Int32(targetFPS))
        // Floor the frame rate as well as capping it.
        //
        // This used to leave the floor at the format's default, on the reasoning that auto
        // exposure dropping the frame rate in low light is expected behaviour. It is expected, and
        // it is also exactly what was reported as the viewfinder "degrading" in a dark room: AE
        // lengthens the exposure per frame to gather light, which drops the preview to a slideshow
        // AND makes it visibly noisier, with no indicator to explain why. Reported as looking like
        // a night mode nobody asked for.
        //
        // A floor of 24fps means AE reaches for gain instead of unbounded exposure time, so the
        // preview stays smooth. It costs some preview brightness in near-darkness, which is the
        // right trade for a camera whose viewfinder is the product: a dim but fluid preview reads
        // as a camera, a bright juddering one reads as a broken app.
        //
        // PREVIEW ONLY. `activeVideoMaxFrameDuration` bounds the video stream; the still capture
        // sets its own exposure and is untouched by this, so photo quality in the dark is exactly
        // as before.
        let floorFPS = 24.0
        if target.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= floorFPS }) {
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: Int32(floorFPS))
        }
        // Low-light boost is a gain-based brightening of the video stream that visibly adds noise.
        // Never configured before, so this pins the default rather than trusting it to stay off.
        if device.isLowLightBoostSupported {
            device.automaticallyEnablesLowLightBoostWhenAvailable = false
        }
        device.unlockForConfiguration()
    }

    /// The megapixel figure this app actually wants out of a still capture, independent of
    /// whatever the sensor's ceiling happens to be. NOT a stand-in for `4032x3024`: recent
    /// sensors report quad-bayer breakpoints (12MP native, 48MP raw readout) at different exact
    /// dimensions across devices, so this is matched against whatever `supportedMaxPhotoDimensions`
    /// actually offers below rather than assumed.
    ///
    /// Chosen over the sensor maximum for two independent reasons:
    /// - The exported master is downscaled to 2048px regardless of capture size, so the extra
    ///   sensor pixels a "biggest available" pick would grab never reach anyone.
    ///
    ///   It was assumed this also halved the grain, since a 4x downscale averages more away than a
    ///   2x one. Measured against the pin's own units on five real scenes, that is not what
    ///   reaches the photograph: the isolated grain term does differ by about 1.3x to 1.7x, but in
    ///   the finished image it is swamped by the source's own texture, leaving total flat-area
    ///   texture 1% to 6% apart. That is 0.00008 to 0.00068 of `localContrast` against a tolerance
    ///   of 0.001, so the look regression pin cannot distinguish the two capture sizes at all.
    ///   The choice is therefore NOT a look decision, and the reasons below carry it on their own.
    ///   (A real 48MP capture would also have its sensor noise averaged, which the simulation held
    ///   fixed, so reality favours 12MP slightly more than measured rather than less.)
    /// - Apple's guidance for genuinely high-resolution capture (WWDC26, "Implement high
    ///   resolution photo capture") is that it needs `maxPhotoQualityPrioritization = .quality`
    ///   plus resources pre-allocated with `setPreparedPhotoSettingsArray`, or the allocation
    ///   happens at capture time and slows the shot down. This app does neither, and even with
    ///   both, third-party apps requesting 48MP get the sensor's raw quad-bayer readout, not the
    ///   computational 48MP Apple's own Camera app produces; that pipeline is not exposed to
    ///   third parties. So "48MP" here was never actually 48 real megapixels, only a bigger,
    ///   slower, grainier-when-downscaled file. Adobe Lightroom's own camera likewise captures at
    ///   native 12MP on these sensors, not the raw maximum.
    private static let targetPhotoPixelArea = 12_000_000

    /// Pins still-capture resolution to ~12MP, independent of `configurePreviewFormat(for:)`
    /// above and everything it does. That function exists to pick a fast PREVIEW format, and used
    /// to also set `output.maxPhotoDimensions` from whatever format it landed on as a side effect,
    /// behind five early returns that exist entirely for frame-rate reasons. That meant capture
    /// resolution silently tracked the preview's format choice: on a device where a faster preview
    /// format was found, this picked that format's own sensor maximum (48MP on recent iPhones); on
    /// a device where no such format existed (or any of those five guards failed), it never ran at
    /// all and capture resolution fell back to whatever `.photo`'s own default pick offered. A
    /// photograph's resolution must not be an accident of viewfinder tuning, so this runs
    /// unconditionally, on every path that (re)configures the video input, including a camera
    /// flip, with no early return that skips it for reasons unrelated to resolution.
    ///
    /// Reads `supportedMaxPhotoDimensions` off the device's ACTIVE format, i.e. whatever
    /// `configurePreviewFormat(for:)` already decided (or left as `.photo`'s default), so this
    /// never fights that function over which format is active, it only decides which of that
    /// format's own advertised photo sizes to request.
    private func applyCaptureResolutionPolicy(for device: AVCaptureDevice) {
        let dimensions = device.activeFormat.supportedMaxPhotoDimensions
        // Closest to the target, not "the smallest that clears it" or "the largest available":
        // a device with nothing near 12MP (say, only an 8MP and a 48MP option) still gets its
        // nearest offering rather than this silently doing nothing and leaving whatever
        // `configurePreviewFormat`'s active format defaulted to.
        guard let target = dimensions.min(by: {
            abs(Int($0.width) * Int($0.height) - Self.targetPhotoPixelArea) <
            abs(Int($1.width) * Int($1.height) - Self.targetPhotoPixelArea)
        }) else { return }   // No advertised photo sizes at all: leave the output's own default.
        output.maxPhotoDimensions = target

        // Apple's guidance (WWDC26, "Implement high resolution photo capture") is that capture
        // resource allocation should happen ahead of time via `setPreparedPhotoSettingsArray`,
        // not at `capturePhoto(with:)` time, or the allocation cost is paid inline as part of the
        // shot. This mirrors the settings `capturePhoto()` actually builds closely enough for the
        // preparation to apply: it leaves `maxPhotoDimensions` unset so it inherits
        // `output.maxPhotoDimensions` (just pinned above), the same way the real capture settings
        // do. Flash mode is deliberately not part of this: it does not change the resource
        // allocation this call exists to warm, only which is requested at the moment of capture.
        // Re-run on every call to this method, i.e. every reconfiguration including a camera flip,
        // so a stale preparation for the OTHER camera's resolution never lingers.
        output.setPreparedPhotoSettingsArray([AVCapturePhotoSettings()])
    }

    /// Prefer a multi-lens back camera so 0.5× (ultra-wide) is available; fall back to the plain
    /// wide lens (and always wide for the selfie camera, which has no ultra-wide).
    private func bestDevice(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if position == .back {
            for type in [AVCaptureDevice.DeviceType.builtInTripleCamera, .builtInDualWideCamera] {
                if let device = AVCaptureDevice.default(type, for: .video, position: .back) { return device }
            }
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    /// Switches between the back and front cameras.
    func flipCamera() {
        // Not while a capture is in flight. Flipping reconfigures the session (remove/add inputs)
        // under an outstanding `capturePhoto`, and low-light AE convergence can keep one running
        // for seconds. The shot then comes back with nil data and is dropped with only a buzz, no
        // retry queued. The shutter button already disables during a capture; the flip control and
        // the double-tap-to-flip gesture did not, so the guard lives here to cover both.
        guard !isCapturing else { return }
        cameraPosition = isFront ? .back : .front
        // A pending handback belongs to the lens being swapped out; `addVideoInput` puts the new
        // one into continuous focus itself.
        subjectAreaTask?.cancel()
        session.beginConfiguration()
        // Reset to the known-good baseline before re-deriving it for the new lens, 
        // `configurePreviewFormat(for:)` (called from `addVideoInput`) only upgrades to
        // `.inputPriority` when it finds a format that beats this, so a lens without a
        // faster-than-30fps full-res option deterministically lands back on `.photo`
        // rather than inheriting `.inputPriority` left over from the other camera.
        session.sessionPreset = .photo
        session.inputs.forEach { session.removeInput($0) }
        addVideoInput()   // re-reads the new lens layout + resets zoom to 1×
        session.commitConfiguration()
        // Faces belong to the lens we just swapped away from; the new one reports its own.
        faceRects = []
        enableFaceMetadata()   // swapping the input can clear the requested types
        followInterfaceRotation()   // a rotation coordinator belongs to one lens
    }

    // MARK: - Focus & zoom

    /// The screen point of the last tap-to-focus, for a brief reticle. `nil` when hidden.
    struct FocusReticle: Equatable { let id = UUID(); let point: CGPoint }
    var focusReticle: FocusReticle?

    /// Live only between a tap-to-focus and the handback to continuous focus that follows it.
    private var subjectAreaTask: Task<Void, Never>?

    private var currentDevice: AVCaptureDevice? {
        session.inputs.compactMap { $0 as? AVCaptureDeviceInput }.first?.device
    }
    /// Live DISPLAY zoom (what the pills show: 0.5×, 1×, 2×…). Updated by pinch + preset taps.
    var zoomFactor: CGFloat = 1
    var currentZoom: CGFloat { zoomFactor }
    /// True when the active camera has an ultra-wide lens (so 0.5× is offered).
    var supportsUltraWide = false
    /// The raw `videoZoomFactor` that equals "1×" on this device. On a device with an ultra-wide
    /// lens, factor 1.0 is the 0.5× lens and the main lens starts at the switch-over factor.
    private var baseZoomFactor: CGFloat = 1
    /// Highest display zoom the camera offers.
    static var maxDisplayZoom: CGFloat { AppInfo.is17 ? 5 : 3 }
    /// Lowest display zoom (0.5 when an ultra-wide is present, else 1).
    var minDisplayZoom: CGFloat { 1 / baseZoomFactor }

    /// Reads the active device's lens layout to map display zoom ↔ raw zoom, and opens at 1×.
    private func configureZoomBaseline(for device: AVCaptureDevice) {
        let switchOver = device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 1
        baseZoomFactor = CGFloat(switchOver)
        supportsUltraWide = baseZoomFactor > 1.001
        if (try? device.lockForConfiguration()) != nil {
            device.videoZoomFactor = baseZoomFactor   // open at the main lens (1×), not 0.5×
            device.unlockForConfiguration()
        }
        zoomFactor = 1
    }

    /// Tap-to-focus + set exposure at a device point (0–1), plus a reticle at the view point.
    ///
    /// A deliberate, TEMPORARY override of the continuous focus the camera otherwise runs in.
    /// `.autoFocus`/`.autoExpose` converge once and then hold, so subject-area monitoring is
    /// switched on here and `subjectAreaDidChange` hands control back to continuous once the
    /// scene moves on. Without that handback a single tap locked focus for the whole session,
    /// which is the likeliest explanation for shots that come back soft after someone tapped
    /// once to focus on something close and then photographed something else.
    func focus(atDevicePoint devicePoint: CGPoint, viewPoint: CGPoint) {
        if let device = currentDevice, (try? device.lockForConfiguration()) != nil {
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .autoExpose
            }
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        }
        let reticle = FocusReticle(point: viewPoint)
        focusReticle = reticle
        // `focus(...)` is main-actor isolated (the whole type is now), and a plain `Task { }`
        // inherits the actor of the context that creates it, so this already resumes on the
        // main actor after the sleep. Spelled out explicitly anyway: this exact spot used to be
        // the one place a stray Task wrote `focusReticle`, an @Observable tracked property SwiftUI
        // reads in `body`, from whatever arbitrary executor it happened to resume on.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            if focusReticle?.id == reticle.id { focusReticle = nil }
        }
        observeSubjectAreaChange()
    }

    /// Waits for the one subject-area-change notification that follows a tap-to-focus (the scene
    /// in front of the lens moved enough that the locked focus/exposure no longer describes it)
    /// and hands control back to continuous. This is what makes a tap a temporary override rather
    /// than a lock that outlives the shot it was meant for.
    private func observeSubjectAreaChange() {
        subjectAreaTask?.cancel()
        subjectAreaTask = Task { [weak self] in
            let notifications = NotificationCenter.default.notifications(
                named: AVCaptureDevice.subjectAreaDidChangeNotification
            )
            for await _ in notifications {
                guard let self, !Task.isCancelled else { return }
                if let device = self.currentDevice { self.resumeContinuousFocus(on: device) }
                return   // one handback per tap; the next tap re-arms this
            }
        }
    }

    /// `displayZoom` is what the user sees (0.5×, 1×, 2×…). Convert to the device's raw factor.
    func zoom(to displayZoom: CGFloat) {
        guard let device = currentDevice, (try? device.lockForConfiguration()) != nil else { return }
        // 1.7's zoom dial runs to 5× (Blend 1, 1d); 1.6 stops at 3×.
        let deviceMax = min(device.activeFormat.videoMaxZoomFactor, baseZoomFactor * Self.maxDisplayZoom)
        let rawFactor = max(1, min(displayZoom * baseZoomFactor, deviceMax))
        device.videoZoomFactor = rawFactor
        device.unlockForConfiguration()
        zoomFactor = rawFactor / baseZoomFactor
    }

    /// A blocking session start or stop, written to the diagnostics' recent events (`EventTrail`)
    /// with how long it took: a viewfinder built while one is in flight waits on it, and a freeze
    /// on 1.7.13 had the main thread waiting on the camera service.
    nonisolated private static func timedSession(_ what: String, _ call: () -> Void) {
        let start = Date()
        EventTrail.shared.log("camera session \(what)", at: start)
        call()
        EventTrail.shared.log("camera session \(what) done \(String(format: "%.2f", Date().timeIntervalSince(start)))s")
    }

    func startRunning() {
        wantsSessionRunning = true
        guard !session.isRunning else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            Self.timedSession("start") { self?.session.startRunning() }
            // Logged after the call returns and only if the session really is running, which is
            // the closest honest signal available for "there are frames on screen" without adding
            // a video data output purely to observe one. Authorization is not this: the funnel
            // shows 20 of 21 recent accounts authorized and only 11 shooting, and a camera that
            // never actually started is one of the three explanations for that gap.
            guard let self, self.session.isRunning else { return }
            await MainActor.run {
                // `startRunning()` blocks for a beat, and the tab can be left inside it. The stop
                // that departure asked for found the session not yet running and did nothing, so
                // honor it here, or the camera keeps running behind the Feed (green dot, battery).
                guard self.wantsSessionRunning else {
                    self.stopAfterAbandonedStart()
                    return
                }
                // A tab visit that got frames back also clears a stale runtime-error state.
                self.clearUnavailableIfRunning()
                guard !self.hasLoggedCameraReady else { return }
                self.hasLoggedCameraReady = true
                Activation.log(.cameraReady)
            }
        }
    }

    func stopRunning() {
        // Before the guard: an interrupted session reports `isRunning == false`, and leaving the
        // tab mid-interruption must still stop the interruption-end path from restarting it.
        wantsSessionRunning = false
        guard session.isRunning else { return }
        // No more metadata is coming, so the last frame's rectangles would otherwise still be on
        // screen when the viewfinder comes back, hanging over a scene that has since changed.
        faceRects = []
        let session = self.session
        Task.detached(priority: .userInitiated) { [weak self] in
            Self.timedSession("stop") { session.stopRunning() }
            // A return to the tab inside this stop found the session still running and started
            // nothing; without this the stop then lands and the viewfinder stays black.
            await self?.restartIfWantedAgain()
        }
    }

    /// The stop a departure owed a start that was still in flight when it came. If the tab came
    /// back while this stop ran, the reappearance saw a running session and started nothing, so
    /// it is started again rather than leaving a black viewfinder.
    private func stopAfterAbandonedStart() {
        faceRects = []
        let session = self.session
        Task.detached(priority: .userInitiated) { [weak self] in
            Self.timedSession("stop") { session.stopRunning() }
            await self?.restartIfWantedAgain()
        }
    }

    private func restartIfWantedAgain() {
        guard wantsSessionRunning else { return }
        startRunning()
    }

    // MARK: - Capture

    @MainActor
    func capturePhoto(delivery: ((Data) -> Void)? = nil) {
        guard !isCapturing else { return }
        // Never fire the output at a session that is not running. The self-timer's countdown runs
        // in a Task that outlives the view: leaving the Camera tab mid-countdown calls stopRunning
        // (see `CameraView.onDisappear`) but the countdown keeps ticking and eventually calls here.
        // `AVCapturePhotoOutput.capturePhoto` on a stopped session is AVFoundation misuse whose
        // canonical result is an uncatchable Objective-C exception, i.e. a crash; at best the shot
        // is silently lost. A safe no-op is the right answer for every path that could reach this
        // after a stop, not only the timer.
        guard session.isRunning else { return }
        // Before anything can fail. The whole point is to count the ATTEMPT: if this lands near
        // the number of people with a ready camera while `firstShot` stays far below it, captures
        // are breaking, which is a different bug from anybody deciding not to shoot.
        if !hasLoggedShutterTapped {
            hasLoggedShutterTapped = true
            Activation.log(.shutterTapped)
        }
        isCapturing = true
        captureGeneration += 1
        let generation = captureGeneration

        // The on-screen flash overlay is NOT triggered here anymore. A real LED flash needs a
        // beat for AE/AF + preflash metering before it actually fires, so lighting up the screen
        // at tap time made the white flash arrive a full 1-2s before the real flash, reading as
        // a glitch on-device. The overlay is now driven by the capture delegate's
        // willCapturePhotoFor/didCapturePhotoFor callbacks below, which fire right as the real
        // exposure happens.

        let settings = AVCapturePhotoSettings()
        if output.supportedFlashModes.contains(flashMode) {
            settings.flashMode = flashMode
        }
        // Mirror front-camera shots so the saved photo matches the (mirrored) preview.
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = isFront
        }
        matchCaptureToPreview()

        // Front camera has no hardware LED, but on-device measurement (dark room, front camera,
        // flash on) showed `output.supportedFlashModes` DOES include `.on` here, `flashMode = .on`
        // above sticks, and `AVCaptureResolvedPhotoSettings.isFlashEnabled` resolves true: this
        // hardware runs its own Retina-Flash-style brighten/meter/capture sequence once
        // `capturePhoto` is called, entirely independent of anything this app does first. This app
        // used to ALSO run a manual pre-brighten (`flashOpacity`/`screenBrightness`), an
        // AE-settle wait (`waitForExposureToSettle`), and an `exposureCeiling` clamp ahead of that,
        // stacking a second, app-owned flash sequence in front of the OS's own one. The measured
        // cost of the app's half: 772ms spent polling `isAdjustingExposure`, every single time,
        // without it ever actually reporting settled, because iOS was about to re-meter from
        // scratch anyway as part of its own sequence, that wait could not converge any faster than
        // AE itself and had nothing left to accomplish once a second, redundant meter was
        // guaranteed to follow it. Removed rather than tuned: this app was duplicating a feature
        // the platform already owns, and the wait was pure waste on this path, not a wait with the
        // wrong cap. iOS still visibly brightens the screen as part of its own sequence, so the
        // user-visible "flash" this existed for is preserved by the platform, not the app;
        // `willCapturePhotoFor` below already suppresses this app's own `flashOpacity` overlay
        // whenever `isFlashEnabled` is true (previously only ever true for a rear LED flash), so no
        // separate change was needed there to avoid a double flash on top of iOS's own.
        if isFront && flashMode == .on {
            Self.shutterTappedAt.withLock { $0 = Date() }
            Self.log.notice("shutter tapped, front flash path")
        }
        rememberCaptureGeneration(generation, forSettingsID: settings.uniqueID)
        if let delivery = delivery ?? onPhotoCapture {
            rememberCaptureDelivery(delivery, forSettingsID: settings.uniqueID)
        }
        output.capturePhoto(with: settings, delegate: self)
        if isFront && flashMode == .on {
            Self.log.notice("capturePhoto called \(Self.sinceShutterMS(), privacy: .public)ms after the tap")
        }
        startCaptureWatchdog(generation: generation)
    }

    /// Recovers the UI if AVFoundation's completion callbacks never arrive.
    ///
    /// Timed from when the capture is actually TRIGGERED, not from the shutter tap. It used to
    /// start at tap, which on the front-flash path meant the pre-capture wait above, plus
    /// however long AE/AF convergence took, was spent inside the watchdog's own budget. In a dim
    /// room, exactly the case this exists for, convergence can eat most of three seconds, so the
    /// watchdog could fire DURING a perfectly healthy exposure and kill the screen flash
    /// mid-shot, darkening the very photo it was lighting.
    ///
    /// It also refuses to clear the overlay while an exposure is genuinely in flight (between
    /// `willCapturePhotoFor` and `didCapturePhotoFor`), extending once instead, so a slow but
    /// working capture is never cut short. Only a capture that is still unfinished after that
    /// gets forcibly reset.
    @MainActor
    /// Timing instrumentation for the front-flash duration, which four separate fixes have now
    /// failed to shift. Every theory so far has been argued from source and none could separate
    /// "the exposure genuinely takes seconds" from "the delegate callback never arrives and the
    /// watchdog is what ends the flash at its own 3s timeout". Those need opposite fixes, so the
    /// next attempt is measured rather than reasoned. Read with Console.app, subsystem
    /// com.flim.app, category camera.
    private static let log = Logger(subsystem: "com.flim.app", category: "camera")
    /// Written on the main actor at the tap, read on AVFoundation's delegate queue in
    /// `didCapturePhotoFor`, so the lock is what makes the cross-thread read safe.
    nonisolated private static let shutterTappedAt = OSAllocatedUnfairLock<Date?>(initialState: nil)

    nonisolated private static func sinceShutterMS() -> Int {
        guard let start = shutterTappedAt.withLock({ $0 }) else { return -1 }
        return Int(Date().timeIntervalSince(start) * 1000)
    }

    private func startCaptureWatchdog(generation: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, generation == self.captureGeneration, self.isCapturing else { return }
            // Reaching here at all means didCapturePhoto never fired. If the flash duration is
            // pinned near 3s, THIS is what is ending it, and no amount of exposure tuning will
            // help: the callback is missing, not late.
            Self.log.error("""
                WATCHDOG fired \(Self.sinceShutterMS(), privacy: .public)ms after the tap. \
                didCapturePhoto never arrived. isExposing=\(self.isExposing, privacy: .public)
                """)
            if self.isExposing {
                try? await Task.sleep(for: .seconds(2))
                guard generation == self.captureGeneration, self.isCapturing else { return }
            }
            self.isCapturing = false
            withAnimation(.easeOut(duration: 0.3)) { self.flashOpacity = 0 }
        }

    }
}

// MARK: - Session interruption and runtime errors

extension CameraViewModel {
    /// Observes the session's interruption and runtime-error notifications, following Apple's
    /// AVCam sample. Each observer is scoped to `session` (not any session in the process) and
    /// runs on the main actor, since every handler writes tracked `@Observable` state. Idempotent:
    /// `configure()` runs on every Camera tab visit, and a second set would double every restart.
    ///
    /// Additive only. It does not start or stop the session on its own schedule: the tab's
    /// `onAppear`/`onDisappear` still own that, and a restart here only ever happens while
    /// `wantsSessionRunning` says the tab is showing.
    func installSessionObservers() {
        let alreadyInstalled = sessionObserverTasks.withLock { !$0.isEmpty }
        guard !alreadyInstalled else { return }
        // Captured as a local so no Task below holds `self` strongly across its whole loop, which
        // would keep the view model alive forever and make the `deinit` cancel unreachable.
        let session = self.session
        let center = NotificationCenter.default
        let interrupted = Task { @MainActor [weak self] in
            for await note in center.notifications(named: AVCaptureSession.wasInterruptedNotification, object: session) {
                guard let self else { return }
                self.sessionWasInterrupted(reasonCode: note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int)
            }
        }
        let ended = Task { @MainActor [weak self] in
            for await _ in center.notifications(named: AVCaptureSession.interruptionEndedNotification, object: session) {
                guard let self else { return }
                self.sessionInterruptionEnded()
            }
        }
        let runtimeError = Task { @MainActor [weak self] in
            for await note in center.notifications(named: AVCaptureSession.runtimeErrorNotification, object: session) {
                guard let self else { return }
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                self.sessionRuntimeError(domain: error?.domain, code: error?.code)
            }
        }
        sessionObserverTasks.withLock { $0 = [interrupted, ended, runtimeError] }
    }

    /// Retry offered by the view after a runtime error the session did not recover from.
    func retryCamera() {
        guard canRetryCamera, wantsSessionRunning else { return }
        restartSession(isUserRetry: true)
    }

    private func sessionWasInterrupted(reasonCode: Int?) {
        let reason = reasonCode.flatMap { AVCaptureSession.InterruptionReason(rawValue: $0) }
        Self.log.notice("session interrupted, reason=\(reasonCode ?? -1, privacy: .public)")
        // Backgrounding interrupts the session too. Nobody can see the viewfinder then, and the
        // interruption ends on the way back, so flagging it would only flash the unavailable
        // state for a frame on every return to the app.
        if reason == .videoDeviceNotAvailableInBackground { return }
        faceRects = []
        isInterrupted = true
        canRetryCamera = false
        interruptionReason = Self.interruptionMessage(for: reason)
    }

    private func sessionInterruptionEnded() {
        Self.log.notice("session interruption ended, wantsRunning=\(self.wantsSessionRunning, privacy: .public)")
        isInterrupted = false
        interruptionReason = nil
        canRetryCamera = false
        if wantsSessionRunning {
            restartSession()
        } else {
            // The tab was left mid-interruption. AVFoundation resumes an interrupted session by
            // itself, which would run the camera behind whatever screen is showing now.
            let session = self.session
            Task.detached(priority: .userInitiated) { [weak self] in
                guard session.isRunning else { return }
                Self.timedSession("stop") { session.stopRunning() }
                // The tab came back before this ran: its start saw a running session and did
                // nothing, so start it again rather than leave the shutter over a stopped camera.
                await self?.restartIfWantedAgain()
            }
        }
    }

    private func sessionRuntimeError(domain: String?, code: Int?) {
        Self.log.error("session runtime error, domain=\(domain ?? "nil", privacy: .public) code=\(code ?? 0, privacy: .public)")
        guard wantsSessionRunning else { return }
        faceRects = []
        let mediaServicesReset = domain == AVFoundationErrorDomain
            && code == AVError.Code.mediaServicesWereReset.rawValue
        if mediaServicesReset {
            // Apple's documented recovery: start the same session again. The configuration
            // survives the reset, so nothing needs rebuilding.
            restartSession()
        } else {
            markCameraFailed()
        }
    }

    /// `afterRetry` changes the reason line so a "Try again" that failed does not look like one
    /// that never ran.
    private func markCameraFailed(afterRetry: Bool = false) {
        isInterrupted = true
        canRetryCamera = true
        interruptionReason = afterRetry
            ? "Still not working. Closing and reopening \(AppInfo.appName) usually brings it back."
            : "The camera stopped unexpectedly."
    }

    /// Starts the session again off the main actor (`startRunning()` blocks), then reports back.
    /// A restart that does not leave the session running shows the retry state rather than a
    /// frozen viewfinder with a live-looking shutter.
    private func restartSession(isUserRetry: Bool = false) {
        guard !isRestartingSession else { return }
        isRestartingSession = true
        let session = self.session
        Task.detached(priority: .userInitiated) { [weak self] in
            if !session.isRunning { Self.timedSession("restart") { session.startRunning() } }
            let running = session.isRunning
            let interrupted = session.isInterrupted
            await self?.finishRestart(running: running, interrupted: interrupted, isUserRetry: isUserRetry)
        }
    }

    /// The main-actor tail of `restartSession`.
    private func finishRestart(running: Bool, interrupted: Bool, isUserRetry: Bool) {
        isRestartingSession = false
        if running, !wantsSessionRunning {
            // The tab was left while the restart was in flight; honor that stop.
            let session = self.session
            Task.detached(priority: .userInitiated) { Self.timedSession("stop") { session.stopRunning() } }
        } else if running {
            clearUnavailableIfRunning()
        } else if wantsSessionRunning, !interrupted {
            Haptics.error()
            markCameraFailed(afterRetry: isUserRetry)
        }
    }

    /// Clears the unavailable state once the session is genuinely running again and not
    /// interrupted. Left alone during an interruption, whose own end notification clears it.
    func clearUnavailableIfRunning() {
        guard isInterrupted, session.isRunning, !session.isInterrupted else { return }
        isInterrupted = false
        canRetryCamera = false
        interruptionReason = nil
    }

    private static func interruptionMessage(for reason: AVCaptureSession.InterruptionReason?) -> String {
        switch reason {
        case .videoDeviceInUseByAnotherClient, .audioDeviceInUseByAnotherClient:
            return "Another app is using the camera. It comes back when that app lets go."
        case .videoDeviceNotAvailableWithMultipleForegroundApps:
            return "The camera can't run while another app shares the screen."
        case .videoDeviceNotAvailableDueToSystemPressure:
            return "The phone is too warm for the camera. It comes back once it cools."
        default:
            return "The camera comes back as soon as it's free."
        }
    }
}

// MARK: - AVCapturePhotoCaptureDelegate

extension CameraViewModel: AVCapturePhotoCaptureDelegate {
    /// `nonisolated`: AVFoundation calls the capture delegate back on its own queue, not main
    /// (no delegate queue was given to `output.capturePhoto(with:delegate:)`), so this cannot be
    /// main-actor isolated the way the rest of the type now is. Every write of tracked
    /// `@Observable` state below hops through `Task { @MainActor in ... }` instead.
    ///
    /// Fires right as the real exposure begins (after AE/AF + any preflash metering), this is
    /// the correct moment for a flash-adjacent overlay, not the shutter tap.
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings
    ) {
        if resolvedSettings.isFlashEnabled {
            // A real device-driven flash is about to fire: the rear LED, or (see `capturePhoto()`)
            // front-camera screen-as-flash, which measurement showed also resolves
            // `isFlashEnabled == true` on this hardware and runs entirely inside iOS's own
            // sequence. Either way this app's overlay on top of it would read as a glitch or a
            // double flash, so neither case shows this app's own overlay.
            return
        }
        // No device-driven flash for this shot: keep a subtle blink so the shutter still feels
        // responsive. `isFront`/`flashMode` are main-actor isolated, like the rest of this type,
        // so they are read INSIDE the hop below, not out here on AVFoundation's delegate queue.
        Task { @MainActor in
            self.isExposing = true
            self.flashOpacity = 0.35
        }
    }

    /// Fires once the exposure itself is finished, fade the overlay out here so its length always
    /// tracks the real capture instead of a timer guessed at tap time.
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings
    ) {
        Self.log.notice("""
            didCapturePhoto \(Self.sinceShutterMS(), privacy: .public)ms after the tap, \
            flashEnabled=\(resolvedSettings.isFlashEnabled, privacy: .public)
            """)
        let fade = resolvedSettings.isFlashEnabled ? 0.15 : 0.3
        Task { @MainActor in
            self.isExposing = false
            withAnimation(.easeOut(duration: fade)) { self.flashOpacity = 0 }
        }
    }

    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        // Looked up (and forgotten) up front, off the main actor: this callback can arrive for a
        // capture the watchdog already gave up on and let the user re-shoot (thermal throttling,
        // an older device, a slow flash capture in a dim room). The generation decides only who
        // owns the shutter's UI state; see `captureCallbackOutcome` for why the photo itself is
        // delivered either way. `nil` (the ID was never recorded, which `capturePhoto()` always
        // does before triggering a capture) fails open, as before.
        let expectedGeneration = takeCaptureGeneration(forSettingsID: photo.resolvedSettings.uniqueID)
        let settingsID = photo.resolvedSettings.uniqueID

        // The capture's own bytes, and nothing else done to them here.
        //
        // This callback used to crop: decode the 12MP frame, redraw it into a full CGContext to
        // bake orientation, and re-encode it at q0.95, synchronously, before the shutter could
        // come back. The crop still happens, against the same measured viewfinder aspect and with
        // the same geometry, but it happens once inside the capture pipeline
        // (`PhotoService.enqueueCapture` -> `CapturedPhotoCropper.prepare`) where the decoded
        // frame is also what the grade and the classifier use, instead of each of the three
        // decoding the same photograph again. Nothing here is lost by that: `previewAspectRatio`
        // is already passed to `enqueueCapture` by `CameraView`, and it is read there now.
        let data = photo.fileDataRepresentation()
        Task { @MainActor in
            let delivery = self.takeCaptureDelivery(forSettingsID: settingsID)
            let outcome = Self.captureCallbackOutcome(expectedGeneration: expectedGeneration,
                                                      currentGeneration: self.captureGeneration,
                                                      hasData: data != nil)
            if outcome.ownsCaptureUI {
                self.isCapturing = false
                self.flashOpacity = 0   // safety net in case the capture errored before the callbacks above fired
                if data == nil {
                    // A genuine capture failure (hardware fault, interrupted session, no file data
                    // at all), rare, but silent otherwise: the shutter had already animated and
                    // fired its haptic as if the shot landed, with nothing to show it didn't.
                    Haptics.error()
                }
            }
            guard outcome.deliversPhoto, let data else { return }
            self.capturedData = data
            delivery?(data)
        }
    }
}

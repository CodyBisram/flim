import SwiftUI
import AVFoundation
import UIKit

// MARK: - Control hit-region reporting
//
// The camera preview (a boxed 3:4 viewfinder, not the full screen, see CameraPreview.swift)
// owns a UIKit tap gesture for tap-to-focus. Buttons floating on top of it (roll pill, flash,
// flip, timer, zoom pills, shutter) must always win a tap over that background gesture. Each
// control reports its on-screen frame here; `CameraView` collects them and hands the list to
// `CameraPreview`, which refuses to recognize a focus/flip/pinch touch that starts inside any
// of them.

private struct ControlRegionPreferenceKey: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

private extension View {
    /// Marks this view's on-screen frame as a control region the background tap-to-focus
    /// gesture must never intercept.
    func reportsControlRegion() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: ControlRegionPreferenceKey.self, value: [proxy.frame(in: .global)])
            }
        }
    }
}

struct CameraView: View {
    @Environment(\.flimAccent) private var accent
    @Environment(AuthService.self) private var auth
    @Environment(PhotoService.self) private var photos
    @Environment(RollService.self) private var rolls
    @Environment(NotificationService.self) private var notifications
    @Environment(\.openURL) private var openURL

    @State private var camera = CameraViewModel()
    @State private var selectedRoll: Roll? = nil
    @State private var showRollPicker = false
    /// Set by the roll picker's "Start a roll"; read as the picker finishes dismissing.
    @State private var startRollAfterPicker = false
    @State private var showCreateRoll = false
    // Onboarding must request camera permission itself, in its own deliberate sequence
    // (see OnboardingView.finishOnboarding()). CameraView sits underneath the onboarding
    // fullScreenCover as tab 0, and SwiftUI still fires onAppear for content mounted behind
    // a cover, so camera startup here is gated on onboarding being done. This gate only
    // decides WHEN startCameraFlow() may first run, not whether it may run again: the tab
    // re-fires onAppear on every revisit, and startCameraFlow()'s own calls (camera.start(),
    // refreshUnsorted()) are already safe to repeat, exactly as they were
    // before this file gated anything on hasOnboarded. Do not add a run-once flag here, an
    // earlier version of this fix did, and it silently froze the camera preview after the
    // first tab excursion away from Camera for the rest of the app's life.
    @AppStorage("hasOnboarded") private var hasOnboarded = false

    // (The idle auto-dim that faded controls to 0.55 opacity is gone: it earned its keep
    // when the pills floated over a full-bleed feed, but the top bar and shutter strip now
    // sit on black bands off the image, where half-faded controls just look broken.)

    // Screen-space rects the top bar, zoom pills, and shutter/bottom pill occupy, reported
    // via `.reportsControlRegion()` below. Handed to `CameraPreview` so its tap-to-focus
    // gesture can never claim a touch that starts on a real control.
    @State private var controlRegions: [CGRect] = []

    // FLIM ships a single signature look.
    private var selectedStock: FilmStock { .original }

    // One-time intro that teaches the shoot → develop → darkroom loop.
    @AppStorage("hasSeenCameraCoach") private var hasSeenCoach = false
    // Self-timer: 0 (off), 3, or 10 seconds.
    @AppStorage("selfTimerSeconds") private var selfTimerSeconds = 0
    @State private var countdown: Int? = nil

    // Persisted hardware-flash mode (AVCaptureDevice.FlashMode rawValue: off=0, on=1, auto=2).
    @AppStorage("flashModeRaw") private var flashModeRaw = 0
    // Whether to schedule a local "your photo developed" reminder (toggled in Profile).
    @AppStorage("developNotificationsEnabled") private var notificationsEnabled = true
    @State private var unsortedCount = 0
    /// 1.7: phone, or the Duo closed or open (set by MainTabView's tabs).
    @Environment(\.deskLayout) private var deskLayout
    /// 1.7: the warm leak on the viewfinder, switchable in Appearance.
    @AppStorage(DeskLightLeak.enabledKey) private var cameraLeak = true
    /// 1.7: your newest personal shot, bottom right; tapping it opens the Darkroom.
    @State private var showSortDeck = false
    @Environment(NetworkMonitor.self) private var network

    private var captureStatus: CaptureStatus? {
        CaptureStatus.derive(localSaveFailed: photos.localSaveFailed,
                             pendingCount: photos.pendingCaptureCount,
                             isUploading: photos.isUploading,
                             failedCount: photos.failedUploads.count,
                             connected: network.isConnected,
                             justUploaded: false)
    }
    /// A queued shot's roll finished developing before its retry could land, so it was re-saved
    /// as a personal instant into the sort deck instead of staying stuck (see
    /// `PhotoService.captureAsPersonalFallback`). Not framed as an error: nothing was lost.
    @State private var rollDevelopedFallbackToast = false
    /// Where 1.7's top bar ends, and where the band above the viewfinder starts, both measured on
    /// screen. The band has to reach at least past the bar, see `deskLayer`.
    @State private var deskTopBarBottom: CGFloat = 0
    @State private var deskBandTop: CGFloat = 0
    private var flashMode: AVCaptureDevice.FlashMode { AVCaptureDevice.FlashMode(rawValue: flashModeRaw) ?? .off }
    private var flashIcon: String {
        switch flashMode {
        case .on: return "bolt.fill"
        case .auto: return "bolt.badge.a.fill"
        default: return "bolt.slash.fill"
        }
    }
    private func cycleFlash() {
        let next: AVCaptureDevice.FlashMode = flashMode == .off ? .auto : (flashMode == .auto ? .on : .off)
        flashModeRaw = next.rawValue
        camera.flashMode = next
        Haptics.tap()
    }

    var body: some View {
        Group {
            // 1.7 (FLIM Beta) draws the camera on the desk (the Blend board, 1a/1b); the App Store
            // app keeps 1.6's black camera.
            if AppInfo.is17 {
                // Decided from the camera's own space as well as the tabs' layout: a landscape
                // space is the Duo's open display however the value arrived. Held upright open
                // too: the phone's full-width viewfinder there is taller than the display allows
                // and pushes the shutter row off its bottom edge.
                //
                // Judged on the full space, safe areas included, as the tabs do: a keyboard on a
                // sheet over the camera (Post's caption) leaves a phone less height than width,
                // and swapping layouts for it built a new viewfinder behind the sheet, which
                // froze the app for nine seconds (1.7.15 freeze reports, 2026-12-25).
                GeometryReader { proxy in
                    if deskLayout.usesRail || DeskLayout.resolve(horizontalSizeClass: nil, proxy: proxy) == .open {
                        deskOpenLayer
                    } else {
                        deskLayer
                    }
                }
                // Nothing on the camera takes typing, so a keyboard over it is never its own.
                .ignoresSafeArea(.keyboard)
            } else {
                v1Layer
            }
        }
        // Collected at the ZStack so it hears every branch: the zoom pills now live in an
        // overlay on the viewfinder box, not in the control VStack with the top bar/shutter.
        .onPreferenceChange(ControlRegionPreferenceKey.self) { controlRegions = $0 }
        .fullScreenCover(isPresented: $showSortDeck, onDismiss: { Task { await refreshUnsorted() } }) {
            SortDeckView()
        }
        .onAppear {
            if hasOnboarded { startCameraFlow() }
        }
        .onChange(of: hasOnboarded) { _, done in
            if done { startCameraFlow() }
        }
        .onDisappear {
            camera.stopRunning()
            // Cancel any running self-timer. Its countdown lives in a Task that SwiftUI does not
            // auto-cancel (it is a bare Task, not a `.task`), and `countdown` is `@State` that
            // survives a tab switch, so without this the timer keeps ticking off-screen and fires
            // a capture into a stopped session. Clearing it makes the Task's own `countdown != nil`
            // guard return; `capturePhoto`'s `session.isRunning` check covers the final-tick race.
            countdown = nil
        }
        .onChange(of: selectedRoll) { persistSelectedRoll() }
        // `personalFallbackCount` only ever goes up, so every genuine fallback is its own change
        // even if two land back to back with identical copy. Fires for both a fresh capture that
        // raced the roll's own develop and a manual "Retry" of an item queued before it developed.
        .onChange(of: photos.personalFallbackCount) { _, count in
            guard count > 0 else { return }
            Haptics.success()
            withAnimation { rollDevelopedFallbackToast = true }
            Task {
                try? await Task.sleep(for: .seconds(3))
                withAnimation { rollDevelopedFallbackToast = false }
            }
        }
        // Defaults the camera to a roll you just created, until you deliberately switch away, 
        // selectedRoll is view-local state (persisted, but only restored once on appear), so a
        // roll created elsewhere has no other way to reach an already-mounted CameraView.
        .onReceive(NotificationCenter.default.publisher(for: .selectCameraRoll)) { note in
            // Same rule as `restoreSelectedRoll`: a developed roll can't take new shots, so it
            // is never a valid camera target, however it arrives.
            if let roll = note.object as? Roll, !roll.isDeveloped { selectedRoll = roll }
        }
        // The picker's "Start a roll" closes the picker first and opens the create sheet once it
        // has gone, rather than stacking one sheet on the other: CreateRollView already makes
        // the new roll the camera's target (`.selectCameraRoll` above).
        .sheet(isPresented: $showRollPicker, onDismiss: {
            guard startRollAfterPicker else { return }
            startRollAfterPicker = false
            showCreateRoll = true
        }) {
            RollPickerSheet(rolls: rolls.rolls, selected: $selectedRoll) {
                startRollAfterPicker = true
            }
        }
        .sheet(isPresented: $showCreateRoll) { CreateRollView() }
    }

    /// 1.6's camera: a full-width viewfinder between black bands.
    private var v1Layer: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // The viewfinder column: a flexible spacer above and the control strip below get
            // equal shares of the leftover height, which is what keeps the box exactly
            // centered between the physical screen top and the tab bar AND gives the shutter
            // strip a container that is precisely the bottom band, so its contents can
            // center themselves in it (a fixed lift drifted off-center across devices).
            VStack(spacing: 0) {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                CameraPreview(session: camera.session, camera: camera, onShutter: { shutter() }, excludedRegions: controlRegions,
                              site: "v1")
                    // A 3:4 viewfinder at full screen width, the geometric maximum for a 3:4
                    // box on a modern iPhone, so what the box shows is still exactly the saved
                    // photo (see CameraPreview.swift and CameraViewModel.previewAspectRatio;
                    // the crop math reads this view's real on-screen bounds, so the box's size
                    // never affects capture). The ~125pt black bands above/below are the
                    // unavoidable remainder of a max-size 3:4 box on a ~19.5:9 screen; the
                    // top bar floats in the upper band clear of the feed, the shutter strip
                    // fills the lower one. Zoom stays on the feed's bottom edge.
                    .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    // All corners rounded: the box floats between black bands on every edge.
                    .clipShape(RoundedRectangle(cornerRadius: 36))
                    // Tap-to-focus reticle. Attached to the box itself (before the outer
                    // layout) because `reticle.point` is in the preview view's own space.
                    .overlay {
                        if let reticle = camera.focusReticle {
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(accent, lineWidth: 1.5)
                                .frame(width: 72, height: 72)
                                .position(reticle.point)
                                .transition(.opacity)
                                .allowsHitTesting(false)
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: camera.focusReticle)
                    // Where the camera has found a subject. Same coordinate space as the reticle
                    // above, and attached to the box for the same reason.
                    .overlay { faceIndicators }
                    .animation(.easeOut(duration: 0.18), value: camera.faceRects)
                    // Camera taken away (another app, system pressure, a runtime error). A dim
                    // layer plus one line over the box, never a second preview layer or a blur,
                    // neither of which works on the live video layer on device.
                    .overlay { cameraUnavailableOverlay }
                    .animation(.easeOut(duration: 0.2), value: camera.isInterrupted)
                    // The shutter, the usual way to cancel a self-timer, is disabled while the
                    // camera is unavailable, so the countdown must not keep ticking under it.
                    .onChange(of: camera.isInterrupted) { _, now in
                        if now { countdown = nil }
                    }
                    // Zoom floats on the feed, just above the box's rounded bottom edge.
                    .overlay(alignment: .bottom) {
                        // The reported region covers the pills' widened touch areas too, or
                        // tap-to-focus would claim a touch the pill should have had.
                        zoomControl
                            .padding(Self.zoomTapInset)
                            .reportsControlRegion()
                            .padding(EdgeInsets(top: -Self.zoomTapInset.top, leading: -Self.zoomTapInset.leading,
                                               bottom: -Self.zoomTapInset.bottom, trailing: -Self.zoomTapInset.trailing))
                            .padding(.bottom, 14)
                    }
                    // Tips anchor to zero-size overlay probes, never to the functional views,
                    // so a visible popover can never participate in the box's layout. Both
                    // gesture tips below teach something you do TO THE FRAME ("tap the
                    // frame", "double-tap the frame"), so both anchor to its center rather
                    // than an edge, pointing the callout at the whole surface being taught,
                    // not at whichever button happened to trigger the tip's display rule.
                    // Mutually exclusive at runtime (rules never let both show at once), so
                    // sharing one center anchor point causes no visual collision.
                    .overlay(alignment: .center) {
                        Color.clear
                            .frame(width: 1, height: 1)
                    }
                    .overlay(alignment: .center) {
                        Color.clear
                            .frame(width: 1, height: 1)
                    }
                    // Wins the VStack's height negotiation: without this the two flexible
                    // bands split the height evenly with the box, squeezing it to ~60% size.
                    // Priority makes the box take its full 3:4-at-screen-width size first;
                    // the bands then share only the true remainder.
                    .layoutPriority(1)

                // The bottom band. The container renders even when permission is denied so
                // the box stays centered; only the controls inside are conditional.
                ZStack {
                    if camera.permission != .denied {
                        bottomBar
                            .reportsControlRegion()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(edges: .top)

            // VolumeShutterTip teaches the physical volume rocker, not any on-screen control, 
            // there is no button to anchor it to. Its probe sits near the device's actual
            // left edge, at roughly the volume rocker's real height (below the top bar, in
            // the upper third of the screen, matching where the buttons sit on current
            // iPhones), so the callout at least gestures toward the real hardware instead of
            // pointing at an unrelated on-screen control like the shutter.
            Color.clear
                .frame(width: 1, height: 1)
                .padding(.top, 190)
                .padding(.leading, 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(false)

            // Shutter flash overlay
            Color.white
                .opacity(camera.flashOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            if camera.permission == .denied {
                cameraDeniedOverlay
            } else {
                // The top bar keeps its safe-area anchoring in the upper band (the shutter
                // strip lives in the viewfinder column above, centered in the lower band).
                VStack(spacing: 0) {
                    topBar
                        .reportsControlRegion()
                    // Same top-slot toast idiom as the rest of the app (FeedView's "Reported,
                    // thanks", PhotoPagerView's "Shared to your page"): a quiet info line, not a
                    // warning, because nothing was lost, and it's told once here rather
                    // than folded into the Retry pill's own message, which only shows while
                    // something is still stuck.
                    if rollDevelopedFallbackToast {
                        // `isRollDevelopedRefusal` only knows the insert was refused (Postgres
                        // 42501), not why: a genuinely developed roll, a deleted one, or a
                        // membership that was removed all look identical from here, so the copy
                        // states the effect, not a cause it can't verify.
                        FlimToast("That roll isn't accepting shots anymore, so this one went to your Darkroom instead.",
                                  kind: .info, alignment: .leading)
                            .padding(.top, 10)
                            .padding(.horizontal, 24)
                    }
                    Spacer()
                }
                .animation(.snappy(duration: 0.25), value: rollDevelopedFallbackToast)

                coachOverlay

                // Self-timer countdown.
                if let countdown, countdown > 0 {
                    Text("\(countdown)")
                        .font(.system(size: 104, weight: .thin))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.4), radius: 12)
                        .transition(.scale.combined(with: .opacity))
                        .id(countdown)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    // MARK: - 1.7 camera (the Blend board, 1a and 1b)

    /// The roll being shot into, if it can still take shots.
    private var liveRoll: Roll? {
        guard let selectedRoll, !selectedRoll.isDeveloped else { return nil }
        return selectedRoll
    }

    /// 1.7's camera on 1.6's layout, control for control (owner, 2026-11-11 and 2026-11-13): the
    /// top band carries where the shot goes and the timer on the left and the upload state or
    /// "N to sort" on the right; the viewfinder runs full width, centred between the top of the
    /// screen and the bar; flip, the shutter and flash sit in the band below. The 1.7 parts stay:
    /// Paper or Slate with grain, the amber edge and countdown while shooting into a roll, the
    /// zoom dial and the light leak.
    private var deskLayer: some View {
        ZStack {
            DeskGround()

            // The bands above and below the frame share the leftover height equally, which keeps
            // the frame centred; each keeps a minimum for its controls, so on a short screen (the
            // Duo's outer display) the frame gives way rather than the controls.
            //
            // The top band's floor is the top bar itself, measured, plus a gap. It used to be a
            // flat 60pt, which knew nothing of the bar drawn over it: on a 6.1 to 6.3 inch phone
            // with 1.7's floating tab bar the even split left the band about 111pt, the bar
            // (status bar, padding, a 44pt pill) needs about 120, and the Personal pill sat on
            // the frame's top edge (KP's phone, 2026-11-28). Measured rather than a constant so a
            // bigger text size, which grows the pill, still clears.
            VStack(spacing: 0) {
                Color.clear
                    .frame(minHeight: Self.deskTopBandFloor(topBarBottom: deskTopBarBottom, bandTop: deskBandTop),
                           maxHeight: .infinity)
                    // The band's own top, not the stack's: the stack reports its safe-area frame
                    // (62pt down) even while it draws from the top of the screen.
                    .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).minY }) { deskBandTop = $0 }
                deskViewfinder("desk")
                    .layoutPriority(1)
                    // For CameraLayoutUITests: the frame the top bar must stay clear of.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("cameraViewfinder")
                ZStack {
                    if camera.permission != .denied {
                        deskBottomRow
                            .reportsControlRegion()
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 96, maxHeight: .infinity)
            }
            .ignoresSafeArea(edges: .top)

            Color.white
                .opacity(camera.flashOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // Camera off: said inside the dark frame (Blend 2, 8j), not over the desk.
            if camera.permission != .denied {
                VStack(spacing: 0) {
                    deskTopBar
                        .reportsControlRegion()
                        .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).maxY }) { deskTopBarBottom = $0 }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("cameraTopBar")
                    if rollDevelopedFallbackToast {
                        FlimToast("That roll isn't accepting shots anymore, so this one went to your Darkroom instead.",
                                  kind: .info, alignment: .leading)
                            .padding(.top, 10)
                            .padding(.horizontal, 24)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    Spacer()
                }
                .animation(.snappy(duration: 0.25), value: rollDevelopedFallbackToast)

                if let countdown, countdown > 0 {
                    Text("\(countdown)")
                        .font(.system(size: 104, weight: .thin))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.4), radius: 12)
                        .transition(.scale.combined(with: .opacity))
                        .id(countdown)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    /// The camera on the Duo's open display (Blend 2, 6f): the viewfinder at full height on the
    /// left, its top bar above it, and flip, the shutter and flash stacked in a column on the
    /// trailing side, near the thumb (the phone's bottom row, turned on its side).
    private var deskOpenLayer: some View {
        ZStack {
            DeskGround()
            VStack(spacing: 10) {
                if camera.permission != .denied {
                    deskTopBar
                        .reportsControlRegion()
                }
                HStack(spacing: 24) {
                    deskViewfinder("deskOpen")
                    if camera.permission != .denied {
                        VStack(spacing: 30) {
                            deskFlipButton
                            ShutterButton(isCapturing: camera.isCapturing,
                                          unavailableReason: camera.isInterrupted ? (camera.interruptionReason ?? "Camera unavailable") : nil) { shutter() }
                            deskFlashSlot
                        }
                        .reportsControlRegion()
                        .frame(width: 96)
                    }
                }
                // Clear of the rail on the leading side as on the trailing one: flush, the
                // viewfinder's corner sat against the rail (open Duo, 2026-11-18).
                .padding(.leading, 20)
                .padding(.trailing, 20)
                .padding(.bottom, 12)
            }
            Color.white
                .opacity(camera.flashOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            if let countdown, countdown > 0 {
                Text("\(countdown)")
                    .font(.system(size: 104, weight: .thin))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 12)
                    .transition(.scale.combined(with: .opacity))
                    .id(countdown)
                    .allowsHitTesting(false)
            }
        }
    }

    /// The size of the round controls beside the shutter, 1.6's prominent circle.
    private static let deskSideControl: CGFloat = GlassIconSize.prominent.diameter

    private var deskFlipButton: some View {
        Button {
            camera.flipCamera()
            Haptics.tap()
        } label: {
            Image(systemName: Self.flipCameraSymbol)
                .font(.system(size: GlassIconSize.glyphSize, weight: .medium))
                .foregroundStyle(FlimTheme.textPrimary)
                .frame(width: Self.deskSideControl, height: Self.deskSideControl)
                .background(Circle().fill(FlimTheme.surface))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Flip camera")
    }

    /// Flash, opposite flip as in 1.6. The front camera has none, so the slot keeps its size
    /// empty and the shutter stays centred between the two.
    private var deskFlashSlot: some View {
        ZStack {
            if camera.isFlashSupported {
                Button {
                    cycleFlash()
                } label: {
                    Image(systemName: flashIcon)
                        .contentTransition(.symbolEffect(.replace))
                        .font(.system(size: GlassIconSize.glyphSize, weight: .medium))
                        .foregroundStyle(flashMode == .off ? FlimTheme.textPrimary : FlimTheme.ink(accent))
                        .frame(width: Self.deskSideControl, height: Self.deskSideControl)
                        .background(Circle().fill(FlimTheme.surface))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Flash")
                .accessibilityValue(flashMode == .off ? "Off" : (flashMode == .auto ? "Auto" : "On"))
            }
        }
        .frame(width: Self.deskSideControl, height: Self.deskSideControl)
    }

    /// The first-run hint (Blend 2, 7f), standing in for 1.6's full-screen coach. Seeing it
    /// counts as having seen the coach, so the notification ask still waits for it.
    private var deskFirstShotHint: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.3)) { hasSeenCoach = true }
        } label: {
            Text("Take your first shot. It waits in your Darkroom until you post it.")
                .flimFont(14, relativeTo: .footnote)
                .foregroundStyle(DeskColor.ink)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(DeskColor.rgb(0xFBF6F0), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                .environment(\.colorScheme, .light)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 32)
        .accessibilityHint("Dismisses the hint")
    }

    /// The viewfinder's corner: 1.6's rounded box, a touch softer than its 36.
    private static let deskFrameRadius: CGFloat = FlimRadius.viewfinder

    /// The top band's minimum height: down to the measured top bar's bottom edge plus a 10pt
    /// gap, never under 60 (before the bar has been measured, or with no bar). Pure for tests.
    static func deskTopBandFloor(topBarBottom: CGFloat, bandTop: CGFloat) -> CGFloat {
        max(60, topBarBottom - bandTop + 10)
    }

    /// `site` names the layout it sits in, for `CameraPreviewTrace`.
    private func deskViewfinder(_ site: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.deskFrameRadius, style: .continuous)
        return CameraPreview(session: camera.session, camera: camera, onShutter: { shutter() }, excludedRegions: controlRegions,
                             site: site)
            // Dark under the picture, so the frame reads as a frame while the camera starts.
            .background(Color.black)
            // Full width at 3:4: what the frame shows is the photo.
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
            // The warm leak sits on the viewfinder only (Blend 1, 1a); the saved photo never has it.
            .overlay { if cameraLeak { DeskLightLeak() } }
            .clipShape(shape)
            .overlay {
                if let reticle = camera.focusReticle {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(accent, lineWidth: 1.5)
                        .frame(width: 72, height: 72)
                        .position(reticle.point)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.2), value: camera.focusReticle)
            .overlay { faceIndicators }
            .animation(.easeOut(duration: 0.18), value: camera.faceRects)
            .overlay { cameraUnavailableOverlay.clipShape(shape) }
            .overlay {
                if camera.permission == .denied {
                    // Light text whatever the desk: it sits on the dark frame.
                    cameraDeniedOverlay
                        .padding(.bottom, -60)
                        .environment(\.colorScheme, .dark)
                }
            }
            .animation(.easeOut(duration: 0.2), value: camera.isInterrupted)
            .onChange(of: camera.isInterrupted) { _, now in
                if now { countdown = nil }
            }
            // Shooting into a roll: an amber edge, so you always know where the shot is going.
            .overlay {
                shape.strokeBorder(accent, lineWidth: liveRoll == nil ? 0 : 2.5)
                    .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.25), value: liveRoll?.id)
            .overlay(alignment: .bottom) {
                VStack(spacing: 12) {
                    // Blend 2, 7f: once, until the first shot (or a tap).
                    if !hasSeenCoach, camera.permission == .authorized {
                        deskFirstShotHint
                            // Its tap dismisses the hint only; without this it also reached the
                            // preview's tap-to-focus underneath (nightly review, 2026-11-12).
                            .reportsControlRegion()
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    // Nothing to zoom with no camera: refused, or taken by a call or another app.
                    if camera.permission != .denied, !camera.isInterrupted {
                        DeskZoomDial(camera: camera, presets: zoomPresets, label: zoomLabel)
                            .reportsControlRegion()
                    }
                }
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity)
    }

    /// The top band (1.6's top bar on the desk): where the shot goes and the timer beside it, and
    /// on the right the upload state or the shots waiting to be sorted.
    private var deskTopBar: some View {
        HStack(spacing: 0) {
            deskRollPill
                .layoutPriority(-1)
            deskRoundControl(label: "Self timer",
                             value: selfTimerSeconds == 0 ? "Off" : "\(selfTimerSeconds) seconds",
                             tinted: selfTimerSeconds > 0) {
                selfTimerSeconds = selfTimerSeconds == 0 ? 3 : (selfTimerSeconds == 3 ? 10 : 0)
                Haptics.tap()
            } content: {
                HStack(spacing: 1) {
                    Image(systemName: "timer")
                    if selfTimerSeconds > 0 {
                        Text("\(selfTimerSeconds)")
                            .font(.system(size: 11, weight: .bold))
                            .fixedSize()
                    }
                }
            }
            .padding(.leading, 16)
            Spacer(minLength: 8)
            deskStatus
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .animation(.snappy(duration: 0.2), value: liveRoll?.id)
    }

    /// Where the shot goes: Personal, or the roll with its countdown in mono and an amber ring.
    private var deskRollPill: some View {
        Button { showRollPicker = true } label: {
            HStack(spacing: 6) {
                Image(systemName: liveRoll == nil ? "person.fill" : "film.stack")
                    .font(.system(size: 12, weight: .semibold))
                Text(liveRoll?.name ?? "Personal")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let roll = liveRoll {
                    TimelineView(.periodic(from: .now, by: 1)) { tl in
                        Text(DeskType.clock(roll.revealAt.timeIntervalSince(tl.date)))
                            .font(DeskType.data(11))
                            .monospacedDigit()
                            .fixedSize()
                    }
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(liveRoll == nil ? FlimTheme.textPrimary : FlimTheme.ink(accent))
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(FlimTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(FlimTheme.ink(accent).opacity(liveRoll == nil ? 0 : 0.7), lineWidth: 1.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Send photos to")
        .accessibilityValue(liveRoll?.name ?? "Personal")
    }

    private func deskRoundControl<Content: View>(label: String, value: String, tinted: Bool,
                                                 action: @escaping () -> Void,
                                                 @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            content()
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(tinted ? FlimTheme.ink(accent) : FlimTheme.textPrimary)
                .frame(width: 44, height: 44)
                .background(Circle().fill(FlimTheme.surface))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    /// Right of the top band: a stuck shot (not saved, or queued with Retry), a quiet spinner
    /// while one uploads ("Saving N" for a burst), or the shots waiting in the sort deck.
    @ViewBuilder
    private var deskStatus: some View {
        if let status = captureStatus, !status.isInBetween {
            CaptureStatusChip(status: status, rollName: liveRoll?.name) {
                Task { await photos.retryFailedUploads() }
            }
            .frame(maxWidth: 220, alignment: .trailing)
            .transition(.opacity)
        } else if captureStatus?.isInBetween == true {
            HStack(spacing: 6) {
                ProgressView().tint(FlimTheme.textPrimary).controlSize(.mini)
                if photos.pendingCaptureCount > 1 {
                    Text("Saving \(photos.pendingCaptureCount)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(FlimTheme.textPrimary)
                        .lineLimit(1).fixedSize()
                }
            }
            .padding(.horizontal, photos.pendingCaptureCount > 1 ? 12 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background(FlimTheme.surface, in: Capsule())
            .accessibilityLabel(photos.pendingCaptureCount > 1
                ? "Saving \(photos.pendingCaptureCount) photos, then uploading"
                : "Uploading")
            .transition(.opacity)
        } else if unsortedCount > 0 {
            Button { showSortDeck = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.up.fill").font(.system(size: 12))
                    Text("\(unsortedCount) to sort")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).fixedSize()
                }
                .foregroundStyle(Color(white: 0.1))
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(unsortedCount) to sort")
            .transition(.opacity)
        }
    }

    /// Flip on the left, the shutter in the middle, flash on the right: 1.6's strip.
    private var deskBottomRow: some View {
        ZStack {
            ShutterButton(isCapturing: camera.isCapturing,
                          unavailableReason: camera.isInterrupted ? (camera.interruptionReason ?? "Camera unavailable") : nil) { shutter() }
            HStack {
                deskFlipButton

                Spacer()

                deskFlashSlot
            }
            .padding(.horizontal, 44)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Selected roll persistence
    //
    // Camera defaults back to Personal on every relaunch otherwise, which is easy to shoot
    // into by mistake right after opening a roll. Keyed per user id (UserDefaults, matching
    // RollDetailView's per-roll key pattern) so switching accounts on one device can't leak
    // one user's roll pick into another's camera.

    /// Adopts the persisted pick if it still exists and hasn't developed yet, a developed roll
    /// can't take new shots, so we fall back to Personal in that case.
    ///
    /// Runs on EVERY appearance, not once per launch. The once-only guard existed so returning to
    /// the Camera tab couldn't clobber a live in-session pick, but every pick is persisted the
    /// moment it's made (`onChange(of: selectedRoll)` below), so the stored value IS the live
    /// pick and re-reading can only ever restore what was last chosen. Running once was also what
    /// made a roll created or joined from another tab fail to take effect: nothing re-read the
    /// value it had written.
    private func restoreSelectedRoll(userId: UUID) {
        guard let savedId = CameraRollSelection.savedRollId(for: userId) else { return }
        if let roll = rolls.rolls.first(where: { $0.id == savedId }), !roll.isDeveloped {
            selectedRoll = roll
        } else {
            CameraRollSelection.save(nil, for: userId)
            selectedRoll = nil
        }
    }

    private func persistSelectedRoll() {
        guard let userId = auth.currentUser?.id else { return }
        CameraRollSelection.save(selectedRoll?.id, for: userId)
    }

    /// Starts (or restarts) the camera preview/session and kicks off the roll-restore fetch.
    /// Called every time this view appears, exactly as before onboarding-gating existed, 
    /// `camera.start()`/`configure()`/`startRunning()` are already idempotent internally, and
    /// re-running `refreshUnsorted()` on every tab revisit is expected. The
    /// only thing gated is WHEN it may first run: not until onboarding has finished
    /// (`hasOnboarded == true`), since this is what triggers `AVCaptureDevice.requestAccess`
    /// on first launch via `CameraViewModel.start()`. `onAppear` covers the "already
    /// onboarded" case; `onChange(of: hasOnboarded)` covers finishing onboarding while this
    /// view is already mounted underneath the cover.
    /// Hairline rectangles over the faces the camera has found, in the preview view's own
    /// coordinate space (converted in `CameraPreview`).
    ///
    /// Deliberately minimal: accent-tinted, sub-point stroke, no labels, no corner ticks, no
    /// count. It should read as the camera quietly paying attention rather than as a HUD, so it
    /// stays legible against both a bright sky and a dark room without ever becoming the subject.
    /// Suppressed while the tap-to-focus reticle is up, so a tap gives one clear answer instead of
    /// two overlapping boxes.
    @ViewBuilder
    private var faceIndicators: some View {
        if camera.focusReticle == nil, !camera.faceRects.isEmpty {
            ZStack {
                // Indexed rather than keyed on the rect: the values change every detection frame,
                // and identity-per-value would make each one a fresh insert, so they'd flicker
                // instead of gliding.
                ForEach(Array(camera.faceRects.enumerated()), id: \.offset) { _, rect in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(accent.opacity(0.75), lineWidth: 0.75)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func startCameraFlow() {
        // Now, in the appear's own turn, not inside the Task below: a disappear that lands
        // before that Task runs must be able to cancel the start (see `markSessionWanted`).
        camera.markSessionWanted()
        camera.flashMode = flashMode
        // Warm the Taptic Engine while the camera spins up, so the shutter's haptic fires with
        // the press instead of trailing it the first time.
        Haptics.prepare()
        Task { await refreshUnsorted() }
        Task {
            await camera.start()
            if let userId = auth.currentUser?.id {
                try? await rolls.fetchRolls(for: userId)
                restoreSelectedRoll(userId: userId)
            }
        }
    }

    private func shutter() {
        if countdown != nil { countdown = nil; return }   // tapping again cancels the timer
        // The volume rocker reaches here with the on-screen shutter disabled. Say no out loud
        // rather than firing into a session that cannot take the shot.
        guard !camera.isInterrupted else { Haptics.error(); return }
        if selfTimerSeconds > 0 { startCountdown() } else { capture() }
    }

    private func capture() {
        // A self-timer can run out after the camera was taken away mid-countdown.
        guard !camera.isInterrupted else { Haptics.error(); return }
        Haptics.shutter()
        // 1.7's first-shot hint goes with the first shot.
        if AppInfo.is17, !hasSeenCoach { withAnimation(.easeInOut(duration: 0.3)) { hasSeenCoach = true } }
        // No app shutter sound, AVCapturePhotoOutput plays the system camera-shutter sound itself
        // at the actual capture (correctly timed, and after the flash fires). Playing our own too
        // caused a double shutter noise with flash on.
        guard let userId = auth.currentUser?.id else { return }
        camera.capturePhoto(delivery: captureDelivery(userId: userId))
        // Feeds VolumeShutterTip's "has taken a few shots" rule.
    }

    private func startCountdown() {
        var remaining = selfTimerSeconds
        withAnimation(.snappy) { countdown = remaining }
        Task {
            while remaining > 0 {
                Haptics.tap()
                try? await Task.sleep(for: .seconds(1))
                guard countdown != nil else { return }   // cancelled
                remaining -= 1
                withAnimation(.snappy) { countdown = remaining }
            }
            countdown = nil
            capture()
        }
    }

    // MARK: - Zoom control

    private var zoomPresets: [CGFloat] {
        camera.supportsUltraWide ? [0.5, 1, 2] : [1, 2]
    }
    private var activeZoomPreset: CGFloat {
        zoomPresets.min(by: { abs($0 - camera.zoomFactor) < abs($1 - camera.zoomFactor) }) ?? 1
    }
    private func zoomLabel(_ z: CGFloat) -> String {
        z.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(z))×" : String(format: "%.1f×", z)
    }

    /// The camera with its turn-around arrows, the system's own flip glyph, rather than the
    /// generic two-arrow "refresh" it used to be. `TabSymbolTests` checks it resolves.
    static let flipCameraSymbol = "camera.rotate"

    /// How far each zoom pill's touch area reaches past its 34x30 capsule: 7 up and down makes
    /// 44 tall, and half the 10pt gap each way makes 44 wide, so neighbours meet without
    /// overlapping. The pills look exactly as they did.
    private static let zoomTapInset = EdgeInsets(top: 7, leading: 5, bottom: 7, trailing: 5)

    private var zoomControl: some View {
        HStack(spacing: 10) {
            ForEach(zoomPresets, id: \.self) { level in
                let active = level == activeZoomPreset
                Button {
                    withAnimation(.snappy(duration: 0.2)) { camera.zoom(to: level) }
                    Haptics.tap()
                } label: {
                    Text(active ? zoomLabel(camera.zoomFactor) : zoomLabel(level))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(active ? .black : .white)
                        .frame(minWidth: 34, minHeight: 30)
                        .padding(.horizontal, active ? 5 : 0)
                        .background(active ? accent : Color.black.opacity(0.35), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(active ? 0 : 0.15), lineWidth: 1))
                }
                .contentShape(Capsule())
                .expandTapTarget(top: Self.zoomTapInset.top, leading: Self.zoomTapInset.leading,
                                 bottom: Self.zoomTapInset.bottom, trailing: Self.zoomTapInset.trailing)
                .accessibilityLabel("\(zoomLabel(level)) zoom")
                .accessibilityAddTraits(active ? [.isSelected] : [])
            }
        }
        .animation(.snappy(duration: 0.2), value: camera.zoomFactor)
    }

    private func refreshUnsorted() async {
        guard let uid = auth.currentUser?.id else { return }
        // `nil` (a dropped fetch) keeps the last known badge count rather than flashing it to
        // zero, same keep-last-known rule as `DarkroomView.reload`'s own `fetchUnsorted` read.
        guard let count = await photos.unsortedPhotoCount(userId: uid) else { return }
        await MainActor.run { withAnimation { unsortedCount = count } }
    }

    // MARK: - Top bar

    /// "18m left" inside the roll capsule, once the roll is within an hour of developing.
    ///
    /// This is the only place the approaching reveal can change what someone DOES, because at
    /// reveal the roll closes to new shots: the last hour is the last chance to add to it, and the
    /// camera is the screen you're on when that matters. Hence "left" rather than a countdown to
    /// an event, which is what the Rolls list already says.
    ///
    /// `fixedSize` and a raised layout priority on purpose. The capsule is the one compressible
    /// element in the top bar, and a long roll name previously pushed the whole row off-screen; the
    /// name still truncates, but the countdown must not, or the one piece of urgent information
    /// would be the first thing dropped.
    private struct RollClosingLabel: View {
        let roll: Roll
        // Nested types get their own read: the environment is per-view, not inherited from the
        // enclosing struct the way a stored property would be.
        @Environment(\.flimAccent) private var accent

        var body: some View {
            // Ticks every second so the final under-a-minute window counts down properly. Scoped
            // to this label alone, so nothing else in the camera's top bar re-evaluates with it.
            TimelineView(.periodic(from: .now, by: 1)) { tl in
                if let label = RollImminence.closingLabel(roll: roll, now: tl.date) {
                    HStack(spacing: 5) {
                        Text("·").foregroundStyle(accent.opacity(0.5))
                        Text(label)
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                    }
                    .fixedSize()
                    .layoutPriority(1)
                    .accessibilityLabel("\(label) to add photos to this roll")
                }
            }
        }
    }

    private var topBar: some View {
        GlassGroup(spacing: 16) {
            HStack {
                // Roll target selector, this pill is the ONLY compressible element in the row
                // (the timer beside it is a fixed 44pt circle). No .fixedSize here: that would defeat
                // lineLimit/truncation and let a long roll name push the whole row off-screen
                // (regressed with a long-named roll on both a 13 and a 17 Pro Max).
                Button { showRollPicker = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: selectedRoll == nil ? "person.fill" : "film.stack")
                            .font(.system(size: 12))
                        Text(selectedRoll?.name ?? "Personal")
                            .flimFont(13, weight: .medium)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let selectedRoll {
                            // Defensive: `selectedRoll` should never hold a developed roll (both
                            // `.onReceive(.selectCameraRoll)` and `restoreSelectedRoll` gate on
                            // `isDeveloped`), but if it ever does, this is the same tertiary
                            // treatment `RollPickerSheet` gives a closed roll rather than a
                            // countdown to a reveal that already happened.
                            if selectedRoll.isDeveloped {
                                Text("· developed")
                                    .flimFont(12)
                            } else {
                                RollClosingLabel(roll: selectedRoll)
                            }
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    // A roll target should be unmistakable at a glance, accent-tinted with a
                    // matching ring when a roll is selected; neutral white for Personal; muted
                    // tertiary for the developed-roll edge case above.
                    .foregroundStyle(selectedRoll == nil ? .white : (selectedRoll?.isDeveloped == true ? FlimTheme.textTertiary : accent))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    // The same height as the timer's circle beside it, so the row reads as one.
                    .frame(minHeight: GlassIconSize.regular.diameter)
                }
                .contentShape(Capsule())
                .glassCapsule(interactive: true)
                .overlay(
                    Capsule().stroke(accent.opacity(selectedRoll == nil || selectedRoll?.isDeveloped == true ? 0 : 0.55), lineWidth: 1)
                )
                .layoutPriority(-1)
                .accessibilityLabel("Send photos to")
                .accessibilityValue(selectedRoll?.name ?? "Personal")

                // Self-timer (Off → 3s → 10s). Minimal: dim when off, accent + value when set.
                // (Flip and flash both live in the bottom strip beside the shutter now.)
                GlassIconButton {
                    selfTimerSeconds = selfTimerSeconds == 0 ? 3 : (selfTimerSeconds == 3 ? 10 : 0)
                    Haptics.tap()
                } label: {
                    // The seconds sit inside the circle beside the glyph, so the control keeps
                    // its size whatever the setting. Capped at xLarge: past it "10" no longer
                    // fits the fixed circle beside the glyph.
                    HStack(spacing: 1) {
                        Image(systemName: "timer")
                        if selfTimerSeconds > 0 {
                            Text("\(selfTimerSeconds)")
                                .flimFont(11, weight: .bold, relativeTo: .caption2)
                                .dynamicTypeSize(...DynamicTypeSize.xLarge)
                                .fixedSize()
                        }
                    }
                    .foregroundStyle(selfTimerSeconds == 0 ? .white : accent)
                }
                .padding(.leading, 8)
                .accessibilityLabel("Self timer")
                .accessibilityValue(selfTimerSeconds == 0 ? "Off" : "\(selfTimerSeconds) seconds")

                Spacer()

                // The top of the camera as it was before the v2 chip, by the owner's choice
                // (2026-09-29): a small spinner while a shot uploads, then "N to sort". A normal
                // shot passes through saved and uploading in about a second, and words for each
                // step were noise nobody could read. Only the two states that need the person
                // keep the chip: not saved yet, and queued (offline or failed, with Retry).
                if let status = captureStatus, !status.isInBetween {
                    CaptureStatusChip(status: status,
                                      rollName: selectedRoll.flatMap { $0.isDeveloped ? nil : $0.name }) {
                        Task { await photos.retryFailedUploads() }
                    }
                    .frame(maxWidth: 260, alignment: .trailing)
                } else if captureStatus?.isInBetween == true {
                    // "Saving N" once more than one shot is in line, so a burst on a slow
                    // connection reads as shots safely kept, not as a hang.
                    HStack(spacing: 6) {
                        ProgressView().tint(.white).controlSize(.mini)
                        if photos.pendingCaptureCount > 1 {
                            Text("Saving \(photos.pendingCaptureCount)")
                                .flimFont(13, weight: .medium)
                                .foregroundStyle(.white)
                                .lineLimit(1).fixedSize()
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.horizontal, photos.pendingCaptureCount > 1 ? 12 : 0)
                    .glassCapsule()
                    .accessibilityLabel(photos.pendingCaptureCount > 1
                        ? "Saving \(photos.pendingCaptureCount) photos, then uploading"
                        : "Uploading")
                } else if unsortedCount > 0 {
                    Button { showSortDeck = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.stack.3d.up.fill").font(.system(size: 12))
                            Text("\(unsortedCount) to sort").flimFont(13, weight: .semibold)
                                .lineLimit(1).fixedSize()
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(accent, in: Capsule())
                    }
                    .accessibilityLabel("\(unsortedCount) to sort")
                }
            }
        }
        .padding(.top, 12)
        .padding(.horizontal, 20)
    }

    // MARK: - Bottom bar (shutter)

    /// The bottom-band strip: flip on the left, shutter dead center, flash on the right.
    /// Everything centers vertically in the band via the containing ZStack; the flanking
    /// buttons keep the shutter company so the band reads as a control strip, not a void.
    private var bottomBar: some View {
        ZStack {
            ShutterButton(isCapturing: camera.isCapturing,
                          unavailableReason: camera.isInterrupted ? (camera.interruptionReason ?? "Camera unavailable") : nil) { shutter() }
            HStack {
                // Flip lives here rather than the top bar: it's the most-reached-for control
                // after the shutter, and it balances the flash on the opposite side.
                GlassIconButton(size: .prominent) {
                    camera.flipCamera()
                    Haptics.tap()
                } label: {
                    Image(systemName: Self.flipCameraSymbol)
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("Flip camera")

                Spacer()

                // Hidden on the front camera (no flash), exactly as in its old top-bar spot.
                if camera.isFlashSupported {
                    GlassIconButton(size: .prominent) {
                        cycleFlash()
                    } label: {
                        Image(systemName: flashIcon)
                            .contentTransition(.symbolEffect(.replace))
                            .foregroundStyle(flashMode == .off ? .white : accent)
                    }
                    .accessibilityLabel("Flash")
                    .accessibilityValue(flashMode == .off ? "Off" : (flashMode == .auto ? "Auto" : "On"))
                }
            }
            .padding(.horizontal, 44)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Camera unavailable

    /// Shown over the viewfinder while `camera.isInterrupted`: the frozen last frame dimmed, one
    /// line naming the state, one saying why, and a retry only when the session will not come
    /// back by itself. Always mounted; empty when the camera is fine, so the box never re-lays out.
    @ViewBuilder
    private var cameraUnavailableOverlay: some View {
        if camera.isInterrupted {
            ZStack {
                Color.black.opacity(0.6)
                VStack(spacing: 8) {
                    // Icon and copy read as one element; the retry stays its own button.
                    VStack(spacing: 8) {
                        Image(systemName: "video.slash.fill")
                            .font(.system(size: 22, weight: .regular))
                            .foregroundStyle(.white.opacity(0.85))
                            .accessibilityHidden(true)
                        Text("Camera unavailable")
                            .flimType(.name)
                            .foregroundStyle(.white)
                        if let reason = camera.interruptionReason {
                            Text(reason)
                                .flimType(.meta)
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    if camera.canRetryCamera {
                        Button {
                            Haptics.tap()
                            camera.retryCamera()
                        } label: {
                            Text(camera.isRestartingSession ? "Starting\u{2026}" : "Try again")
                                .flimType(.control)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .frame(minHeight: 44)
                        }
                        .disabled(camera.isRestartingSession)
                        .contentShape(Capsule())
                        .glassCapsule(interactive: true)
                        .padding(.top, 6)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    // MARK: - Camera permission denied

    /// A refusal is not a dead tab (v2 batch 2): it says where the switch is and offers the
    /// part of the app that still works. The tab itself stays; hiding it would make the refusal
    /// look like a broken app.
    private var cameraDeniedOverlay: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 40, weight: .ultraLight))
                .foregroundStyle(FlimTheme.ink(accent))
            Text("\(AppInfo.appName) can't use the camera")
                .modifier(DeskTitleOr(size: 24) { $0.flimFont(20, weight: .light, relativeTo: .title3) })
                .foregroundStyle(AppInfo.is17 ? FlimTheme.textPrimary : .white)
                .multilineTextAlignment(.center)
            Text("Camera access is off for \(AppInfo.appName) in iOS Settings. You can still see your friends' photos and reply to them.")
                .flimType(.body)
                .foregroundStyle(FlimTheme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 44)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            } label: {
                Text("Open Settings")
                    .flimType(.control)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 32)
                    .frame(minHeight: 48)
                    .background(accent, in: Capsule())
            }
            .padding(.top, 8)
            Button {
                NotificationCenter.default.post(name: .openPushDestination, object: PushDestination.feed)
            } label: {
                Text("Back to Feed")
                    .flimType(.label)
                    .foregroundStyle(FlimTheme.textSecondary)
                    .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 60)
    }

    // MARK: - First-run coachmark

    @ViewBuilder
    private var coachOverlay: some View {
        if !hasSeenCoach {
            ZStack {
                Color.black.opacity(0.74).ignoresSafeArea()

                VStack(spacing: 16) {
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 38, weight: .ultraLight))
                        .foregroundStyle(FlimTheme.ink(accent))

                    Text("Point. Shoot. Sort.")
                        .flimFont(24, weight: .light)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)

                    // Was "about a minute", which is true of neither path: personal shots develop
                    // in zero seconds and roll shots in twelve hours. It also contradicted the
                    // onboarding card read a minute earlier, on the screen that teaches the one
                    // mechanic the whole app is built on. "Shoot now. See it later." said the
                    // same wrong thing about a personal shot, which is seen straight away.
                    Text("Your own shots land in the Darkroom right away, to keep or post. Shots sent to a shared roll stay hidden until the roll develops.")
                        .flimFont(15)
                        .foregroundStyle(FlimTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                        .padding(.top, 2)

                    Button {
                        Haptics.tap()
                        withAnimation(.easeInOut(duration: 0.3)) { hasSeenCoach = true }
                    } label: {
                        Text("Got it")
                            .flimFont(15, weight: .semibold)
                            .foregroundStyle(.black)
                            .padding(.horizontal, 40)
                            .padding(.vertical, 13)
                            .background(accent, in: Capsule())
                    }
                    .padding(.top, 10)
                }
            }
            .transition(.opacity)
        }
    }

    // MARK: - Wire capture → film filter → upload

    private func captureDelivery(userId: UUID) -> (Data) -> Void {
        // Snapshot at the shutter, before flash metering, processing or a fold can change it.
        let capturedAt = Date.now
        let photoId = UUID()
        let previewAspect = camera.previewAspectRatio
        let rollId = selectedRoll?.id
        let rollName = selectedRoll?.name
        // The already-loaded reveal instant for this roll, used only if the fresh fetch
        // `enqueueCapture` makes for it fails outright (see `PhotoService.developDate`).
        let knownRevealAt = selectedRoll?.revealAt
        let stock = selectedStock
        return { data in
            guard CaptureDeliveryRoute.uploadsNow(capturedFor: userId, signedIn: auth.currentUser?.id) else {
                // Keep a late shot for its original account's replay; never upload it using the
                // next account's session, or put it in that account's retry UI.
                let pending = PendingCapture(id: photoId, userId: userId, rollId: rollId,
                                             capturedAt: capturedAt, stockId: stock.id,
                                             knownRevealAt: knownRevealAt, previewAspect: previewAspect)
                // Through PhotoService, so the write is marked in flight and a recovery pass
                // for that account coming back can't prune it half-written.
                Task { await photos.keepForReplay(pending, raw: data) }
                return
            }
            // Serial pipeline: bakes the film look in + uploads one shot at a time, so a
            // rapid burst can't race and fail. Fires a local develop reminder on success.
            photos.enqueueCapture(rawData: data, stock: stock, userId: userId, rollId: rollId,
                                  knownRevealAt: knownRevealAt,
                                  previewAspect: previewAspect, capturedAt: capturedAt,
                                  photoId: photoId) { photo in
                await refreshUnsorted()   // keep the "to sort" count live as shots come in
                guard notificationsEnabled else { return }
                // Gated on the PHOTO's own rollId, not the roll selected at capture time: a roll
                // that finishes developing mid-upload falls back to a personal instant
                // (`PhotoService.captureAsPersonalFallback`), landing with `rollId == nil` even
                // though `rollId` above was captured non-nil. Scheduling "your roll developed" for
                // a roll this shot never actually reached would tell the user something false.
                //
                // Personal instants are ready immediately (no reminder). Roll shots share a
                // reveal, schedule ONE collapsed notification per roll, with your shot count.
                if let landedRollId = photo.rollId, let rollName {
                    await notifications.requestAuthorizationIfNeeded()
                    // Counted on the server. This used to filter the loaded page, which holds
                    // one page of whatever query ran last and may not be this roll at all, so the
                    // reminder could quote a number from somewhere else entirely.
                    let count = await photos.rollPhotoCount(rollId: landedRollId, userId: userId)
                    await notifications.scheduleRollDevelopNotification(
                        rollId: landedRollId, rollName: rollName,
                        developsAt: photo.developsAt, photoCount: count, userId: userId
                    )
                }
            }
        }
    }
}

// MARK: - Shutter button

private struct ShutterButton: View {
    let isCapturing: Bool
    /// Non-nil while the camera is unavailable: the button dims, stops responding, and reads the
    /// reason to VoiceOver instead of looking live over a frozen viewfinder.
    var unavailableReason: String? = nil
    let action: () -> Void
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                // A slow breathing halo that quietly invites the tap.
                Circle()
                    .stroke((AppInfo.is17 ? FlimTheme.textPrimary : Color.white).opacity(0.18), lineWidth: 2)
                    .frame(width: 84, height: 84)
                    .scaleEffect(pulse ? 1.14 : 0.94)
                    .opacity(pulse ? 0 : 0.9)
                Circle()
                    .stroke((AppInfo.is17 ? FlimTheme.textPrimary : Color.white).opacity(AppInfo.is17 ? 0.35 : 0.6), lineWidth: 3)
                    .frame(width: 70, height: 70)
                Circle()
                    .fill(.white)
                    .frame(width: 60, height: 60)
                    .scaleEffect(isCapturing ? 0.85 : 1)
            }
            // Comfortable thumb target that matches the full breathing halo, not just the
            // solid 60pt disc.
            .frame(width: 84, height: 84)
            .contentShape(Circle())
        }
        .animation(.spring(duration: 0.2, bounce: 0.4), value: isCapturing)
        .disabled(isCapturing || unavailableReason != nil)
        .opacity(unavailableReason == nil ? 1 : 0.35)
        .animation(.easeOut(duration: 0.2), value: unavailableReason)
        .accessibilityLabel("Take photo")
        .accessibilityHint(unavailableReason.map { "Camera unavailable. \($0)" } ?? "")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.9).repeatForever(autoreverses: false)) {
                pulse = true
            }
        }
    }
}

// MARK: - Roll picker sheet

private struct RollPickerSheet: View {
    @Environment(\.flimAccent) private var accent
    let rolls: [Roll]
    @Binding var selected: Roll?
    /// "Start a roll", from the empty state. The caller opens the create sheet once this one
    /// has dismissed.
    var onStartRoll: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    /// Still-open rolls first, then rolls that developed within the last day, each group keeping
    /// the newest-created-first order it arrived in. See `rollPickerDestinations`.
    private var destinations: [Roll] { rollPickerDestinations(from: rolls, now: .now) }

    var body: some View {
        NavigationStack {
            ZStack {
                List {
                    // Personal (no roll)
                    Button {
                        selected = nil
                        dismiss()
                    } label: {
                        HStack {
                            Label("Personal", systemImage: "person.fill")
                                .foregroundStyle(FlimTheme.textPrimary)
                            Spacer()
                            if selected == nil {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(FlimTheme.ink(accent))
                            }
                        }
                    }
                    .listRowBackground(FlimTheme.sheetRow)

                    ForEach(destinations) { roll in
                        let isClosed = roll.isDeveloped
                        Button {
                            selected = roll
                            dismiss()
                        } label: {
                            HStack {
                                Label(roll.name, systemImage: "film.stack")
                                    .foregroundStyle(isClosed ? FlimTheme.textTertiary : FlimTheme.textPrimary)
                                if isClosed {
                                    Text("· developed")
                                        .flimFont(12)
                                        .foregroundStyle(FlimTheme.textTertiary)
                                }
                                Spacer()
                                if selected?.id == roll.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(FlimTheme.ink(accent))
                                }
                            }
                        }
                        .disabled(isClosed)
                        .listRowBackground(FlimTheme.sheetRow)
                    }

                    if destinations.isEmpty {
                        // Says what a roll is and offers one right here, instead of sending the
                        // person to another tab to find the button.
                        VStack(alignment: .leading, spacing: 12) {
                            Text(rolls.isEmpty
                                 ? "Start a roll and everyone's shots develop together."
                                 : "All your rolls have developed. Start a new one and everyone's shots develop together.")
                                .flimFont(13)
                                .foregroundStyle(FlimTheme.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                Haptics.tap()
                                onStartRoll()
                                dismiss()
                            } label: {
                                Label("Start a roll", systemImage: "plus")
                                    .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 18).padding(.vertical, 10)
                                    .frame(minHeight: 44)
                                    .background(accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 8)
                        .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Send to…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(AppInfo.is17 ? nil : .dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }.foregroundStyle(FlimTheme.textPrimary)
                }
            }
        }
        .presentationDetents([.medium])
        .flimSheetSurface()
    }
}

/// 1.7's zoom (Blend 1, 1d), working like the iOS Camera. Tapping 1× or 2× jumps between them.
/// Holding or dragging sideways on either opens the chips into a dial from 1× to 5×, with a light
/// tick at each step and a firmer one at each whole number; a pinch on the viewfinder opens it
/// too. Let go and it folds back into the chips after 1.5s, showing where you landed ("2.4×").
/// With the dial off in Appearance, the chips only tap, as in 1.6; pinch still works.
private struct DeskZoomDial: View {
    static let enabledKey = "zoomDialEnabled"

    let camera: CameraViewModel
    let presets: [CGFloat]
    let label: (CGFloat) -> String

    @AppStorage(DeskZoomDial.enabledKey) private var enabled = true
    @Environment(\.flimAccent) private var accent
    @State private var open = false
    @State private var dragStart: CGFloat?
    @State private var closeTask: Task<Void, Never>?
    /// Set by a chip tap, so the zoom change it causes doesn't open the dial.
    @State private var chipTapped = false
    @State private var lastStep = 10

    private let dialWidth: CGFloat = 230
    private var lo: CGFloat { 1 }
    private var hi: CGFloat { CameraViewModel.maxDisplayZoom }

    private var activePreset: CGFloat {
        presets.min(by: { abs($0 - camera.zoomFactor) < abs($1 - camera.zoomFactor) }) ?? 1
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if open {
                dial.transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
            } else {
                chips.transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.22), value: open)
        .onChange(of: camera.zoomFactor) { _, _ in
            // A pinch (or anything but a chip tap) opens the dial while it moves.
            guard enabled, !chipTapped, dragStart == nil else { chipTapped = false; return }
            open = true
            scheduleClose()
        }
    }

    private var chips: some View {
        HStack(spacing: 10) {
            ForEach(presets, id: \.self) { level in
                let active = level == activePreset
                Text(active ? label(camera.zoomFactor) : label(level))
                    .font(DeskType.data(12))
                    .foregroundStyle(active ? Color(white: 0.1) : .white)
                    .frame(minWidth: 38, minHeight: 38)
                    .padding(.horizontal, active && camera.zoomFactor != level ? 6 : 0)
                    .background(active ? accent : Color.black.opacity(0.45), in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        // Latched only when the tap will change the zoom: a tap on the chip
                        // already active changes nothing, and a latch left set swallowed the next
                        // real pinch instead of opening the dial (nightly review, 2026-11-10).
                        chipTapped = camera.zoomFactor != level
                        withAnimation(.snappy(duration: 0.2)) { camera.zoom(to: level) }
                        Haptics.tap()
                    }
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.3).onEnded { _ in
                        guard enabled else { return }
                        Haptics.tap()
                        open = true
                        scheduleClose()
                    })
                    .simultaneousGesture(enabled ? dialDrag : nil)
                    .accessibilityLabel("\(label(level)) zoom")
                    .accessibilityAddTraits(active ? [.isSelected] : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 0.5 : -0.5
            camera.zoom(to: min(hi, max(lo, camera.zoomFactor + step)))
        }
    }

    private var dial: some View {
        VStack(spacing: 8) {
            Text(String(format: "%.1f×", camera.zoomFactor))
                .font(DeskType.data(12))
                .foregroundStyle(Color(white: 0.1))
                .padding(.horizontal, 10)
                .frame(minHeight: 26)
                .background(accent, in: Capsule())
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    let steps = Int(((hi - lo) * 10).rounded())
                    ForEach(0...steps, id: \.self) { i in
                        let whole = i % 10 == 0
                        Rectangle()
                            .fill(Color.white.opacity(whole ? 0.95 : 0.55))
                            .frame(width: whole ? 1.5 : 1, height: whole ? 18 : 9)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(width: dialWidth, height: 20, alignment: .bottom)
                Rectangle()
                    .fill(accent)
                    .frame(width: 2, height: 26)
                    .offset(x: position(for: camera.zoomFactor) - 1)
            }
            HStack(spacing: 0) {
                ForEach(Int(lo)...Int(hi), id: \.self) { n in
                    Text("\(n)×")
                        .font(DeskType.data(10))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(width: dialWidth + dialWidth / CGFloat(Int(hi - lo) * 10))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
        .gesture(dialDrag)
        .accessibilityElement()
        .accessibilityLabel("Zoom")
        .accessibilityValue(String(format: "%.1f times", camera.zoomFactor))
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 0.5 : -0.5
            camera.zoom(to: min(hi, max(lo, camera.zoomFactor + step)))
        }
    }

    private func position(for zoom: CGFloat) -> CGFloat {
        (min(hi, max(lo, zoom)) - lo) / (hi - lo) * dialWidth
    }

    /// Sideways drag: the full dial's width covers 1× to 5×.
    private var dialDrag: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                if dragStart == nil {
                    dragStart = camera.zoomFactor
                    closeTask?.cancel()
                    open = true
                }
                let start = dragStart ?? camera.zoomFactor
                let next = min(hi, max(lo, start + value.translation.width / dialWidth * (hi - lo)))
                let step = Int((next * 10).rounded())
                if step != lastStep {
                    if step % 10 == 0 { Haptics.tap() } else { DeskZoomDial.selection.selectionChanged() }
                    lastStep = step
                }
                camera.zoom(to: CGFloat(step) / 10)
            }
            .onEnded { _ in
                dragStart = nil
                scheduleClose()
            }
    }

    private func scheduleClose() {
        closeTask?.cancel()
        closeTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, dragStart == nil else { return }
            open = false
        }
    }

    private static let selection = UISelectionFeedbackGenerator()
}

/// A warm light leak from the viewfinder's top left (Blend 1, 1a): on the preview only, never in
/// the photograph, which is captured from the camera, not this view.
struct DeskLightLeak: View {
    static let enabledKey = "cameraLightLeak"

    var body: some View {
        GeometryReader { proxy in
            RadialGradient(colors: [Color(red: 0.98, green: 0.74, blue: 0.36).opacity(0.32),
                                    Color(red: 0.85, green: 0.59, blue: 0.23).opacity(0.12),
                                    .clear],
                           center: .topLeading, startRadius: 0,
                           endRadius: max(proxy.size.width, proxy.size.height) * 0.6)
                .scaleEffect(x: 1.4, y: 1, anchor: .topLeading)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Where a shot's bytes go when they arrive, decided by who is signed in THEN against who pressed
/// the shutter. The same account uploads now, even if its session dropped and came back in
/// between (an expired token refreshed): that shot used to be set aside for a replay that only
/// ran at the next launch or sign-in (review 2026-11-17). Anyone else, or nobody, and it is kept
/// on disk for its own account's replay, never uploaded under another account's session.
enum CaptureDeliveryRoute {
    static func uploadsNow(capturedFor owner: UUID, signedIn current: UUID?) -> Bool {
        current == owner
    }
}

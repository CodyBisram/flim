import SwiftUI

@main
struct FlimApp: App {
    /// Observed here, at the root, so the accent reaches EVERYTHING: the auth and onboarding
    /// screens live above MainTabView, so injecting it there alone would have left every
    /// pre-sign-in surface stuck on the default amber.
    @AppStorage(FlimTheme.accentKey) private var accentColor = FlimAccent.amber.rawValue

    // Registered so APNs token callbacks are handled once Push Notifications is enabled.
    // Inert until RemotePush.register() is called, see RemotePush.swift.
    @UIApplicationDelegateAdaptor(FlimAppDelegate.self) private var appDelegate

    init() {
        // MetricKit crash/hang diagnostics, see CrashReporter for why this exists alongside
        // Xcode Organizer's automatic crash reports. Must be added on every launch, not just
        // the first, to receive payloads queued since the previous session.
        CrashReporter.shared.start()
        // A camera viewfinder build the last process never came back from (see CameraPreviewTrace).
        CameraPreviewTrace.reportUnfinished()

        // One-shot cache purge. Builds 255 through 261 could file the wrong photograph's
        // bytes under another post's cache keys (the feed's index-keyed URL bug), and a
        // poisoned entry is indistinguishable from an honest one afterwards, so every
        // affected device serves wrong images from cache until the whole thing is cleared
        // once. Keyed by flag, not build number, so it runs exactly once per device and
        // never again.
        let purgeFlag = "purgedPoisonedImageCache_2026_08_24"
        if !UserDefaults.standard.bool(forKey: purgeFlag) {
            DiskImageCache.purgeAll()
            UserDefaults.standard.set(true, forKey: purgeFlag)
        }
    }

    @State private var auth = AuthService()
    @State private var photos = PhotoService()
    @State private var rolls = RollService()
    @State private var notifications = NotificationService()
    @State private var feed = FeedService()
    @State private var tabSignals = TabSignals()
    @State private var network = NetworkMonitor()
    @State private var versionGate = VersionGateService()
    @State private var chapters = ChapterService()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.flimAccent, (FlimAccent(rawValue: accentColor) ?? .amber).color)
                .environment(auth)
                .environment(photos)
                .environment(rolls)
                .environment(notifications)
                .environment(feed)
                .environment(tabSignals)
                .environment(network)
                .environment(versionGate)
                .environment(chapters)
                #if FLIM_V2
                // FLIM Beta follows the chosen desk (Paper reads dark on light, status bar
                // included); the App Store app stays pinned dark.
                .modifier(V2DeskEnvironment())
                #elseif FLIM_17
                // 1.7 in FLIM Beta follows the chosen desk (Paper reads dark on light, status bar
                // and sheets included); the App Store app stays pinned dark.
                .modifier(DeskEnvironment())
                #else
                .preferredColorScheme(.dark)
                #endif
                // Text scales with the user's Dynamic Type setting, up to the ceiling declared in
                // FlimTypeScale. The ceiling exists because several surfaces here are
                // fixed-geometry (the camera's 38x38 control row, the story-style reveal, capsule
                // chips holding a roll name) and break rather than reflow past it. See FlimFont.
                .flimDynamicTypeCeiling()
                .onOpenURL { url in
                    // Personal invites are checked FIRST. They and roll invites are different
                    // things — one gets you into the app, the other into a roll — and they live
                    // on different paths so a link can never mean both.
                    // Widget taps. Checked before the invite routes because they are the links
                    // with no code in them at all, so they can be recognised outright rather than
                    // by failing to parse as something else. `parse(url:)` only answers for our
                    // own scheme, so an https invite link can never be caught here.
                    if let destination = PushDestination.parse(url: url) {
                        // Written down AND broadcast, for the same reason the invite routes are:
                        // a tap on a widget is usually a COLD launch, and on a cold launch
                        // MainTabView does not exist yet to hear the notification.
                        PendingPushDestination.store(destination)
                        NotificationCenter.default.post(name: .openPushDestination,
                                                        object: destination)
                    } else if let code = FlimApp.routePersonalInviteCode(from: url) {
                        // A personal invite means "get someone into the app", which a
                        // signed-in device has already happened for. Storing it anyway left it
                        // sitting in `PendingInvite` for whoever signs into this device NEXT, who
                        // would see a stranger's invite code prefilled and get attributed to it.
                        // Only the sign-in screen reads this, and only a signed-out device shows
                        // that screen, so there is nothing here for a signed-in tap to do.
                        //
                        // Decided on the SESSION, not the profile: on a cold launch the link
                        // lands before the profile does, so a signed-in device read as signed
                        // out and stored it anyway. Until launch knows, the code is held.
                        handlePersonalInvite(code)
                    } else if let code = FlimApp.routeInviteCode(from: url) {
                        // Written down AND broadcast: on a cold launch this fires before
                        // MainTabView exists, and a notification with no listener is just lost.
                        PendingRollInvite.store(code)
                        NotificationCenter.default.post(name: .openRollInvite, object: code)
                    } else {
                        Task { await auth.handle(url: url) }
                    }
                }
                // A personal invite that arrived before launch knew whether anyone is signed in.
                .onChange(of: auth.isLoading) { _, _ in
                    guard let held = heldPersonalInvite else { return }
                    handlePersonalInvite(held)
                }
        }
    }

    /// A personal invite link opened while launch is still deciding who is signed in, kept until
    /// it knows. In memory only: a launch that never resolves has no sign-in screen to fill.
    @State private var heldPersonalInvite: String?

    private func handlePersonalInvite(_ code: String) {
        switch FlimApp.personalInviteAction(isLoading: auth.isLoading, isAuthenticated: auth.isAuthenticated) {
        case .store:
            heldPersonalInvite = nil
            PendingInvite.store(code)
            NotificationCenter.default.post(name: .openPersonalInvite, object: code)
        case .hold:
            heldPersonalInvite = code
        case .ignore:
            heldPersonalInvite = nil
            // Said once, quietly, so the tap is not met with nothing at all.
            UndoCenter.shared.showInfo("You're already on \(AppInfo.appName). Invite links are for someone new.")
        }
    }

    /// What to do with a personal invite link, given what launch knows about the session.
    enum PersonalInviteAction: Equatable {
        /// Signed out: prefill the sign-in screen.
        case store
        /// Launch has not decided yet: keep it until it has.
        case hold
        /// Signed in (even offline, even before the profile arrives): nothing to fill.
        case ignore
    }

    /// Stores only when `!isLoading && !isAuthenticated`, the one state that shows sign-in.
    static func personalInviteAction(isLoading: Bool, isAuthenticated: Bool) -> PersonalInviteAction {
        if isLoading { return .hold }
        return isAuthenticated ? .ignore : .store
    }

    /// A PERSONAL invite code from a link, i.e. the code that gets someone into the app at all.
    ///
    /// Deliberately on `/i/`, not `/join/`. `/join/` already means "join this roll", and a roll
    /// invite is only meaningful to someone who is already a user; conflating them would send a
    /// brand new person to a roll they cannot see yet.
    ///
    /// Accepts the universal link (https://flim-app.com/i/CODE) and the custom scheme
    /// (com.lapse.app://i/CODE). Returns nil for anything else, including auth callbacks.
    static func routePersonalInviteCode(from url: URL) -> String? {
        // Hosts are case-insensitive, so a link typed as FLIM-APP.COM/i/CODE still routes. The
        // code itself is left exactly as it arrived.
        let host = url.host?.lowercased()
        let isUniversal = host == "flim-app.com" && url.pathComponents.dropFirst().first == "i"
        guard host == "i" || isUniversal else { return nil }
        let code = url.lastPathComponent
        guard !code.isEmpty, code != "/", code != "i" else { return nil }
        return code
    }

    /// Two invite URL shapes: the custom scheme (…//join/CODE) and the universal link
    /// (https://flim-app.com/join/CODE). Returns the invite code, or `nil` if `url` isn't a
    /// recognized invite link (e.g. an auth callback) or the invite link carries no real code.
    static func routeInviteCode(from url: URL) -> String? {
        let host = url.host?.lowercased()
        let isUniversalJoin = host == "flim-app.com" && url.pathComponents.dropFirst().first == "join"
        guard host == "join" || isUniversalJoin else { return nil }
        let code = url.lastPathComponent
        guard !code.isEmpty, code != "/", code != "join" else { return nil }
        return code
    }
}

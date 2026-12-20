import SwiftUI
import AVFoundation

/// Whether the post about to be pushed at `pushedPostId` should land with the comment composer
/// already focused, and what `focusCommentsPostId` becomes once that focus has been consumed.
///
/// Pure so the one-shot rule is structural rather than a claim in a comment: a stray keyboard
/// popping on a post you were only looking at (a feed card, a profile grid, an Activity row)
/// happened because the flag that armed the FIRST focus was never cleared, so SwiftUI re-evaluating
/// the same `navigationDestination` closure for a later, ordinary push of the SAME post re-armed it
/// too. Consuming this decision's `nextFocusPostId` (see `MainTabView`'s use, from
/// `PostDetailView`'s own consumed callback, not synchronously after the push) is what makes the
/// arm-and-clear atomic from the caller's point of view.
func focusCommentsDecision(currentFocusPostId: UUID?, pushedPostId: UUID) -> (shouldFocus: Bool, nextFocusPostId: UUID?) {
    let shouldFocus = currentFocusPostId == pushedPostId
    return (shouldFocus, shouldFocus ? nil : currentFocusPostId)
}

/// Whether a `reveal` push destination should push a fresh `RollDetailView` onto `rollsPath`, or
/// pop back to one that's already there.
///
/// Every `RollDetailView` instance shares the very same `$pendingRollPhoto` binding
/// (`RollsView.pendingPhotoIntent`, threaded down from `MainTabView`), and each one's own
/// `onChange` races to consume it by matching `rollId`. Appending a SECOND instance of the same
/// roll, which is what a plain `rollsPath.append(roll)` did on a second push for a roll already
/// open, means two instances both match, and whichever's `onChange` runs first nils the intent
/// out from under the other: a buried instance could win, leaving the visible, topmost one doing
/// nothing. Popping back to the existing instance instead means there is only ever one instance
/// of a given roll in the stack, so there is nothing left to race.
///
/// Pure over the ALREADY-PUSHED roll ids (`MainTabView.rollsPathIds`, kept in lockstep with
/// `rollsPath` itself, which a bare `NavigationPath` cannot be inspected to reconstruct) rather
/// than the stack directly, so the decision is tested without a live `NavigationPath`.
enum RollsPathAction: Equatable {
    /// Push a new instance; `rollId` was not already in the stack.
    case append
    /// Truncate back to just past the existing instance at `keepingFirst` entries, so it becomes
    /// the topmost view again, instead of appending a duplicate.
    case popTo(keepingFirst: Int)
}

func rollsPathAction(for rollId: UUID, pushedRollIds: [UUID]) -> RollsPathAction {
    guard let index = pushedRollIds.firstIndex(of: rollId) else { return .append }
    return .popTo(keepingFirst: index + 1)
}

/// Whether `maybeShowNotifPrimer` should present the soft primer again on this launch.
///
/// Not yet decided (most often a swipe-away, which is not a decision): may retry, but only up to
/// `maxPresentations` times ever, so an interrupted presentation can't turn into nagging on every
/// single launch.
///
/// Decided ("Turn on notifications" or "Not now" was tapped) is normally a permanent no. But
/// `decided == true` together with `osStatusIsUndetermined == true` proves iOS was demonstrably
/// NEVER asked on this install: had "Turn on" actually run `requestAuthorizationIfNeeded()`, iOS
/// would now report `.authorized` or `.denied`, never `.notDetermined`. That combination is
/// exactly what the old dismiss-driven bug left behind (every swipe-away used to be recorded as a
/// decision), plus anyone who tapped "Not now" and never got the real system prompt. That group
/// gets re-asked exactly once, tracked by `didRetryUnaskedPrimer` and wholly independent of
/// `maxPresentations`/`timesShown`, so the two mechanisms can't feed each other. `.authorized` and
/// `.denied` never re-present: iOS already has a real answer, and for `.denied` a second system
/// prompt is not even possible.
///
/// Pure so both rules are structural rather than a claim in a comment, the way `shouldTreatAsDeleted`
/// and `resolvedCaption` pin `FeedService`'s rules.
func shouldPresentNotifPrimer(
    decided: Bool,
    timesShown: Int,
    osStatusIsUndetermined: Bool,
    didRetryUnaskedPrimer: Bool,
    maxPresentations: Int = 3
) -> Bool {
    if !decided {
        return timesShown < maxPresentations
    }
    return osStatusIsUndetermined && !didRetryUnaskedPrimer
}

/// Whether the camera's first-run coach is out of the notification primer's way.
///
/// The primer waits for the coach's "Got it" so a new person meets one ask at a time: the camera
/// permission, then the coach, then notifications. But the coach only draws over a working
/// camera; with access denied or restricted the camera shows its "grant access" state instead
/// and the coach never appears, so "Got it" can never be tapped and, before this, such an account
/// was never asked about notifications at all (nightly review, 2026-10). A refused camera counts
/// as the coach being done. `.notDetermined` does not: on a fresh install the camera's own ask
/// is still coming, and the primer must not land on top of it.
func cameraCoachIsSettled(hasSeenCoach: Bool, cameraStatus: AVAuthorizationStatus) -> Bool {
    if hasSeenCoach { return true }
    switch cameraStatus {
    case .denied, .restricted: return true
    default: return false
    }
}

extension Notification.Name {
    /// Posted by `CameraViewModel.start()` when the camera's own permission ask is answered with
    /// a refusal, so `MainTabView` can ask about notifications without waiting for a coach that
    /// will never appear. Only on the answer itself, never on a later visit to a denied camera.
    static let cameraAccessRefused = Notification.Name("cameraAccessRefused")
}

/// The four tab symbols, by base name. The tab bar draws the selected tab's symbol filled on
/// its own, so a name that already ends in `.fill`, or one with no fill variant at all (the
/// Camera tab's old `camera.aperture`), reads heavier or thinner than its neighbours.
/// `TabSymbolTests` checks each one resolves on the running system.
enum MainTabSymbol {
    static let camera = "camera"
    static let darkroom = "photo.stack"
    static let rolls = "film.stack"
    /// People, not a place: the Feed is your friends' photographs. `rectangle.stack` would make
    /// three stacks in a row of four.
    static let feed = "person.2"

    static let all = [camera, darkroom, rolls, feed]
}

struct MainTabView: View {
    @Environment(\.flimAccent) private var accent
    @State private var selected = 0
    /// Per-tab counter, bumped when you re-tap the tab you're already on, so that tab scrolls to top.
    @State private var scrollSignal: [Int: Int] = [:]
    /// Bumped to open the sort deck from a widget tap. See `DarkroomView.openSortDeckSignal`.
    @State private var sortDeckSignal = 0
    /// A frame a widget tap asked for, handed to the Darkroom to open in its pager.
    @State private var openPhotoId: UUID?
    @AppStorage("hasOnboarded") private var hasOnboarded = false
    /// 1.7: the one-time "what moved" card has been shown (DeskUpdateCard).
    @AppStorage(DeskUpdateCard.seenKey) private var deskUpdateCardSeen = false
    /// The camera's first-run coach, written by its "Got it" (`CameraView.coachOverlay`). Read
    /// here only to time the notification primer after it; see `maybeShowNotifPrimer`.
    @AppStorage("hasSeenCameraCoach") private var hasSeenCameraCoach = false
    @AppStorage("accentColor") private var accentColor = "amber"   // re-tints on change
    private var observedAccent: Color { (FlimAccent(rawValue: accentColor) ?? .amber).color }
    /// True only once the person has genuinely decided (tapped "Turn on notifications" or "Not
    /// now"), never merely because the sheet was shown. A swipe-away leaves this false, see
    /// `shouldPresentNotifPrimer` and the `.sheet` below.
    @AppStorage("didShowNotifPrimer") private var didDecideNotifPrimer = false
    /// How many times the primer has been presented (shown, not necessarily decided), across all
    /// launches. Caps retries after a swipe-away so an undecided primer can't nag forever.
    @AppStorage("notifPrimerPresentationCount") private var notifPrimerPresentationCount = 0
    /// Whether the one-time "decided, but iOS was never actually asked" recovery presentation has
    /// already happened. Separate from `notifPrimerPresentationCount` on purpose: the two caps
    /// must never be able to feed each other, see `shouldPresentNotifPrimer`.
    @AppStorage("didRetryUnaskedNotifPrimer") private var didRetryUnaskedNotifPrimer = false
    @State private var showNotifPrimer = false
    @State private var inviteCode: String?
    @Environment(NotificationService.self) private var notifications
    @Environment(NetworkMonitor.self) private var network
    @Environment(AuthService.self) private var auth
    @Environment(RollService.self) private var rolls
    @Environment(FeedService.self) private var feed
    @Environment(TabSignals.self) private var signals
    /// Hoisted out of the TabView builder, which cannot type-check a ternary in a `.badge`.
    private var rollsBadge: String? { signals.rollsHaveUnwatched ? "•" : nil }
    private var feedBadge: String? { signals.feedHasUnread ? "•" : nil }
    @Environment(ChapterService.self) private var chapters
    /// Owned here (not in RollsView) so a `reveal` push destination, and `-openRollId` in DEBUG,
    /// can push straight into a roll's detail without the Rolls tab needing to already be open.
    /// Typed, not a bare `NavigationPath`: the Rolls stack only ever holds `Roll` values (the one
    /// `navigationDestination(for: Roll.self)` in RollsView), and a typed path can be READ. The
    /// old shadow array `rollsPathIds` was kept in step only by the programmatic pushes here;
    /// RollsView's own `NavigationLink(value:)` pushes and every Back bypassed it, so after one
    /// tap-then-back a push for that roll found its id "already in the stack" and pushed nothing
    /// (nightly review, 2026-09-06). Now the stack is its own record.
    @State private var rollsPath: [Roll] = []
    private var rollsPathIds: [UUID] { rollsPath.map(\.id) }
    /// A roll-photo push's intent (a specific photo, and whether to open its comment thread),
    /// handed alongside `rollsPath.append` so `RollDetailView` can open it once it's safe to. See
    /// `RollPhotoIntent`'s own doc for why this is id-keyed rather than positional.
    @State private var pendingRollPhoto: RollPhotoIntent?
    /// Owned here (not in FeedView) so `profile` and `post` push destinations can push straight
    /// into a page or a post without the Feed tab needing to already be open.
    @State private var feedPath = NavigationPath()
    /// Bumped by every notification route that lands on the Feed tab. 1.7 pushes Activity with
    /// `navigationDestination(isPresented:)`, outside `feedPath`, so resetting or appending to the
    /// path alone left a route stuck under Activity (nightly review, 2026-11-10); FeedView closes
    /// Activity on each bump.
    @State private var feedRouteSignal = 0
    /// Your avatar for 1.7's You tab, paired with the path it was signed for.
    @State private var myAvatar: SignedPath?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if FLIM_V2
    /// FLIM Beta: a route to a print or a page covers v2's frame instead of pushing onto Friends.
    @State private var v2Route: V2Route?
    #endif
    /// Set alongside a `.post` push destination's `feedPath.append`, so a "someone commented"
    /// notification can land the comment composer already focused. Not part of `feedPath` itself:
    /// a `NavigationPath` element only carries what makes it Hashable, and a focus flag isn't part
    /// of a post's identity.
    ///
    /// Cleared, not just read, by `PostDetailView`'s `onCommentsFocusConsumed` callback once that
    /// post has actually set focus, via `focusCommentsDecision` above. The `navigationDestination`
    /// closure below is re-evaluated by SwiftUI every time a `FeedItem` for ANY post is pushed
    /// (including this same one again later, through an ordinary route like a feed card or a
    /// profile grid), so leaving this set after the first, intended focus would re-arm the
    /// keyboard on every later, unrelated visit to the same post.
    @State private var focusCommentsPostId: UUID?
    /// The sheet of Spotlight weeks, opened over the Feed tab by the push that tells someone
    /// their frame was chosen. Hosted here, not in FeedView, so a cold-launch tap opens it
    /// whether or not the Feed tab has been built yet.
    @State private var spotlightSheet: SpotlightSheetRoute?
    /// Was DEBUG-only (it only backed `-seedRoll`/`-openPhotoFullscreen`); now also needed
    /// unconditionally for the camera-roll auto-save sweep kicked off below.
    @Environment(PhotoService.self) private var photos
    #if DEBUG
    /// Drives `-openPhotoFullscreen`: presents the same full-screen viewer used from the
    /// darkroom/roll grids, without needing a tap to get there.
    @State private var debugFullscreenPhoto: Photo?
    #endif

    /// Selection binding that adds a haptic on tab change and a scroll-to-top on re-tap.
    private var selection: Binding<Int> {
        Binding(
            get: { selected },
            set: { newValue in
                if newValue == selected {
                    // 1.7: a tap on the tab you're in goes back to its first screen (owner,
                    // 2026-11-18: You from deep in Friends returns to your page); on that
                    // first screen it scrolls to the top, as before.
                    if !(AppInfo.is17 && DeskStackRegistry.popToRoot(tab: newValue)) {
                        scrollSignal[newValue, default: 0] += 1
                    }
                } else {
                    Haptics.tap()
                }
                selected = newValue
            }
        )
    }

    /// The four tabs. FLIM Beta replaces them with v2's places (`v2Places`); the screens inside,
    /// and every route below that picks a tab, are the same in both.
    private var tabs: some View {
        // Base symbol names only (`MainTabSymbol`): the tab bar fills the selected tab itself.
        TabView(selection: selection) {
            Tab("Camera", systemImage: MainTabSymbol.camera, value: 0) {
                CameraView()
            }
            Tab("Darkroom", systemImage: MainTabSymbol.darkroom, value: 1) {
                darkroomStack
            }
            Tab("Rolls", systemImage: MainTabSymbol.rolls, value: 2) {
                rollsStack
                // A dot, not a number: a developed roll whose reveal has not been watched here.
                .badge(rollsBadge)
            }
            Tab("Feed", systemImage: MainTabSymbol.feed, value: 3) {
                feedStack
                // Unread posts in the feed, or unread activity.
                .badge(feedBadge)
            }

        }
    }

    private var darkroomStack: some View {
        NavigationStack {
            DarkroomView(scrollToTop: scrollSignal[1, default: 0],
                         openSortDeckSignal: sortDeckSignal,
                         openPhotoId: $openPhotoId)
                .deskStackBarRoom(tab: DeskTabBar.darkroom)
        }
    }

    private var rollsStack: some View {
        // A real path (not a plain stack) so a `reveal` push destination, and `-openRollId`
        // in DEBUG, can push a roll's detail programmatically. RollsView declares its own
        // `.navigationDestination(for: Roll.self)`, which this path pushes onto.
        NavigationStack(path: $rollsPath) {
            RollsView(scrollToTop: scrollSignal[2, default: 0], pendingPhotoIntent: $pendingRollPhoto)
                .deskStackBarRoom(tab: DeskTabBar.rolls)
        }
    }

    private var feedStack: some View {
        // Both destinations are declared INSIDE the stack, on its content, not on the
        // NavigationStack itself. Hung on the stack they are outside the navigation
        // hierarchy, so a value appended to `feedPath` has no destination visible from
        // where it is pushed: SwiftUI logs "no matching navigationDestination
        // declaration" and renders its own yellow placeholder, which is a pushed screen
        // that is blank apart from a back button. That is what tapping a reaction
        // notification did. The Rolls tab never had the bug because RollsView declares
        // its own destination inside itself.
        NavigationStack(path: $feedPath) {
            FeedView(scrollToTop: scrollSignal[3, default: 0], routeArrived: feedRouteSignal,
                     isFrontmost: selected == 3)
                .navigationDestination(for: ProfileRoute.self) { UserPageView(userId: $0.id, openInvite: $0.openInvite) }
                .navigationDestination(for: FeedItem.self) { item in
                    let decision = focusCommentsDecision(currentFocusPostId: focusCommentsPostId, pushedPostId: item.id)
                    PostDetailView(
                        item: item,
                        focusCommentsOnAppear: decision.shouldFocus,
                        onCommentsFocusConsumed: { focusCommentsPostId = decision.nextFocusPostId }
                    )
                }
                .deskStackBarRoom(tab: DeskTabBar.feed)
        }
    }

    /// 1.7's five tabs (the Blend board, 1c): the same four stacks plus You, under `DeskTabBar`
    /// instead of the system's tab bar. The system bar is hidden on every tab's root and on every
    /// screen pushed onto it (`deskTabRoot`), so pushed screens keep the desk's bar as 1.6's did.
    @ViewBuilder
    private var deskTabs: some View {
        #if DEBUG
        if let size = DeskDebugFrame.size {
            // `-deskFrame 890x626`: the app drawn at another display's size, scaled to fit, so the
            // Duo's open display can be built and screenshotted on a simulator that can't unfold.
            GeometryReader { screen in
                // `-deskFrameFit W` fits the frame into a narrower width than the window (the Duo
                // simulator's closed display draws its own strip over the trailing ~85pt).
                let fitWidth = DeskDebugFrame.fitWidth ?? screen.size.width
                let scale = min(fitWidth / size.width, screen.size.height / size.height)
                deskTabsBody
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 24))
                    .scaleEffect(scale)
                    .frame(width: fitWidth, height: screen.size.height)
                    .frame(width: screen.size.width, height: screen.size.height, alignment: .leading)
            }
            .background(Color.black.ignoresSafeArea())
        } else {
            deskTabsBody
        }
        #else
        deskTabsBody
        #endif
    }

    private var deskTabsBody: some View {
        GeometryReader { proxy in
            #if DEBUG
            // `-deskRegular` with `-deskFrame`: the open Duo held upright is taller than wide, so
            // only its regular width makes it `.open`, which a simulator frame can't fake.
            let sizeClass = DeskDebugFrame.regular ? .regular : horizontalSizeClass
            #else
            let sizeClass = horizontalSizeClass
            #endif
            let layout = DeskLayout.resolve(horizontalSizeClass: sizeClass, proxy: proxy)
            // One TabView in one place whatever the layout, so folding or unfolding the Duo never
            // rebuilds the tabs and loses where you were. On the Duo's open display the bar stands
            // up as a rail on the leading edge (Blend 2, part 6): beside, not over, so the tabs get
            // the narrower frame outright and nothing lays out under it. On the phone and the
            // Duo's outer display it floats over the tabs, and each tab reserves its height
            // (`deskTabRoot`), because a TabView does not pass an inset set on it down into its tabs.
            HStack(spacing: 0) {
                if layout.usesRail {
                    deskBar(layout).padding(.leading, DeskTabBar.railGap)
                }
                deskTabView(layout)
            }
            .overlay(alignment: .bottom) {
                if !layout.usesRail, !DeskChrome.shared.hidesBar {
                    deskBar(layout)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.25), value: DeskChrome.shared.hidesBar)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                DeskChrome.shared.keyboardUp = true
                EventTrail.shared.log("keyboard up")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                DeskChrome.shared.keyboardUp = false
                EventTrail.shared.log("keyboard down")
            }
            .background(DeskGround())
            .environment(\.deskLayout, layout)
        }
        .task(id: auth.currentUser?.avatarPath) {
            guard let path = auth.currentUser?.avatarPath else { myAvatar = nil; return }
            myAvatar = await SignedPath.sign(path) { await feed.signedURL(for: $0) }
        }
    }

    private func deskTabView(_ layout: DeskLayout) -> some View {
        TabView(selection: selection) {
            Tab("Camera", systemImage: MainTabSymbol.camera, value: 0) {
                // The bright accent: the camera is black whatever the desk.
                CameraView().deskTabRoot(layout).tint(observedAccent)
            }
            // The four stacks keep the bar's room on their navigation controller instead
            // (`deskStackBarRoom`), so screens pushed onto them get it too.
            Tab("Darkroom", systemImage: MainTabSymbol.darkroom, value: 1) {
                darkroomStack.deskTabRoot(layout, stack: true)
            }
            Tab("Rolls", systemImage: MainTabSymbol.rolls, value: 2) {
                rollsStack.deskTabRoot(layout, stack: true)
            }
            Tab("Feed", systemImage: MainTabSymbol.feed, value: 3) {
                feedStack.deskTabRoot(layout, stack: true)
            }
            Tab("You", systemImage: "person.crop.circle", value: DeskTabBar.you) {
                youStack.deskTabRoot(layout, stack: true)
            }
        }
    }

    private func deskBar(_ layout: DeskLayout) -> some View {
        DeskTabBar(selection: selection,
                   rollsDot: signals.rollsHaveUnwatched,
                   feedDot: signals.feedHasUnread,
                   youDot: feed.unseenBadgeCount > 0,
                   avatarURL: myAvatar?.url,
                   avatarKey: myAvatar?.path,
                   initial: String((auth.currentUser?.username ?? "?").prefix(1)).uppercased(),
                   vertical: layout.usesRail)
    }

    /// Your own page, as its own tab (1.7). Pages and posts it opens push onto this stack.
    private var youStack: some View {
        NavigationStack {
            Group {
                if let uid = auth.currentUser?.id {
                    UserPageView(userId: uid)
                } else {
                    DeskGround()
                }
            }
            .deskStackBarRoom(tab: DeskTabBar.you)
        }
    }

    #if FLIM_V2
    /// FLIM Beta's places (`V2Home`): Darkroom, Personal and Friends side by side, driving the same
    /// `selected` the tab bar does. The Darkroom and Friends stacks stay here because the routes
    /// below push onto them. Rolls, the one tab that is not a place, open over the camera as a
    /// sheet, and any route that picks the Rolls tab opens them the same way.
    private var v2Places: some View {
        V2Home(
            selection: selection,
            route: $v2Route,
            rollsHaveUnwatched: signals.rollsHaveUnwatched,
            onReselect: { selection.wrappedValue = $0.tab },
            openRolls: { selection.wrappedValue = V2Place.rollsTab },
            darkroom: {
                NavigationStack {
                    V2DarkroomPlace(openSortDeckSignal: sortDeckSignal,
                                    openPhotoId: $openPhotoId,
                                    goToCamera: { selection.wrappedValue = V2Place.personal.tab },
                                    openRolls: { selection.wrappedValue = V2Place.rollsTab })
                }
            },
            friends: {
                // Destinations inside the stack, on its content, as `feedStack` explains.
                NavigationStack {
                    V2FriendsPlace(scrollToTop: scrollSignal[3, default: 0],
                                   isFrontmost: selected == 3 && v2Route == nil,
                                   openProfile: { v2Route = .page($0) })
                }
            }
        )
        // Over the places, with Back. Back to Personal only if Rolls were still chosen: a route
        // that moved on to another place closes the shelf too, and must not be sent back to the
        // camera by it. The path is the Rolls tab's, so routes that push a roll still land.
        .fullScreenCover(isPresented: Binding(get: { selected == V2Place.rollsTab },
                                              set: { if !$0, selected == V2Place.rollsTab { selected = V2Place.personal.tab } })) {
            NavigationStack(path: $rollsPath) {
                V2RollsView(pendingPhotoIntent: $pendingRollPhoto,
                            push: { rollsPath.append($0) },
                            close: { selected = V2Place.personal.tab })
            }
            // Presented from outside v2's frame, so it takes the desk and stamp itself.
            .modifier(V2DeskEnvironment())
            .undoCapsuleHost()
            #if DEBUG
            .modifier(V2DemoFrame())
            #endif
                // The join sheet a roll invite opens, hosted here while Rolls are up: one
                // presenter cannot show a second sheet over its own.
                .fullScreenCover(isPresented: Binding(get: { inviteCode != nil }, set: { if !$0 { inviteCode = nil } })) {
                    V2NewRollView(joinCode: inviteCode ?? "") { joined in
                        inviteCode = nil
                        if let joined { rollsPath = [joined] }
                    }
                    .modifier(V2DeskEnvironment())
                }
        }
    }
    #endif

    /// Whether the roll-invite sheet hangs on this view. In FLIM Beta it hangs on the Rolls sheet
    /// instead (`v2Places`).
    private var hostsInviteSheet: Bool {
        #if FLIM_V2
        false
        #else
        true
        #endif
    }

    @ViewBuilder
    private var places: some View {
        #if FLIM_V2
        v2Places
        #else
        if AppInfo.is17 { deskTabs } else { tabs }
        #endif
    }

    var body: some View {
        places
        // Which tab the diagnostics say you were on (AppContext, EventTrail).
        .onChange(of: selected, initial: true) { _, tab in
            AppContext.selectedTab = tab
            EventTrail.shared.log("tab \(AppContext.tabName(tab))")
        }
        // Tint via the OBSERVED accentColor (not the static accent) so the tab bar
        // re-tints the moment the user picks a new accent, the static read never invalidates
        // this view, which left the old color until a relaunch.
        // 1.7: through `ink`, so what takes the tint without a colour of its own (the system
        // "Back" in a navigation bar, toggles, plain buttons) reads on Paper. Slate and 1.6 keep
        // the bright accent; the camera tab, black on either desk, sets it back (deskTabView).
        .tint(FlimTheme.ink(observedAccent))
        // The tab bar stays whole while a list scrolls. iOS 26's minimize-on-scroll (the four
        // tabs folding into one) was tried on build 421 and rejected by the owner the same day:
        // do not add `.tabBarMinimizeBehavior` back. (No `.id()` on the TabView either, see
        // `flim_accent_environment`.)
        // The environment accent is injected at the app root (see FlimApp), so it covers the
        // auth screens too. Nothing extra is needed here.
        .overlay(alignment: .top) {
            // FLIM Beta says it in its own top row (V2TopRow).
            // 1.7's Feed says it in its own banner under the title (DeskOfflineBanner).
            if !AppInfo.isV2, !network.isConnected, !(AppInfo.is17 && selected == 3) {
                FlimToast("No connection", kind: .info, symbol: "wifi.slash")
                    .padding(.top, 8)
                    // It sits over the camera's self timer and roll picker; it only informs,
                    // so taps pass through to them.
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: network.isConnected)
        // The app-wide undo capsule, above the tab bar. Screens presented OVER this
        // (the photo pager's fullScreenCover) host their own copy; see `UndoCapsuleHost`.
        .undoCapsuleHost()
        // 1.7's update card, once, for an account that was already here (Blend 1, 5b). Always
        // Opens on the desk already set (Slate unless someone picked otherwise, `Desk.fallback`)
        // and turns as a desk is picked on it; the card applies the desk itself.
        .fullScreenCover(isPresented: Binding(get: { AppInfo.is17 && hasOnboarded && !deskUpdateCardSeen }, set: { _ in })) {
            DeskUpdateCard {
                deskUpdateCardSeen = true
                maybeShowNotifPrimer()
            }
        }
        .fullScreenCover(isPresented: Binding(get: { !hasOnboarded }, set: { _ in })) {
            #if FLIM_V2
            V2Onboarding()
                .modifier(V2DeskEnvironment())
            #else
            OnboardingView()
            #endif
        }
        #if DEBUG
        // `-openPhotoFullscreen`, the same unified viewer the darkroom/roll grids use.
        .fullScreenCover(item: $debugFullscreenPhoto) { photo in
            PhotoPagerView(photos: [photo], signedURLs: [:])
        }
        #endif
        // No `onDismiss` here on purpose: a swipe-away must not count as a decision. Only the
        // sheet's own buttons report a decision, via `onDecision`, see `NotificationPrimerSheet`.
        .sheet(isPresented: $showNotifPrimer) {
            #if FLIM_V2
            V2NotificationPrimerSheet(onDecision: { didDecideNotifPrimer = true })
                .modifier(V2DeskEnvironment())
            #else
            if AppInfo.is17 {
                DeskNotificationPrimer(onDecision: { didDecideNotifPrimer = true })
                    .flimSheetSurface()
            } else {
                NotificationPrimerSheet(onDecision: { didDecideNotifPrimer = true })
            }
            #endif
        }
        .sheet(isPresented: Binding(get: { hostsInviteSheet && inviteCode != nil }, set: { if !$0 { inviteCode = nil } })) {
            JoinRollView(initialCode: inviteCode ?? "")
        }
        .sheet(item: $spotlightSheet) { route in
            #if FLIM_V2
            V2SpotlightView { spotlightSheet = nil }
                .modifier(V2DeskEnvironment())
            #else
            SpotlightWeeksSheet(focusWeek: route.focusWeek)
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .openRollInvite)) { note in
            selected = 2   // Rolls tab
            inviteCode = note.object as? String
            // This view was alive to catch it, so the written copy is redundant. Leaving it would
            // re-open the join sheet on the next launch, for a roll already joined.
            PendingRollInvite.clear()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openDarkroom)) { _ in
            selected = 1
        }
        .modifier(FollowBackListener())
        .onReceive(NotificationCenter.default.publisher(for: .openCamera)) { _ in
            selected = 0
        }
        .onReceive(NotificationCenter.default.publisher(for: .openPushDestination)) { note in
            if let destination = note.object as? PushDestination {
                route(to: destination)
            }
            // This view was alive to catch it, so the written copy is redundant, matching
            // `.openRollInvite` just above. Leaving it would route the same tap again on the next
            // cold launch.
            PendingPushDestination.clear()
        }
        // A tap whose content could not be fetched for want of a connection waits in
        // `PendingPushDestination` (see `PushLookupOutcome.hold`); this gives it its second
        // chances. While this view is alive, anything on disk is such a tap: a live one is
        // cleared the moment it is routed, just above.
        .modifier(HeldTapRetry(retry: routeHeldDestination))
        // The rating prompt's tenth-post and fifth-reaction moments wait here until the host is
        // clear: off the camera, nothing presented, still for a second. See `ReviewPrompt`.
        .modifier(ReviewPromptHost(isCameraFrontmost: { selected == 0 }))
        // Show the soft primer once, after onboarding, with context, instead of a cold
        // system prompt on first launch (which gets denied far more often).
        .onChange(of: hasOnboarded) { _, done in if done { maybeShowNotifPrimer() } }
        // A new person's first ask after the camera's own is the coach; the primer follows its
        // "Got it" rather than landing on top of it a second after the camera alert.
        .onChange(of: hasSeenCameraCoach) { _, seen in if seen { maybeShowNotifPrimer() } }
        // ...unless the camera was refused, which means there is no coach to wait for. Later
        // launches find the refusal in `maybeShowNotifPrimer` itself.
        .modifier(CameraRefusalListener(action: maybeShowNotifPrimer))
        .onAppear {
            // This view only exists once there's an authenticated, fully-resolved session (see
            // ContentView), so this is "reached the main UI", not process start. Firing here
            // (rather than in FlimApp's init) is the whole point: init runs before sign-in.
            Activation.log(.firstLaunch)
            Usage.log(.appOpen)
            Usage.reportClientVersion()
            Task { if let uid = auth.currentUser?.id { await signals.refresh(feed: feed, rolls: rolls, userId: uid, lastActivitySeen: ActivitySeenMark.value(userId: uid)) } }
            // Once per launch, not on every feed reload: this ratchets twelve predicates
            // server-side, and badges are not time critical. This is also the only reliable path
            // that lights the tab dot for a badge earned since the last launch, see
            // `FeedService.refreshOwnBadges`.
            Task { await feed.refreshOwnBadges() }
            // Same once-per-launch slot, same reasoning: the widget's answer changes when a frame
            // is shot or reacted to, neither of which is urgent enough to re-derive more often.
            WidgetSync.refresh()
            // Cold launch: ContentView's own `scenePhase == .active` handler covers every
            // foreground AFTER this, but scenePhase already reads `.active` by the time that
            // view's `onChange` first attaches, so it never fires for the launch that got us
            // here. This `onAppear` is that missing first call; the sweep's single-flight guard
            // makes the ContentView foreground handler firing again right after harmless.
            if let uid = auth.currentUser?.id {
                Task { await CameraRollAutoSave.shared.sweep(userId: uid, photoService: photos) }
            }
            // A roll link that opened the app from cold arrives before this view exists, so the
            // notification finds nobody. The code is on disk; collect it here.
            if let held = PendingRollInvite.take() {
                selected = 2
                inviteCode = held
            }
            // A notification tap that arrived before this view existed (cold start), or before
            // anyone was signed in, left its destination on disk rather than losing it. See
            // `PendingPushDestination` and `.openPushDestination` above.
            if let pending = PendingPushDestination.take() {
                route(to: pending)
            }
            maybeShowNotifPrimer()
            DiskImageCache.trim()   // keep the on-disk image cache bounded
            Activation.flushPending()   // firsts that failed to send last time

            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            // Deterministic Simulator verification (no camera in the sim):
            //   -seedDemo : jump to the Darkroom, which auto-seeds personal photos.
            //   -seedRoll : jump to Rolls and seed the first roll (for cover thumbnails).
            //   -seedChapters : jump to own profile with a fixture Chapters shelf + recap, built
            //                   from the same demo images `-seedDemo` uploads, before
            //                   `profile_chapters`/`chapter_photos` exist server-side.
            if args.contains("-seedDemo") { selected = 1 }
            if args.contains("-tabFeed") { selected = 3 }   // jump to Feed for screenshots
            if args.contains("-tabDarkroom") { selected = 1 }
            if args.contains("-tabRolls") { selected = 2 }
            if AppInfo.is17, args.contains("-tabYou") { selected = DeskTabBar.you }
            #if FLIM_V2
            // `-v2RoutePost`: the route a comment push takes, onto the first fixture post.
            if args.contains("-v2RoutePost"), let first = feed.feed.first {
                selected = 3
                v2Route = .print(first, onBack: true)
            }
            #endif
            if args.contains("-seedRoll") {
                selected = 2
                // `-seedRollCount <n>` : seed n developed photos instead of the default 6, for
                // reproducing the roll-pagination cap (fetchRollPhotos pages at 100) rather than
                // just populating a cover thumbnail.
                // `-seedRollOpen`      : push straight into the seeded roll once seeding lands.
                let seedCount = Self.launchArgValue("-seedRollCount", in: args).flatMap(Int.init) ?? 6
                Task {
                    guard let uid = auth.currentUser?.id else { return }
                    try? await rolls.fetchRolls(for: uid)
                    if let first = rolls.rolls.first {
                        await photos.seedDemoPhotos(userId: uid, rollId: first.id, count: seedCount)
                        try? await rolls.fetchRolls(for: uid)   // refresh coverPaths
                        if args.contains("-seedRollOpen"),
                           let updated = rolls.rolls.first(where: { $0.id == first.id }) {
                            rollsPath.append(updated)
                        }
                    }
                }
            }
            if args.contains("-seedChapters") {
                selected = 3
                Task {
                    guard let uid = auth.currentUser?.id else { return }
                    if photos.loadedPhotos.isEmpty { await photos.seedDemoPhotos(userId: uid) }
                    chapters.installDemoFixture(profileId: uid, from: photos.loadedPhotos)
                    feedPath.append(ProfileRoute(id: uid))
                }
            }
            //   -openRollId <uuid>          : push straight into that roll's detail.
            //   -openPhotoFullscreen <uuid> : present the full-screen viewer for that photo.
            // Both are for screenshotting screens the sim can't tap into; a roll/photo the
            // account can't see is a graceful no-op, not a crash.
            if let rollIdArg = Self.launchArgValue("-openRollId", in: args),
               let rollId = UUID(uuidString: rollIdArg) {
                selected = 2
                Task {
                    guard let uid = auth.currentUser?.id else { return }
                    try? await rolls.fetchRolls(for: uid)
                    if let roll = rolls.rolls.first(where: { $0.id == rollId }) {
                        rollsPath.append(roll)
                    }
                }
            }
            //   -openRollPhoto <rollId> <photoId> [comments] : exercises the roll-photo comment
            //   push end to end without a real APNs payload. `comments` is a literal, optional
            //   third argument; its absence matches a reaction push, its presence a comment or
            //   mention push. Mirrors `-openRollId` above, plus the photo intent `route(to:)`'s
            //   own `.reveal` case sets from a real push.
            if let rollPhotoIdx = args.firstIndex(of: "-openRollPhoto"),
               args.indices.contains(rollPhotoIdx + 2),
               let debugRollId = UUID(uuidString: args[rollPhotoIdx + 1]),
               let debugPhotoId = UUID(uuidString: args[rollPhotoIdx + 2]) {
                let debugComments = args.indices.contains(rollPhotoIdx + 3) && args[rollPhotoIdx + 3] == "comments"
                selected = 2
                Task {
                    guard let uid = auth.currentUser?.id else { return }
                    try? await rolls.fetchRolls(for: uid)
                    guard let roll = rolls.rolls.first(where: { $0.id == debugRollId }) else { return }
                    pendingRollPhoto = RollPhotoIntent(rollId: debugRollId, photoId: debugPhotoId, comments: debugComments)
                    rollsPath.append(roll)
                }
            }
            //   -openDevelopedRoll : push into the first DEVELOPED roll the account can see,
            //                        clearing its `rollRevealSeen.<id>` first so the reveal
            //                        replays from the cover.
            //
            // `-openRollId` above is the older way in, and it has a practical flaw: it needs a
            // roll UUID, and there is no sanctioned way to read one from a simulator (no tap
            // automation in this repo, and the local stores are account data). Two separate
            // verification passes stalled on exactly that, unable to reach the one screen they
            // were sent to look at. This asks the account for an eligible roll instead of
            // requiring the caller to already know one.
            //
            // Clearing the seen flag is the point, not a side effect: the reveal is one-shot
            // per roll, so without it the second run of any check lands on the roll's grid.
            // DEBUG-only, like everything in this block, so it cannot burn a real reader's
            // one-shot flag.
            if args.contains("-openDevelopedRoll") {
                selected = 2
                Task {
                    guard let uid = auth.currentUser?.id else { return }
                    try? await rolls.fetchRolls(for: uid)
                    guard let roll = rolls.rolls.first(where: { $0.isDeveloped }) else { return }
                    UserDefaults.standard.removeObject(forKey: "rollRevealSeen.\(roll.id.uuidString)")
                    rollsPath.append(roll)
                }
            }
            if let photoIdArg = Self.launchArgValue("-openPhotoFullscreen", in: args),
               let photoId = UUID(uuidString: photoIdArg) {
                Task {
                    debugFullscreenPhoto = await photos.fetchPhoto(id: photoId)
                }
            }
            #endif
        }
    }

    #if DEBUG
    /// Reads the value following a `-flag value` launch argument pair (Xcode scheme launch
    /// arguments come through as separate elements of `ProcessInfo.arguments`).
    private static func launchArgValue(_ flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }
    #endif

    /// Opens the sheet of Spotlight weeks from a push, only when nothing is presented. A push
    /// never dismisses what the person is doing (a half-typed caption, a comment draft, a
    /// pager): with anything up, the Feed tab is selected underneath (the caller already did)
    /// and the sheet stays closed, since the strip, the Activity row and the past-weeks sheet
    /// all still reach the week. Setting the state under a presented sheet would leave it
    /// armed, because SwiftUI refuses a second sheet and keeps the state set. Never over
    /// onboarding either.
    private func presentSpotlightSheet(focusWeek: String) {
        guard hasOnboarded, Self.presentingRoot()?.presentedViewController == nil else {
            spotlightSheet = nil
            return
        }
        spotlightSheet = SpotlightSheetRoute(focusWeek: focusWeek)
    }

    /// The key window's root view controller: where every SwiftUI sheet in this tab host is
    /// presented from.
    private static func presentingRoot() -> UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController
    }

    /// Executes a decoded notification tap. Called once from the live `.openPushDestination`
    /// broadcast, once from `onAppear` for whatever a cold start (or a start with nobody yet
    /// signed in) left on disk, and from `routeHeldDestination` for a tap held for a connection.
    ///
    /// Every fetch below is scoped to the account signed in RIGHT NOW, and the id from the payload
    /// is used only to look up content, never to decide whose it is. The payload has no way to say
    /// who a push was really for (a token can outlive an account switch, and this device may not
    /// be signed into the account the push was even sent to), so there is nothing to compare it
    /// against. Instead this trusts the same row-level security every other screen already relies
    /// on to answer "can THIS session see that id": if it can, the fetch returns the content and
    /// this opens it; if it can't (wrong account, signed out and still not signed back in, or the
    /// content is gone entirely: deleted, hidden, moderated, or a roll left) the fetch comes back
    /// empty and this does nothing further, leaving whichever tab it already switched to as a
    /// real, populated screen rather than a blank one.
    ///
    /// "Comes back empty" means the server answered. A lookup that could not reach it at all says
    /// nothing about the content, so that tap is held and routed again rather than dropped or
    /// reported missing; see `PushLookupOutcome` for the whole decision and `routeHeldDestination`
    /// for when it comes back. Only the lookups made here and in the Darkroom's `.photo` open can
    /// lose a tap that way: every other case lands on a screen that loads, and shows its own error
    /// state, by itself.
    private func route(to destination: PushDestination) {
        let serial = PendingPushDestination.beginRoute()
        #if FLIM_V2
        // A new route lands where it says, not under a print or page an earlier one opened.
        v2Route = nil
        #endif
        switch destination {
        case .camera:
            selected = 0

        case .darkroom:
            selected = 1

        case .sortDeck:
            selected = 1
            sortDeckSignal += 1

        case .photo(let photoId):
            // The Darkroom owns the pager, and it loads its own frames; handing it an id it
            // cannot find leaves a real, populated Darkroom on screen rather than a blank sheet.
            selected = 1
            openPhotoId = photoId

        case .feed:
            // The daily digest names this destination "the feed, at the top": landing on
            // whatever post or profile `feedPath` had pushed before this tap (or wherever the
            // list itself was scrolled to) would not be that, so both are reset the same way
            // `.rolls` resets `rollsPath` just below.
            selected = 3
            feedRouteSignal += 1
            feedPath = NavigationPath()
            scrollSignal[3, default: 0] += 1

        case .spotlightWeek(let weekKey):
            // Your frame is in Spotlight: the week's sheet, over the Feed tab at its root. The
            // sheet reads the week from the server, so this works after the strip has aged out.
            selected = 3
            feedRouteSignal += 1
            feedPath = NavigationPath()
            Usage.log(.spotlightWeeksOpen)
            presentSpotlightSheet(focusWeek: weekKey)
            // The badge is earned inside publish; light the avatar dot now rather than at the
            // next reload.
            Task { await feed.refreshUnseenBadgeCount() }

        case .rolls:
            selected = 2
            rollsPath = []   // land on the tab's root, not whatever detail was pushed

        case .joinRoll(let code):
            selected = 2
            inviteCode = code   // the same join sheet a roll link opens, code filled in

        case .reveal(let rollId, let photoId, let comments):
            selected = 2
            Task {
                guard let uid = auth.currentUser?.id else { return }
                let epoch = AccountEpoch.current
                var lookupError: Error?
                do { try await rolls.fetchRolls(for: uid) } catch { lookupError = error }
                // Looked for even when the refresh failed: the list restored from disk may hold it.
                let roll = rolls.rolls.first(where: { $0.id == rollId })
                let outcome = PushLookupOutcome.decide(found: roll != nil, error: lookupError,
                                                       accountIsCurrent: AccountEpoch.isCurrent(epoch),
                                                       isLatestTap: PendingPushDestination.isLatestRoute(serial))
                if outcome == .hold { PendingPushDestination.hold(destination) }
                // Not a member (any more), or the roll is gone: RollsView is still showing a real,
                // current list, so this is a graceful no-op rather than a dead end.
                guard outcome == .open, let roll else { return }
                // A second push for a roll already in the stack must not append a duplicate
                // `RollDetailView`: every instance shares `$pendingRollPhoto`, and a buried
                // instance's own `onChange` can win the race to consume it, leaving the visible,
                // topmost one doing nothing. See `rollsPathAction(for:pushedRollIds:)`.
                let shouldAppend: Bool
                switch rollsPathAction(for: roll.id, pushedRollIds: rollsPathIds) {
                case .popTo(let keepingFirst):
                    while rollsPath.count > keepingFirst { rollsPath.removeLast() }
                    shouldAppend = false
                case .append:
                    shouldAppend = true
                }
                // A comment/mention/reaction push on a roll photo. Set BEFORE the append below, so
                // it's already there the instant `RollDetailView` appears; a second push while
                // that same roll is already open still reaches it (now-topmost after the pop
                // above, or freshly mounted below), via its own `onChange`, see `RollPhotoIntent`.
                if let photoId {
                    pendingRollPhoto = RollPhotoIntent(rollId: rollId, photoId: photoId, comments: comments)
                }
                // RollDetailView's own `onAppear` decides whether to play the reveal: it only does
                // that once per roll (`rollRevealSeen.<id>`), so a roll whose reveal already played
                // opens the roll itself here, never a replay. See RollDetailView. Skipped when the
                // roll was already in the stack: the pop above already put that instance back on
                // top, and appending here would recreate the very duplicate this branch avoids.
                if shouldAppend {
                    rollsPath.append(roll)
                }
            }

        case .post(let postId, let comments):
            selected = 3
            feedRouteSignal += 1
            Task {
                let epoch = AccountEpoch.current
                var item: FeedItem?
                var lookupError: Error?
                do {
                    if let post = try await feed.lookUpPost(id: postId),
                       let author = try await feed.lookUpProfile(id: post.userId) {
                        item = FeedItem(post: post, author: author)
                    }
                } catch {
                    lookupError = error
                }
                switch PushLookupOutcome.decide(found: item != nil, error: lookupError,
                                                accountIsCurrent: AccountEpoch.isCurrent(epoch),
                                                isLatestTap: PendingPushDestination.isLatestRoute(serial)) {
                case .open:
                    guard let item else { return }
                    #if FLIM_V2
                    v2Route = .print(item, onBack: comments)
                    #else
                    focusCommentsPostId = comments ? postId : nil
                    feedPath.append(item)
                    #endif
                case .notFound:
                    // Deleted, moderated, or by someone blocked either way: the feed tab is already
                    // showing, so say why nothing opened rather than leaving the tap silent.
                    NotificationCenter.default.post(name: .feedNotice, object: "That post isn't here anymore.")
                case .hold:
                    // No signal, which the offline banner already says. The post may be fine.
                    PendingPushDestination.hold(destination)
                case .drop:
                    break
                }
            }

        case .profile(let userId):
            // UserPageView loads and fails safely on its own (a blocked or vanished account shows
            // its own real state, see `UserPageView.load()`), so there's nothing to pre-check here.
            selected = 3
            feedRouteSignal += 1
            #if FLIM_V2
            v2Route = .page(ProfileRoute(id: userId))
            #else
            feedPath.append(ProfileRoute(id: userId))
            #endif
        case .invite:
            guard let uid = auth.currentUser?.id else { return }
            selected = 3
            feedRouteSignal += 1
            #if FLIM_V2
            v2Route = .page(ProfileRoute(id: uid, openInvite: true))
            #else
            feedPath.append(ProfileRoute(id: uid, openInvite: true))
            #endif
        }
    }

    /// Routes a tap that was held because its lookup could not reach the server. Read-and-clear,
    /// so the reconnect and the foreground landing together route it once, and a lookup that fails
    /// the same way again simply holds it again. An account change clears it before either can
    /// run (ContentView's `PendingPushDestination.clear()`), and a lookup that straddles one never
    /// writes it back (`PushLookupOutcome.decide`).
    private func routeHeldDestination() {
        guard let held = PendingPushDestination.take() else { return }
        route(to: held)
    }

    private func maybeShowNotifPrimer() {
        // One ask at a time on a first run: the camera permission (onboarding), then the
        // camera's coach, then this. Waiting on the coach touches neither the camera request nor
        // the onboarding flag; it only moves this soft ask to the coach's "Got it". Everyone past
        // their first run has seen the coach, so for them nothing changes. A refused camera
        // never shows the coach, so it counts as done (`cameraCoachIsSettled`).
        // 1.7's one-time update card is a full-screen cover; a primer presented under it is never
        // seen, and its one retry would be spent on nothing (nightly review, 2026-11-10). The
        // card's own close asks again.
        guard hasOnboarded, !AppInfo.is17 || deskUpdateCardSeen,
              cameraCoachIsSettled(hasSeenCoach: hasSeenCameraCoach,
                                   cameraStatus: AVCaptureDevice.authorizationStatus(for: .video))
        else { return }
        // Asked at start, for everyone, including brand-new accounts (owner's call, 2026-09-09:
        // the first-run canvas moved the ask to the first roll, and a day of testing showed a
        // new person can go a whole session without one). `RollDevelopAskSheet` stays as the
        // second chance on a developing roll for anyone who was never asked here.
        Task {
            // Read the real, live OS status rather than trusting stored state: `didDecideNotifPrimer`
            // alone can't tell a genuine decision from the old dismiss-driven bug, only iOS's own
            // answer can, see `shouldPresentNotifPrimer`.
            let osStatusIsUndetermined = await notifications.isUndetermined()
            guard shouldPresentNotifPrimer(
                decided: didDecideNotifPrimer,
                timesShown: notifPrimerPresentationCount,
                osStatusIsUndetermined: osStatusIsUndetermined,
                didRetryUnaskedPrimer: didRetryUnaskedNotifPrimer
            ) else {
                // Not decided yet here, but iOS already has a real answer (granted or denied
                // through some other route, e.g. the Profile settings row): treat that as the
                // decision so this stops asking, matching how a genuine "Turn on"/"Not now" would.
                if !didDecideNotifPrimer, !osStatusIsUndetermined {
                    didDecideNotifPrimer = true
                }
                return
            }
            try? await Task.sleep(for: .seconds(1))   // let them land on the app first
            if didDecideNotifPrimer {
                // The one-time recovery presentation: `decided` is true but iOS was demonstrably
                // never asked. Marked BEFORE presenting, not on dismissal, so a swipe-away here
                // still can't reopen this recovery a second time.
                didRetryUnaskedNotifPrimer = true
            } else {
                notifPrimerPresentationCount += 1
            }
            showNotifPrimer = true
        }
    }
}

/// Runs `action` when the camera's permission ask is answered with a refusal
/// (`.cameraAccessRefused`). Its own modifier so `MainTabView.body` stays small enough to
/// type-check.
private struct CameraRefusalListener: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .cameraAccessRefused)) { _ in action() }
    }
}

/// When a tap held for a connection (`PushLookupOutcome.hold`) gets tried again: the connection
/// coming back, and the app coming to the foreground while it has one. Its own modifier so
/// `MainTabView.body` stays small enough to type-check.
private struct HeldTapRetry: ViewModifier {
    let retry: () -> Void
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.scenePhase) private var scenePhase
    /// Debounces the reconnect retry, the same way ContentView debounces its upload retry: a
    /// flapping connection routes a held tap once, not once per flap.
    @State private var reconnectTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onChange(of: network.isConnected) { wasConnected, isConnected in
                guard !wasConnected, isConnected else { return }
                reconnectTask?.cancel()
                reconnectTask = Task {
                    try? await Task.sleep(for: .seconds(2))
                    // In the background it waits for the foreground below instead: routing
                    // switches tabs, and nobody is there to see it. Read live, not from the
                    // phase this closure captured two seconds ago.
                    guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                    retry()
                }
            }
            // Offline, the reconnect above is the one that will get there; retrying now would
            // only fail the same way and switch tabs for nothing.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, network.isConnected else { return }
                retry()
            }
    }
}

/// Folds a notification's "Follow back" or reaction (`NotificationActions`) into the feed when
/// the app is running, for the account that pressed it. Its own modifier because one more
/// closure in `MainTabView`'s chain is past what the type checker finishes.
private struct FollowBackListener: ViewModifier {
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .followedFromNotification)) { note in
            if let action = note.object as? NotificationActions.FollowBack,
               action.recipient == auth.currentUser?.id {
                feed.noteFollowMadeElsewhere(action.target)
            }
        }
        // The same for a reaction pressed under a push.
        .onReceive(NotificationCenter.default.publisher(for: .reactedFromNotification)) { note in
            if let action = note.object as? NotificationActions.React,
               action.recipient == auth.currentUser?.id {
                feed.noteReactionMadeElsewhere(postId: action.postId, emoji: action.emoji, userId: action.recipient)
            }
        }
    }
}

private extension View {
    /// A 1.7 tab's root: hides the system tab bar here and on every screen pushed onto it (each
    /// push resolves the bar's visibility again, so it is set on the stack's whole subtree).
    @ViewBuilder
    func deskTabRoot(_ layout: DeskLayout, stack: Bool = false) -> some View {
        let hidden = toolbarVisibility(.hidden, for: .tabBar).environment(\.deskLayout, layout)
        if layout.usesRail || stack {
            hidden
        } else {
            hidden.safeAreaInset(edge: .bottom, spacing: 0) {
                DeskTabBarSpace()
            }
        }
    }

    /// The floating bar's room for a whole navigation stack, its root and every screen pushed
    /// onto it. A `safeAreaInset` hung on the stack reaches only the root: a pushed screen kept
    /// just the home indicator's 34pt, so the last row of a long list (Friends, owner
    /// 2026-11-18) sat under the bar and could not be scrolled into view. Set on the navigation
    /// controller's own `additionalSafeAreaInsets`, which UIKit hands to every child.
    func deskStackBarRoom(tab: Int) -> some View {
        modifier(DeskStackBarRoom(tab: tab))
    }
}

private struct DeskStackBarRoom: ViewModifier {
    let tab: Int
    @Environment(\.deskLayout) private var layout
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        let room: CGFloat = !AppInfo.is17 || layout.usesRail || DeskChrome.shared.hidesBar
            ? 0 : DeskTabBar.height(for: typeSize) + DeskTabBar.bottomGap + 8
        content.background {
            NavigationBarRoom(tab: tab, bottom: room, minTop: AppInfo.is17 ? 16 : 0).frame(width: 0, height: 0)
        }
    }
}

/// Finds the navigation controller it sits in and sets the bottom of its additional safe area.
private struct NavigationBarRoom: UIViewControllerRepresentable {
    var tab: Int
    var bottom: CGFloat
    /// The least room above a tab's content. The Duo held sideways open has no status bar along
    /// the top (its clock runs down the side), so the top safe area is zero and titles sat on the
    /// display's edge (Ricky's Duo, build 494). Wherever a status bar already gives more, nothing
    /// is added.
    var minTop: CGFloat = 0

    func makeUIViewController(context: Context) -> Setter { Setter() }

    func updateUIViewController(_ setter: Setter, context: Context) {
        setter.deskTab = tab
        setter.bottom = bottom
        setter.minTop = minTop
        setter.apply()
    }

    final class Setter: UIViewController {
        var deskTab = -1
        var bottom: CGFloat = 0
        var minTop: CGFloat = 0

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            apply()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            apply()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        func apply() {
            guard let nav = navigationController else { return }
            DeskStackRegistry.register(nav, tab: deskTab)
            if nav.additionalSafeAreaInsets.bottom != bottom { nav.additionalSafeAreaInsets.bottom = bottom }
            // What the stack inherits from above, without what this adds: stable, so setting the
            // top here never feeds back into the next read.
            let inheritedTop = nav.view.safeAreaInsets.top - nav.additionalSafeAreaInsets.top
            let top = max(0, minTop - inheritedTop)
            if nav.additionalSafeAreaInsets.top != top { nav.additionalSafeAreaInsets.top = top }
        }
    }
}

/// Each 1.7 tab's navigation controller, so a tap on the tab you're in can take it back to its
/// first screen.
@MainActor
enum DeskStackRegistry {
    private final class Weak { weak var nav: UINavigationController?; init(_ nav: UINavigationController) { self.nav = nav } }
    private static var stacks: [Int: Weak] = [:]

    static func register(_ nav: UINavigationController, tab: Int) {
        guard tab >= 0, stacks[tab]?.nav !== nav else { return }
        stacks[tab] = Weak(nav)
    }

    /// Pops `tab`'s stack to its root. False when it was already there (or isn't known), so the
    /// caller scrolls to the top instead.
    static func popToRoot(tab: Int) -> Bool {
        guard let nav = stacks[tab]?.nav, nav.viewControllers.count > 1 else { return false }
        nav.popToRootViewController(animated: true)
        return true
    }
}

/// The room a 1.7 tab keeps clear under the floating bar: taller at accessibility text sizes,
/// where the bar grows (DeskTabBar.height(for:)).
private struct DeskTabBarSpace: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Color.clear
            .frame(height: DeskChrome.shared.hidesBar ? 0 : DeskTabBar.height(for: typeSize) + DeskTabBar.bottomGap + 8)
            .allowsHitTesting(false)
    }
}

#if DEBUG
/// `-deskFrame WxH` (Debug only): draw 1.7's tabs at another display's size.
enum DeskDebugFrame {
    static let size: CGSize? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-deskFrame"), i + 1 < args.count else { return nil }
        let parts = args[i + 1].split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }()

    static let regular = ProcessInfo.processInfo.arguments.contains("-deskRegular")

    static let fitWidth: CGFloat? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-deskFrameFit"), i + 1 < args.count,
              let w = Double(args[i + 1]) else { return nil }
        return CGFloat(w)
    }()
}
#endif

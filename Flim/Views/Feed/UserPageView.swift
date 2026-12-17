import SwiftUI

/// A user's public page, profile header + their shared photos grouped into monthly chapters.
struct UserPageView: View {
    @Environment(\.flimAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let userId: UUID
    /// Open the invite sheet as the page appears (the `invite` push destination). Own page only.
    var openInvite: Bool = false
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed
    @Environment(ChapterService.self) private var chapterService

    @State private var profile: UserProfile?
    @State private var identity: ProfileIdentity?
    /// Whether the signed-in account has any earned badge it hasn't seen revealed yet, only ever
    /// fetched for `isSelf`. Drives the small "new badge" pill below the bio (see `pageHeader`),
    /// which is now the only place this reveal is announced: the profile itself shows just the
    /// four badges a stranger sees (`displayedBadges` below), so a newly earned badge outside
    /// that four would never appear here even if this view tried to animate it in directly. The
    /// actual reveal — and the `markOwnBadgesSeen()` call that clears both this and the tab dot —
    /// happens in `BadgePickerSheet`, the one place the owner's full collection is ever shown.
    /// How many badges this account has earned but never been shown. A count rather than a flag
    /// because the pill has to say "New badge" or "3 new badges", and a Bool throws away the one
    /// fact the copy needs before the view ever sees it.
    @State private var unseenBadgeCount = 0
    /// The signed-in account's own resolved "what a stranger sees right now" badge ids, own
    /// profile only, in display order. `nil` until fetched or on any failure, in which case
    /// `displayedBadges` below shows nothing rather than falling back to the full earned set. See
    /// `FeedService.fetchOwnEffectiveDisplayedBadgeIds`.
    @State private var effectiveDisplayedBadgeIds: [String]?
    @State private var posts: [Post] = []
    /// A post opened from this page's SPOTLIGHT shelf, with its week.
    @State private var spotlightRoute: SpotlightPostRoute?
    @State private var openingSpotlightFrame: UUID?
    /// Your own grid's long-press Spotlight item: its first-time sheet and take-out ask,
    /// presented from here since the menu cannot present anything (see `SpotlightPutUpFlow`).
    @State private var spotlightFirstTimePost: Post?
    @State private var spotlightTakeOutPost: Post?
    /// Signed URLs for the grid's thumbnails, keyed by `displayPath` (matching `PostThumb`'s own
    /// cache key), minted in one batched call per page-load rather than one round trip per
    /// cell. `PostThumb` still falls back to its own per-cell mint for anything a batch missed
    /// (a straggler post that arrived after the batch already resolved).
    @State private var postThumbURLs: [String: URL] = [:]
    @State private var avatarURL: URL?
    @State private var coverURL: URL?
    @State private var followers = 0
    @State private var following = 0
    /// In-flight guard for the header's Follow, the same one `FollowButton` has. Without it a
    /// double tap read `isFollowing` after the first tap's optimistic flip and raced an
    /// unfollow against the follow still in flight (audit A-11, 1.6.1).
    @State private var followBusy = false
    @State private var showDeskFriends = false
    /// 1.7: your follow sets have loaded, so the friends count is real (no "0 friends" flash).
    @State private var deskFollowSetsLoaded = false
    /// The "shared" stat. Distinct from `posts.count`, which is zero until the grid's own fetch
    /// lands and made the whole stats row flash 0 on every open; this seeds from the session
    /// cache (see `FeedService.profileStatsCache`) and settles to the real count when posts do.
    @State private var sharedCount = 0
    /// Whether the stats row has ANY real numbers to show (session cache or a completed
    /// load). Until then the row shows placeholders rather than confident zeroes: 0 / 0 / 0
    /// is a claim about a person, and for a first visit it was almost always false.
    @State private var statsKnown = false
    @State private var loaded = false
    @State private var followList: FollowList?
    @State private var showSettings = false
    @State private var showEditProfile = false
    @State private var showBadgePicker = false
    /// 1.7.1: your seals docked left of the fold on the Duo's open display, in place of the
    /// Seals sheet, with a seal's card over the right column.
    @State private var dockedSeals: SealsDrawer?
    /// The drawer the Seals sheet shows (1.7): made by the page, not the sheet, so it can move
    /// between the sheet and the dock either way, open card and all. Folding hands the docked
    /// drawer here; unfolding hands this one back to the dock.
    @State private var handedOffSeals: SealsDrawer?
    /// 1.7.1: the card for the seal beside someone else's name. On the phone and the Duo's outer
    /// display it covers the screen (`coverSealCard`); on the open display it sits in the right
    /// half (`dockedSealCard`).
    @State private var coverSealCard: SealCardSubject?
    @State private var dockedSealCard: SealCardSubject?
    /// The storage path behind `coverURL`, whichever of its three sources produced it. See load().
    @State private var coverPath: String?

    // MARK: Chapters shelf

    /// This profile's months, newest first. Read from `chapterService.chaptersByProfile`, never
    /// held as this view's own source of truth: the service is keyed per profile id so a shelf
    /// re-opened for a different `userId` this session never shows the last profile's months for
    /// even a frame.
    private var chapters: [ChapterSummary] { chapterService.chaptersByProfile[userId] ?? [] }
    /// Signed URLs for the shelf's own covers, keyed by storage path, minted in one batched call
    /// once `chapters` loads. Mirrors `postThumbURLs`' own pattern for the grid below it.
    @State private var chapterCoverURLs: [String: URL] = [:]
    /// The chapter whose recap is open, if any.
    @State private var openChapter: ChapterSummary?
    /// The month box open in the right column on the Duo's open display (6i), in place of the
    /// months; `openChapter` covers the screen everywhere else.
    @State private var dockedChapter: ChapterSummary?

    // MARK: Badge swap-in

    /// The badge whose explanation currently owns the handle line; nil whenever the handle is
    /// (or is returning to being) the thing shown. Driving the pill lift/dim from this and the
    /// text from `lastShown` below is what lets the two part ways during a fade-out.
    @State private var shownBadge: ProfileBadge?
    /// The badge whose text is actually rendered, kept through the fade-out. Without it, a
    /// revert would clear the model and the line would fall back to a DIFFERENT badge's copy
    /// (or nothing) while still visible mid-fade, which reads as a flicker of the wrong words.
    @State private var lastShown: ProfileBadge?
    /// Layer visibility, separate per side because each direction has its own curve: the spec's
    /// OUT/IN pair on show, and the deliberately slower pair on revert.
    @State private var handleLineVisible = true
    @State private var badgeLineVisible = false
    /// The hold-then-revert clock. Cancelled and replaced on every interrupt: same pill (early
    /// dismiss), other pill (crossfade and restart), scroll, or leaving the screen.
    @State private var swapRevertTask: Task<Void, Never>?
    /// Until this instant, the page refuses to believe the server about unseen badges.
    ///
    /// Set when the picker closes, because closing marks everything seen. A one-shot flag was
    /// tried first and only covered the FIRST reload after closing; the save-time reload, the
    /// dismiss-time reload, and any refresh the page does can all be in flight at once, land in
    /// any order, and each can carry a count read before the server-side mark committed. A time
    /// window covers every one of them regardless of order or number. Fifteen seconds is far
    /// beyond any plausible propagation, and when it expires the server is trusted again, which
    /// is what lets a genuinely new badge raise the pill next time.
    @State private var badgesLocallySeenUntil: Date?
    @State private var showInvite = false
    /// Drives the count on the Invite button. `.unknown` until read, which shows a plain
    /// "Invite" rather than risking a number that is wrong in the pessimistic direction.
    @State private var inviteQuota: AuthService.InviteQuota = .unknown
    @State private var showAvatarViewer = false
    /// Tracks whether this page is still frontmost, so a block's deferred commit closes this page
    /// and never whatever was pushed on top of it during the undo window; see `blockAccount()`.
    @State private var pageExit = StagedPageExit()
    @Environment(\.dismiss) private var dismiss
    /// True when this page was pushed (it has a screen to go back to), false as the You tab's root.
    @Environment(\.isPresented) private var isPushed

    private var isSelf: Bool { userId == auth.currentUser?.id }
    @Environment(\.deskLayout) private var deskLayout

    /// Your page on the Duo's open display splits in two (Blend 2, 6i).
    private var docksMonths: Bool { AppInfo.is17 && deskLayout == .open && isSelf }

    /// One of the page's scrolling columns: pull to refresh, and a finger on it ends the swap-in
    /// at once, since an explanation that rides the scroll pins attention to a line the person
    /// has already moved past.
    private func pageScroll<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(spacing: 18) { content() }
                .padding(.bottom, 30)
        }
        .refreshableToCompletion {
            await load()
            await loadDeskFollowSets()
        }
        .modifier(NoTopEdgeFrost(active: AppInfo.is17))
        .onScrollPhaseChange { _, newPhase in
            // `.tracking` is the finger landing, `.interacting` is it moving; either one
            // means attention left the header.
            if newPhase == .tracking || newPhase == .interacting { dismissSwapInstantly() }
        }
    }

    /// The Spotlight shelf and the month boxes, under the header.
    @ViewBuilder private var pageShelves: some View {
        // Between the actions row and the grid, per the design handoff. Not shown
        // at all for a blocked account (the dedicated blocked panel replaces the
        // whole rest of the page) or for a profile with no months yet.
        if !isBlocked {
            // Above Chapters, for everyone: the public record of being chosen.
            SpotlightShelfView(weeks: spotlightWeeks, openingId: openingSpotlightFrame) { frame, weekKey in
                openSpotlightFrame(frame, weekKey: weekKey)
            }
            ChapterShelfView(chapters: chapters, coverURLs: chapterCoverURLs, isOwn: isSelf,
                             chosenCovers: chapterService.boxCoversByProfile[userId] ?? [:]) { chapter in
                if docksMonths { dockedChapter = chapter } else { openChapter = chapter }
            }
        }
    }

    /// The months of photographs, or what stands in for them.
    @ViewBuilder private var pagePosts: some View {
        if isBlocked {
            blockedState
        } else if loaded && profile == nil {
            // No profile came back, so the page has nothing real on it. Offer a
            // retry instead of an empty grid under a blank header.
            if AppInfo.is17 {
                DeskFailedState(title: "Couldn't load this page.", message: DeskFailedState.standardMessage) { await load() }
                    .padding(.top, 30)
            } else {
                ErrorState(message: "Couldn't load this profile.") { await load() }
                    .padding(.top, 30)
            }
        } else if !loaded && gridPosts.isEmpty {
            // First visit this session, nothing seeded from `profilePostsCache`:
            // a shimmer grid instead of the blank void under the header while
            // the real fetch is still in flight.
            skeletonGrid
        } else if gridPosts.isEmpty && loaded {
            emptyState
        } else {
            ForEach(monthlySections, id: \.key) { section in
                monthSection(label: section.key, posts: section.posts)
            }
        }
    }

    /// Your page's three glyphs (Invite, Edit page, Settings), set like the Feed header's Find and
    /// Activity: 19pt regular in ink, 44pt targets.
    private var deskSelfButtons: some View {
        // Three glyphs, so their 44pt targets touch rather than sit 20pt apart: at 20 the row
        // read as three loose marks (owner, 2026-11-15).
        HStack(spacing: 0) {
            Button { showInvite = true } label: { deskGlyph("person.badge.plus") }
                .accessibilityLabel("Invite a friend")
            // Edit page lives up here with the page's other two controls; Friends and Seals open
            // from the header itself (owner, 2026-11-15).
            Button { showEditProfile = true } label: { deskGlyph("pencil") }
                .accessibilityLabel("Edit page")
            Button { showSettings = true } label: { deskGlyph("gearshape") }
                .accessibilityLabel("Settings")
        }
        // The bar's own button style pads each item and scales its symbol up a size.
        .buttonStyle(.plain)
    }

    private func deskGlyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 19, weight: .regular))
            .imageScale(.medium)
            .foregroundStyle(FlimTheme.textPrimary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    /// One of 1.7's bar items, with no glass behind it. The bar keeps wider side margins and sits
    /// higher than the Feed's header row (14pt in, 4pt below the safe area); the offset lands the
    /// glyphs on the same spot, mirrored on the leading side.
    @ToolbarContentBuilder
    private func deskBarItem<Content: View>(_ placement: ToolbarItemPlacement, trailing: Bool,
                                            @ViewBuilder _ content: () -> Content) -> some ToolbarContent {
        let side: CGFloat = trailing ? 1 : -1
        if #available(iOS 26, *) {
            ToolbarItem(placement: placement) { content().offset(x: 6 * side, y: 4) }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: placement) { content().offset(x: 2 * side, y: 10) }
        }
    }

    /// Back, as a plain glyph like the trailing ones: the system's back button sits in a glass
    /// circle on iOS 26, which the Feed's header never has.
    private var deskBackButton: some View {
        Button { dismiss() } label: { deskGlyph("chevron.left") }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
    }

    /// Report and Block on someone else's page in 1.7, as a plain glyph like Settings on yours.
    private var deskMoreMenu: some View {
        Menu { moreMenuItems } label: { deskGlyph("ellipsis") }
            .buttonStyle(.plain)
            // iOS 26's bar insets a menu 6pt further than a button (measured against the bell).
            .offset(x: Self.menuInset)
            .accessibilityLabel("More")
    }

    private static var menuInset: CGFloat {
        if #available(iOS 26, *) { return 6 } else { return 0 }
    }

    @ViewBuilder private var moreMenuItems: some View {
        Button { reportAccount() } label: { Label("Report", systemImage: "flag") }
        if feed.isBlocked(userId) {
            Button {
                guard let uid = auth.currentUser?.id else { return }
                Task { await feed.unblock(userId, from: uid) }
            } label: { Label("Unblock", systemImage: "hand.raised.slash") }
        } else {
            Button(role: .destructive) { blockAccount() } label: { Label("Block", systemImage: "hand.raised") }
        }
    }

    /// Settings on your page before 1.7; Report and Block on anyone else's.
    @ViewBuilder private var otherToolbarButtons: some View {
        if isSelf {
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").foregroundStyle(FlimTheme.ink(accent))
            }
            .accessibilityLabel("Settings")
        } else {
            Menu { moreMenuItems } label: {
                Image(systemName: "ellipsis").foregroundStyle(accent)
            }
            .accessibilityLabel("More")
        }
    }
    private var isFollowing: Bool { feed.isFollowing(userId) }
    /// Whether the follow HOLDS server-side, which is what decides whether the posts request
    /// below returns anything. `isFollowing` flips on the tap; this flips when the row lands.
    private var followConfirmed: Bool { feed.confirmedFollowingIds.contains(userId) }
    private var isBlocked: Bool { feed.isBlocked(userId) }
    private var followsMe: Bool { feed.followsMe(userId) }

    /// This page's chosen frames, minus anything blocked since they were read.
    private var spotlightWeeks: [SpotlightWeek] {
        SpotlightWeek.visible(feed.spotlightShelves[userId] ?? [], blocked: feed.blockedIds)
    }

    /// The grid is a follower surface. Since Spotlight, a posts read about someone you do not
    /// follow also returns their chosen frames (public by design), so the grid can no longer
    /// be gated on "the read came back empty": for a page you do not follow it keeps only the
    /// posts you are tagged in (still yours to see, as before) and otherwise shows the follow
    /// prompt. The shelf above it is where a stranger sees the chosen frames.
    /// Whether this page's posts are yours to see: a follow on 1.6, friends both ways on 1.7.
    /// A request not yet returned sees only what it's tagged in, like a stranger (nightly
    /// review, 2026-11-15: a pending page showed its Spotlight frame in the grid as if open).
    private var seesTheirPosts: Bool { AppInfo.is17 ? (isFollowing && followsMe) : isFollowing }

    private var gridPosts: [Post] {
        guard !isSelf, !seesTheirPosts else { return posts }
        return posts.filter { taggedInPostIds.contains($0.id) }
    }
    /// Which of a not-followed page's posts the viewer is tagged in; read in `load()`.
    @State private var taggedInPostIds: Set<UUID> = []

    /// Exactly what a stranger sees on this profile right now, at most four, in the server's
    /// order on 1.7 (the seal on their page first; 1.7's header shows only that one) and oldest
    /// first on 1.6. `identity.badges` for a stranger's own row is already this list
    /// (`profile_badges`'s non-owner branch resolves it server-side), but for `isSelf` that same
    /// row returns EVERY earned badge — the picker's own source list, not this page's — so this
    /// re-derives the profile's four from `effectiveDisplayedBadgeIds` instead. A failed round
    /// trip there degrades to showing nothing, never to falling back to the full earned set: this
    /// page must never show the owner more than a stranger would see.
    private var displayedBadges: [ProfileBadge] {
        // Matches the old strip's own `!isBlocked` check: a blocked account's page shows the
        // dedicated `blockedState` panel below instead of the post grid, badges shouldn't linger
        // above it either.
        guard !isBlocked, let identity else { return [] }
        guard isSelf else { return identity.badges }
        guard let effectiveDisplayedBadgeIds else { return [] }
        let byId = Dictionary(uniqueKeysWithValues: identity.badges.map { ($0.id, $0) })
        return effectiveDisplayedBadgeIds.compactMap { byId[$0] }
    }

    /// The badges the header actually shows, off the front of `displayedBadges`.
    ///
    /// TWO, not four (owner call 2026-08-29, kept when the left-aligned layout was reverted): the
    /// brief was to quiet the top down. The order it takes them in is already correct and must
    /// not be re-sorted here. `displayedBadges` is the owner's own chosen order when they have
    /// picked, and RAREST-first when they have not, so the front of the list is the scarcest pair
    /// either way; sorting by anything else would silently override a choice made in the picker.
    ///
    /// Two costs discovery, since a stranger's pill is the only way anyone learns a badge exists.
    /// That is the trade, and it is why which two matters.
    private var visibleBadges: [ProfileBadge] {
        Array(displayedBadges.prefix(Self.headerBadgeLimit))
    }

    /// How many badges the header shows. The picker enforces the same number; see
    /// `BadgePickerSheet`, which also explains why STORAGE stays at four.
    static let headerBadgeLimit = 2

    /// `visibleBadges` split into the two columns that flank the avatar; see `ProfileBadgeFlank`.
    /// At two badges this is one a side, which is exactly the case the split was written for.
    private var badgeFlanks: (left: [ProfileBadge], right: [ProfileBadge]) {
        ProfileBadgeFlank.split(visibleBadges)
    }


    var body: some View {
        GeometryReader { geo in
            ZStack {
                DeskGround()
                if docksMonths {
                    // Board 6i: name, seal and the shelves on the left of the fold; the months on
                    // the right, on the same margins as the other docked columns.
                    let fold = max(0, (geo.size.width - DeskTabBar.railSpace) / 2)
                    HStack(alignment: .top, spacing: 0) {
                        if let drawer = dockedSeals {
                            // Blend 5, 1d: your seals hold the left of the fold; a seal's card
                            // sits over the right column, and tapping another swaps it.
                            SealsPanel(drawer: drawer, marksOpen: true) { closeDockedSeals() }
                                .frame(width: max(0, fold - 14))
                                .transition(.opacity)
                        } else {
                            pageScroll {
                                pageHeader(topInset: geo.safeAreaInsets.top)
                                pageShelves
                            }
                            .ignoresSafeArea(edges: .top)   // cover bleeds up under the back/gear buttons
                            .frame(width: max(0, fold - 14))
                        }
                        Group {
                            if let chapter = dockedChapter {
                                // "Opening a box replaces the right column."
                                ChapterRecapView(profileId: userId, chapter: chapter, chapterCoverURLs: chapterCoverURLs,
                                                 docked: true, onClose: { dockedChapter = nil })
                                    .id(chapter.id)
                                    .padding(.top, 8)
                                    .padding(.bottom, 16)
                            } else {
                                pageScroll { pagePosts }
                            }
                        }
                        .padding(.leading, 30)
                        .padding(.trailing, 20)
                        .overlay {
                            if let drawer = dockedSeals, let kind = drawer.openKind {
                                SealCardDocked(onDismiss: { drawer.close() }) {
                                    SealCard(subject: drawer.subject(for: kind), docked: true,
                                             develops: drawer.developing.contains(kind.rawValue),
                                             onClose: { drawer.close() },
                                             putOnPage: { await drawer.putOnPage(kind.rawValue) })
                                        .id(kind)
                                        .transition(.opacity)
                                }
                                .transition(.opacity)
                            }
                        }
                        .animation(.easeInOut(duration: 0.2), value: dockedSeals?.openKind)
                    }
                    .animation(.easeInOut(duration: 0.2), value: dockedSeals == nil)
                } else {
                    pageScroll {
                        pageHeader(topInset: geo.safeAreaInsets.top)
                        pageShelves
                        pagePosts
                    }
                    .ignoresSafeArea(edges: .top)   // cover bleeds up under the back/gear buttons
                }
                // Blend 5b, 4d: someone else's seal card on the Duo's open display, over the desk
                // on the right of the fold.
                if let subject = dockedSealCard {
                    let fold = max(0, (geo.size.width - DeskTabBar.railSpace) / 2)
                    HStack(spacing: 0) {
                        Color.clear.frame(width: fold).allowsHitTesting(false)
                        SealCardDocked(onDismiss: { dockedSealCard = nil }) {
                            SealCard(subject: subject, docked: true, onClose: { dockedSealCard = nil })
                                .id(subject.id)
                        }
                        .padding(.leading, 16)
                    }
                    .transition(.opacity)
                    .zIndex(1)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: dockedSealCard?.id)
            // Following is what opens someone's photographs: fetch them once the follow row
            // has LANDED, not on the optimistic flip, or the request can beat the insert
            // and legitimately return nothing (audit A1). Unfollowing closes them again, at
            // once: the grid and the shelf empty and the cache for this page is dropped, so
            // neither this visit nor the next paints a follower-only grid from memory
            // (audit A2). The signed URLs already minted expire on their own within the hour.
            .onChange(of: followConfirmed) { was, now in
                guard !isSelf else { return }
                if now && !was {
                    Task { await load() }
                } else if was && !now {
                    posts = []
                    postThumbURLs = [:]
                    sharedCount = 0
                    feed.profilePostsCache[userId] = nil
                    chapterService.chaptersByProfile[userId] = nil
                    // Then ask again rather than assume nothing: a post this person is
                    // tagged in stays theirs to see, and only the server knows which.
                    Task { await load(); await chapterService.fetchChapters(for: userId) }
                }
            }
            .onDisappear { dismissSwapInstantly() }
            // Folding the Duo with a box open in the column carries it to the full screen.
            .onChange(of: docksMonths) { _, docks in
                // Your seals go back to being the Seals sheet, the same drawer, so a card open
                // in it stays open over the sheet (nightly review, 2026-11-23).
                if !docks, let drawer = dockedSeals {
                    handedOffSeals = drawer
                    dockedSeals = nil
                    showBadgePicker = true
                }
                // And back: unfolding with the Seals sheet up docks the same drawer left of the
                // fold. Without this the sheet stayed over the open display (review, 2026-11-25).
                if docks, showBadgePicker, AppInfo.is17 {
                    dockedSeals = handedOffSeals ?? makeSealsDrawer(loading: true)
                    showBadgePicker = false
                }
                guard !docks, let chapter = dockedChapter else { return }
                dockedChapter = nil
                openChapter = chapter
            }
            // And someone else's seal card goes back to floating over the screen, or, unfolding,
            // from the screen into the right half (nightly review, 2026-11-23).
            .onChange(of: deskLayout) { _, layout in
                if layout == .open, let subject = coverSealCard {
                    var quiet = Transaction()
                    quiet.disablesAnimations = true
                    withTransaction(quiet) { coverSealCard = nil }
                    dockedSealCard = subject
                    return
                }
                guard layout != .open, let subject = dockedSealCard else { return }
                dockedSealCard = nil
                presentSealCover(subject)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(AppInfo.is17 ? nil : .dark, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)   // let the cover show under the back/gear
        .onAppear { pageExit.pageAppeared() }
        .onDisappear { pageExit.pageDisappeared() }
        // 1.7 draws its own Back (`deskBackButton`) so it can come out of the glass; the edge
        // swipe the system's button brings goes with it, and `SwipeBackKeeper` puts it back.
        .navigationBarBackButtonHidden(AppInfo.is17 && isPushed)
        .background { if AppInfo.is17 && isPushed { SwipeBackKeeper().frame(width: 0, height: 0) } }
        .toolbar {
            if AppInfo.is17 {
                // Blend 1, 4a: every glyph in the bar plain and set like the Feed's Find and
                // Activity, so iOS 26's glass comes off: Back on a pushed page, then add a friend
                // and Settings on yours, or Report and Block on someone else's.
                if isPushed {
                    deskBarItem(.topBarLeading, trailing: false) { deskBackButton }
                }
                if isSelf {
                    deskBarItem(.topBarTrailing, trailing: true) { deskSelfButtons }
                } else {
                    deskBarItem(.topBarTrailing, trailing: true) { deskMoreMenu }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) { otherToolbarButtons }
            }
        }
        .task {
            // A push about your invites lands ON the sheet, not one tap short of it. Presented
            // after the page has painted, so the sheet has a page to sit over.
            if openInvite, isSelf {
                try? await Task.sleep(for: .milliseconds(400))
                showInvite = true
            }
            await load()
            await loadDeskFollowSets()
            // Only the owner's own page shows a count, and it fails soft to `.unknown`, which
            // renders a plain "Invite" rather than a number that could be wrong.
            if isSelf { inviteQuota = await auth.ownInviteQuota() }
        }
        // Its own task, independent of `load()`: a missing/slow `profile_chapters` RPC must
        // never hold up the rest of the profile, and this fails soft to "no shelf" on its own.
        .task {
            await chapterService.fetchChapters(for: userId)
            await chapterService.loadBoxCovers(for: userId)
            await mintChapterCoverURLs()
        }
        // A cover chosen in a box (12b) needs its address before the shelf can draw it.
        .onChange(of: chapterService.boxCoversByProfile[userId]) { Task { await mintChapterCoverURLs() } }
        // Its own task too, and failing soft to "no shelf" the same way.
        .task {
            await feed.loadSpotlightShelf(userId: userId, isSelf: isSelf)
        }
        .navigationDestination(item: $spotlightRoute) { route in
            PostDetailView(item: route.item, spotlightWeekKey: route.weekKey)
        }
        .spotlightPutUpFlow(firstTimePost: $spotlightFirstTimePost, takeOutPost: $spotlightTakeOutPost)
        .sheet(item: $followList) { list in
            FollowListView(userId: userId, mode: list)
        }
        // 1.7's Friends and requests (Blend 1, 4c).
        // A full screen with Back, not a sheet (owner, 2026-11-14): a page opened from it is then
        // full screen too.
        .navigationDestination(isPresented: $showDeskFriends) { DeskFriendsView(pushed: true) }
        .sheet(isPresented: $showSettings, onDismiss: { Task { await load() } }) {
            ProfileView()
        }
        .sheet(isPresented: $showEditProfile, onDismiss: { Task { await load() } }) {
            EditProfileView()
        }
        // The reload starts at SAVE (behind the sheet's cover), not at dismissal: refreshed on
        // dismiss, the new pill set and the vanished "new badges" pill landed a beat after the
        // profile was already back on screen, a pop and reflow right where the eye was resting.
        // The onDismiss reload stays as the Cancel path's refresh and as the catch-all.
        .sheet(isPresented: $showBadgePicker, onDismiss: { handedOffSeals = nil; Task { await load() } }) {
            BadgePickerSheet(onSaved: { Task { await load() } }, signupNumber: profile?.signupOrdinal,
                             drawer: handedOffSeals)
        }
        // Someone else's seal card (1.7.1), over the whole screen: presented without the system's
        // slide (`presentSealCover`), so the card rises on its own over a fading dim.
        .fullScreenCover(item: $coverSealCard) { subject in
            FloatingSealCardCover(subject: subject) {
                var quiet = Transaction()
                quiet.disablesAnimations = true
                withTransaction(quiet) { coverSealCard = nil }
            }
        }
        .onChange(of: showBadgePicker) { _, showing in
            // 1.7.1 marks seals seen one card at a time, so closing the sheet says nothing about
            // the rest: the page trusts the server (and FeedService's per-seal window) instead.
            guard !AppInfo.is17 else { return }
            guard showing else {
                // Arm the clamp window at dismissal START, not in onDismiss. dismiss() flips
                // this flag immediately and then the slide-down plays for ~0.4s before onDismiss
                // fires; the save-time reload lands inside exactly that crack, and with the
                // window armed only at the end, it trusted a stale server count and flashed the
                // pill one more time. The flag flipping false IS the moment of knowledge.
                badgesLocallySeenUntil = Date().addingTimeInterval(15)
                return
            }
            // Once the sheet fully covers the page, retire the "new badges to see" pill where
            // nobody can watch it vanish. Dismissing the picker marks everything seen no matter
            // how it closes, so this is early knowledge, not a guess; if the app dies mid-sheet
            // the server was never told and the pill honestly returns next launch.
            guard unseenBadgeCount > 0 else { return }
            Task {
                try? await Task.sleep(for: .seconds(0.6))
                guard showBadgePicker else { return }   // already closed: let load() decide
                withAnimation(.easeInOut(duration: 0.25)) { unseenBadgeCount = 0 }
            }
        }
        .sheet(isPresented: $showInvite) {
            InviteSheet()
        }
        .fullScreenCover(isPresented: $showAvatarViewer) {
            ImageViewer(url: avatarURL, cacheKey: profile?.avatarPath)
        }
        .fullScreenCover(item: $openChapter) { chapter in
            ChapterRecapView(profileId: userId, chapter: chapter, chapterCoverURLs: chapterCoverURLs)
        }
    }

    // Undo-first (confirmations redesign rule 1): commit optimistically, stage the server
    // call behind the shared undo capsule. Closures capture services and plain values only.

    private func reportAccount() {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        let handle = profile?.handle ?? "this account"
        let targetId = userId
        let feedService = feed
        UndoCenter.shared.stage(
            title: "Reported \(handle). We'll look into it.",
            failureText: "Couldn't send that report",
            commit: { await feedService.reportUser(targetId, from: uid) })
    }

    private func blockAccount() {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.warning()
        let handle = profile?.handle ?? "this account"
        let targetId = userId
        let feedService = feed
        // The page stays put during the window (undo would have nothing to come back to
        // otherwise); it only closes once the block has actually landed, same rule as before.
        // By then the person may have pushed a photo on top, switched tabs, or backed out, and
        // `dismiss` would pop whatever is on top at that moment, so it runs only while this
        // page is still frontmost. Otherwise the page is left in place, where it already shows
        // the blocked panel.
        let leave = dismiss
        let exit = pageExit
        UndoCenter.shared.stage(
            title: "Blocked \(handle), and unfollowed them",
            subtitle: "Reversible in Blocked accounts",
            failureText: "Couldn't block \(handle)",
            commit: {
                await feedService.block(targetId, from: uid)
                guard feedService.isBlocked(targetId) else { return false }
                feedService.feed.removeAll { $0.author.id == targetId }
                exit.leaveIfFrontmost { leave() }
                return true
            })
    }

    @ViewBuilder
    private func pageHeader(topInset: CGFloat) -> some View {
        if AppInfo.is17 { deskPageHeader(topInset: topInset) } else { v1PageHeader(topInset: topInset) }
    }

    /// 1.7's header counts friends (mutual follows) from your own follow sets, shown only once
    /// both reads land: an offline cold start keeps empty sets, and the header then leaves the
    /// count out rather than saying "0 friends" (nightly review, 2026-11-10). It fills in on the
    /// next visit or a pull to refresh.
    private func loadDeskFollowSets() async {
        guard AppInfo.is17, isSelf, let uid = auth.currentUser?.id else { return }
        let following = await feed.loadFollowing(userId: uid)
        let followers = await feed.loadFollowers(userId: uid)
        if following && followers { deskFollowSetsLoaded = true }
    }

    /// Mutual follows: 1.7's friends. Known for your own page only (your follow sets are loaded).
    private var deskFriendCount: Int? {
        // The last known graph counts too (`SocialGraphCache`), so a launch shows the number
        // straight away rather than "Friends" until both reads land.
        guard isSelf, deskFollowSetsLoaded || feed.followSetsKnown else { return nil }
        return feed.followingIds.intersection(feed.followerIds).count
    }

    /// 1.7's page header (Blend 1, 4a and 4b; Blend 4, 12d): avatar left, the name in Caslon,
    /// the handle and friends under it, the one chosen seal on the right. Your page: the friend count
    /// opens Friends, the seal opens Seals, Edit page is the bar's pencil. Someone else's: Add
    /// friend or Requested over their photos, Friends by the handle.
    private func deskPageHeader(topInset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // The page scrolls under the bar, so this clears it; the name row then sits just
            // under the bar's glyphs rather than a whole bar's height below them.
            Color.clear.frame(height: max(0, topInset - 14))
            HStack(spacing: 16) {
                Button { if avatarURL != nil { showAvatarViewer = true } } label: {
                    Circle()
                        .fill(accent)
                        .frame(width: 64, height: 64)
                        .overlay {
                            if let avatarURL {
                                CachedImage(url: avatarURL, maxPixel: 200, cacheKey: profile?.avatarPath) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                            } else {
                                Text(String((profile?.username ?? (isSelf ? auth.currentUser?.username : nil) ?? "").prefix(1)).uppercased())
                                    .font(DeskType.serif(26, relativeTo: .title))
                                    .foregroundStyle(Color(white: 0.1))
                            }
                        }
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Profile photo")
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile?.name ?? (isSelf ? auth.currentUser?.displayName ?? auth.currentUser?.username : nil) ?? " ")
                        .font(DeskType.serif(26, relativeTo: .title))
                        .redacted(reason: profile == nil && !(isSelf && auth.currentUser?.username != nil) ? .placeholder : [])
                        .foregroundStyle(FlimTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    HStack(spacing: 0) {
                        Text(profile?.handle ?? (isSelf ? auth.currentUser?.username.map { "@\($0)" } : nil) ?? "@ ")
                            .flimFont(14, relativeTo: .subheadline)
                            .foregroundStyle(FlimTheme.textSecondary)
                            .lineLimit(1)
                        // Your friends open from their count (owner, 2026-11-15: the Friends
                        // button said the same thing twice).
                        if isSelf {
                            Text(" · ")
                                .flimFont(14, relativeTo: .subheadline)
                                .foregroundStyle(FlimTheme.textSecondary)
                            Button { Haptics.tap(); showDeskFriends = true } label: {
                                HStack(spacing: 2) {
                                    Text(deskFriendCount.map { "\($0) friend\($0 == 1 ? "" : "s")" } ?? "Friends")
                                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                                }
                                .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                                .foregroundStyle(FlimTheme.textPrimary)
                                .lineLimit(1)
                                .fixedSize()
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, -13)
                            .accessibilityLabel("Friends")
                            .accessibilityValue(deskFriendCount.map { "\($0)" } ?? "")
                        }
                        // Friends, said quietly beside the handle rather than as a big button in
                        // the middle of the page (owner, 2026-11-14). A tap offers Remove friend,
                        // so it can't be undone by accident.
                        if !isSelf, !isBlocked, isFollowing, followsMe {
                            Text(" · ")
                                .flimFont(14, relativeTo: .subheadline)
                                .foregroundStyle(FlimTheme.textSecondary)
                            Menu {
                                Button(role: .destructive) { toggleFollow() } label: {
                                    Label("Remove friend", systemImage: "person.badge.minus")
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                    Text("Friends")
                                }
                                .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                                .foregroundStyle(FlimTheme.ink(accent))
                                .fixedSize()
                            }
                            .accessibilityLabel("Friends")
                            .accessibilityHint("Shows the option to remove them as a friend")
                        }
                    }
                }
                Spacer(minLength: 8)
                if isSelf {
                    // Your one seal opens Seals, with the red dot when one is new (owner,
                    // 2026-11-15: the Seals button was the seal said twice). With no seal on the
                    // page there is no placeholder glyph (Blend 5b, 5c), only the Seals pill.
                    Button { openSeals() } label: {
                        Group {
                            if let seal = displayedBadges.first {
                                DeskSeal(badge: seal, signupNumber: profile?.signupOrdinal, size: 60)
                            } else {
                                DeskPill("Seals", style: .box, small: true)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if unseenBadgeCount > 0 {
                                Circle()
                                    .fill(FlimTheme.newRed)
                                    .frame(width: 9, height: 9)
                                    .background(Circle().fill(FlimTheme.bg).frame(width: 13, height: 13))
                                    .offset(x: displayedBadges.isEmpty ? 2 : 0, y: displayedBadges.isEmpty ? -2 : 0)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Seals")
                    .accessibilityValue(ownSealSpokenValue)
                } else if let seal = displayedBadges.first, !isBlocked {
                    // Their one seal, pressed into the page (Blend 5b, part 4); a tap opens its
                    // card: their line and date, never their name, then where you stand on it.
                    Button { openTheirSeal(seal) } label: {
                        DeskSeal(badge: seal, signupNumber: profile?.signupOrdinal, size: 56)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens its card")
                }
            }
            if !isSelf && !isBlocked && followsMe && !isFollowing {
                Text("Wants to be friends")
                    .flimFont(12, weight: .semibold, relativeTo: .caption)
                    .foregroundStyle(FlimTheme.textSecondary)
            }
            if let bio = profile?.bio, !bio.isEmpty {
                Text(bio)
                    .flimFont(14, relativeTo: .subheadline)
                    .foregroundStyle(FlimTheme.textSecondary)
            }
            if isSelf {
                FirstVisitLine(surface: .profile)
            } else if !isBlocked, !(isFollowing && followsMe), !gridPosts.isEmpty {
                // Add friend or Requested: an action, so a button. Friends lives by the handle.
                // Only over a page of photos: with none, the locked note below carries the one
                // button (owner, 2026-11-14: two Add friend buttons on a stranger's page).
                let state = FeedService.FollowRelationship.deskState(following: isFollowing, followsMe: followsMe)
                Button { toggleFollow() } label: {
                    DeskPill(FeedService.FollowRelationship.deskLabel(state, followsMe: followsMe),
                             systemImage: state == .add ? "person.badge.plus" : (state == .friends ? "checkmark" : nil),
                             style: state == .add ? .solid : .box)
                }
                .disabled(followBusy)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 24)
    }

    private func v1PageHeader(topInset: CGFloat) -> some View {
        VStack(spacing: 12) {
            // Cover banner extends up behind the nav bar (topInset), so the back/gear overlap it.
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(FlimTheme.bgElevated)
                    .frame(height: 150 + topInset)
                    .overlay {
                        if let coverURL {
                            CachedImage(url: coverURL, maxPixel: 1000, cacheKey: coverPath) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                        }
                    }
                    // Darken the top (under the status bar) + fade into the page at the bottom,
                    // with EXPLICIT stops so there is a real band of untouched photograph between
                    // the two.
                    //
                    // Three bare colours spaced themselves evenly, which put "clear" at exactly the
                    // halfway line: the top half was progressively darkened and the bottom half
                    // progressively swallowed, so the cover was only ever at full strength along a
                    // single hairline and every photo read as washed out. The scrim also did not
                    // need to be that broad. The back and gear buttons carry their own circular
                    // scrims, so the only thing genuinely relying on this is the status bar text
                    // across the top few points.
                    .overlay(LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.5), location: 0),
                            .init(color: .clear,              location: 0.30),
                            .init(color: .clear,              location: 0.62),
                            .init(color: FlimTheme.bg,        location: 1.0),
                        ],
                        startPoint: .top, endPoint: .bottom))
                    .clipped()
                // Earned badges flank the avatar, two per side at most: see `ProfileBadgeFlank`
                // for how an odd count is split so neither side ever reads as a stray, empty gap.
                // Both `isSelf` and a stranger's profile pass the exact same `displayedBadges`
                // list here, there is no wider "everything you've earned" view left on this page,
                // that now lives only in `BadgePickerSheet`.
                //
                // Each column is an OVERLAY on the avatar's own frame, not a sibling in a shared
                // HStack: a shared HStack centres the whole row as a group, so a single badge on
                // one side (nothing opposite it) visibly shoves the avatar off-centre, worse the
                // wider that one label is. See `AvatarBadgeFlanking` for why an overlay keeps the
                // avatar's centre fixed regardless of badge count or label width.
                AvatarBadgeFlanking(leftBadges: badgeFlanks.left, rightBadges: badgeFlanks.right,
                                    liftedBadgeId: shownBadge?.id,
                                    onBadgeTap: { badgeTapped($0) }) {
                    Button { if avatarURL != nil { showAvatarViewer = true } } label: {
                        avatarCircle
                    }
                    .buttonStyle(.plain)
                }
                .offset(y: 44)
            }
            .padding(.bottom, 44)

            VStack(spacing: 4) {
                Text(profile?.name ?? "…")
                    .flimFont(22, weight: .light, relativeTo: .title3).foregroundStyle(FlimTheme.textPrimary)
                // The handle stays visually centered; the signup number is pinned to the
                // trailing edge of the same row instead of its own line, quiet enough that it
                // reads like an edge number on film stock rather than a second headline.
                //
                // This row is also the badge swap-in's target: tap a pill and the whole line
                // (handle AND number together) gives way to that badge's explanation, then
                // returns. Both layers are permanently in the tree at the same single-line text
                // size, so the ZStack's height is identical whichever is visible and the page
                // below never shifts. The old design was a popover anchored to the pill, which
                // sat exactly on top of the name it was annotating.
                //
                // ONE line is a copy constraint, not a layout accident: `BadgeSwapLineTests`
                // fails the build if any badge's explanation cannot fit here at full size, so
                // new copy gets shortened rather than the layout getting taller. Two earlier
                // attempts to solve it in layout instead (scaling the longest copy to 0.52, then
                // reserving a two-line box) each produced their own bug on device, an illegible
                // squint and then a handle drifting away from its name.
                ZStack {
                    ZStack {
                        Text(profile?.handle ?? "@…")
                            .flimFont(13, relativeTo: .subheadline).foregroundStyle(FlimTheme.textTertiary)
                        if let number = identity?.signupNumber {
                            HStack {
                                Spacer()
                                FrameNumberLabel(number: number)
                            }
                        }
                    }
                    .opacity(handleLineVisible ? 1 : 0)
                    .offset(y: handleLineVisible || reduceMotion ? 0 : 4)
                    badgeSwapLine
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
                // A transparency disclosure, not a vanity badge: FLIM's feed is private and
                // follow-gated, so this literally means "this person can see what you post".
                // Neutral tone/colour on purpose, it isn't a stat to be proud of.
                if !isSelf && !isBlocked && FeedService.FollowRelationship.showsFollowsYouBadge(followsMe: followsMe) {
                    Text("Follows you")
                        .flimFont(11, weight: .medium, relativeTo: .caption)
                        .foregroundStyle(FlimTheme.textTertiary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
            }

            if let bio = profile?.bio, !bio.isEmpty {
                Text(bio)
                    .flimFont(14, relativeTo: .subheadline).foregroundStyle(FlimTheme.textSecondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 40)
            }

            // The only place left on the profile that announces a new badge: the badges
            // themselves no longer animate in here (this page shows just the two a stranger
            // sees, and a newly earned badge may not even be among them). Tapping through opens
            // the picker, the one place the full collection — and the actual reveal — lives; see
            // `BadgePickerSheet`.
            if isSelf, unseenBadgeCount > 0 {
                Button {
                    Haptics.tap()
                    presentSealsSheet()
                } label: {
                    // Singular stays wordless rather than "1 new badge to see": a leading "1"
                    // reads as a counter on something that is really an invitation. Past one, the
                    // number is worth saying, because how many are waiting changes whether you
                    // open it now or later.
                    Label(unseenBadgeCount == 1
                          ? "New badge to see"
                          : "\(unseenBadgeCount) new badges to see",
                          systemImage: "sparkles")
                        .flimFont(12, weight: .semibold, relativeTo: .caption)
                        .foregroundStyle(FlimTheme.ink(accent))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .expandTapTarget(by: 8)   // visual pill is ~28pt tall, +8 either side = 44
            }

            HStack(spacing: 26) {
                // A page you do not follow shows only the posts you are tagged in, so a count of
                // those would read as how much this person has posted. Not known, not guessed.
                stat(statsKnown && (isSelf || isFollowing) ? "\(sharedCount)" : "–", "posted")
                Button { followList = .followers } label: { stat(statsKnown ? "\(followers)" : "–", "followers") }
                Button { followList = .following } label: { stat(statsKnown ? "\(following)" : "–", "following") }
            }

            // One sentence, once, on your OWN page only, for a brand-new account: see
            // NewAccountIntro. A stranger's page needs no introduction to itself.
            if isSelf {
                FirstVisitLine(surface: .profile)
                    .multilineTextAlignment(.center)
            }

            // No follow affordance on a blocked account, the dedicated blocked-state panel
            // below (with its own Unblock) replaces it.
            if !isSelf && !isBlocked {
                Button { toggleFollow() } label: {
                    Text(FeedService.FollowRelationship.buttonLabel(following: isFollowing, followsMe: followsMe))
                        .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(isFollowing ? .white : .black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(isFollowing ? Color.white.opacity(0.12) : accent, in: Capsule())
                        .overlay(Capsule().strokeBorder(isFollowing ? Color.white.opacity(0.2) : .clear, lineWidth: 1))
                }
                .disabled(followBusy)
                .padding(.horizontal, 40)
                .padding(.top, 2)
            } else if isSelf {
                // Editing your identity happens here, on your profile, not inside the settings
                // sheet. Invite friends sits beside it as the accent action, since bringing your
                // circle in is the point of an invite-only app.
                HStack(spacing: 10) {
                    Button { showEditProfile = true } label: {
                        Text("Edit profile")
                            .flimFont(14, weight: .semibold, relativeTo: .subheadline).foregroundStyle(FlimTheme.textPrimary)
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .background(Color.white.opacity(0.12), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
                    }
                    // Carries the COUNT once it is known, because a number on the profile is what
                    // makes the scarcity real rather than a rule you discover after tapping. It
                    // falls back to a plain "Invite" while the read is in flight and for an
                    // account with an unlimited allowance, where there is no honest number.
                    Button { showInvite = true } label: {
                        Label(InviteCopy.inviteButton(for: inviteQuota), systemImage: "person.badge.plus")
                            .flimFont(14, weight: .semibold).foregroundStyle(.black)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .background(accent, in: Capsule())
                    }
                }
                .padding(.horizontal, 40)
                .padding(.top, 2)
            }
        }
    }

    private var avatarCircle: some View {
        Circle()
            .fill(accent.opacity(0.18))
            .frame(width: 88, height: 88)
            .overlay {
                if let avatarURL {
                    CachedImage(url: avatarURL, maxPixel: 220, cacheKey: profile?.avatarPath) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                } else {
                    Text(String((profile?.username ?? "?").prefix(1)).uppercased())
                        .flimFont(32, weight: .thin, relativeTo: .title3).foregroundStyle(FlimTheme.ink(accent))
                }
            }
            .clipShape(Circle())
            .overlay(Circle().stroke(FlimTheme.bg, lineWidth: 4))
            .overlay(Circle().stroke(accent.opacity(0.5), lineWidth: 1))
    }

    /// What the "new badges to see" pill may show, given what the page knows locally.
    ///
    /// The server's count races the picker. Dismissing the picker marks every badge seen, but
    /// that write and this page's reloads are separate round trips, and any reload whose read
    /// predates the mark carries the old count. While the picker is up, and for the window after
    /// it closes (`badgesLocallySeenUntil`), the count is clamped to zero: the page KNOWS those
    /// badges are seen or about to be, and local knowledge outranks a stale read.
    private func unseenBadgeCount(from fetched: Int) -> Int {
        // 1.7.1: a new seal stays new until its own card opens; see `onChange(of: showBadgePicker)`.
        if AppInfo.is17 { return fetched }
        if showBadgePicker { return 0 }
        if let until = badgesLocallySeenUntil, Date() < until { return 0 }
        return fetched
    }

    // MARK: - Seals (1.7.1)

    /// What VoiceOver says after "Seals" on your page: the seal that's on it, and whether one is
    /// new.
    private var ownSealSpokenValue: String {
        var parts: [String] = []
        if let seal = displayedBadges.first { parts.append("\(seal.kind.label) is on your page") }
        if unseenBadgeCount > 0 { parts.append("new seal to see") }
        return parts.joined(separator: ", ")
    }

    /// Your seal (or the Seals pill) opens Seals: the sheet, or on the Duo's open display the
    /// list docked left of the fold (Blend 5, 1d).
    private func openSeals() {
        Haptics.tap()
        guard docksMonths else { presentSealsSheet(); return }
        dockedSeals = makeSealsDrawer(loading: true)
    }

    /// A live drawer of your seals, saves reloading the page.
    private func makeSealsDrawer(loading: Bool) -> SealsDrawer {
        let drawer = SealsDrawer.live(auth: auth, feed: feed, signupNumber: profile?.signupOrdinal)
        drawer.onSaved = { Task { await load() } }
        if loading { Task { await drawer.load() } }
        return drawer
    }

    /// The Seals sheet, on a drawer the page holds (`handedOffSeals`) so unfolding the Duo can
    /// dock it. 1.6's picker has no drawer.
    private func presentSealsSheet() {
        if AppInfo.is17 { handedOffSeals = makeSealsDrawer(loading: true) }
        showBadgePicker = true
    }

    private func closeDockedSeals() {
        dockedSeals = nil
        Task { await load() }
    }

    /// The seal beside someone else's name opens its card at once with their half; where you
    /// stand on it (you hold it too, or your progress) follows when it has been read.
    private func openTheirSeal(_ seal: ProfileBadge) {
        Haptics.tap()
        let subject = SealCardSubject(kind: seal.kind, signupNumber: profile?.signupOrdinal,
                                      owner: .theirs(earnedAt: seal.earnedAt, viewer: .loading))
        if deskLayout == .open {
            dockedSealCard = subject
        } else {
            presentSealCover(subject)
        }
        Task {
            let viewer = await viewerStanding(on: seal.kind)
            let filled = SealCardSubject(kind: seal.kind, signupNumber: subject.signupNumber,
                                         owner: .theirs(earnedAt: seal.earnedAt, viewer: viewer))
            if coverSealCard?.id == subject.id { coverSealCard = filled }
            if dockedSealCard?.id == subject.id { withAnimation(.easeInOut(duration: 0.2)) { dockedSealCard = filled } }
        }
    }

    /// Presents someone else's seal card over the screen without the system's slide.
    private func presentSealCover(_ subject: SealCardSubject) {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { coverSealCard = subject }
    }

    /// Whether you hold a seal too, or how far along you are on it. Read when a card opens, never
    /// with the page: most visits never tap the seal. A failed read says nothing about you
    /// (`.unknown`), never "your progress" on data it doesn't have.
    private func viewerStanding(on kind: ProfileBadgeKind) async -> SealCardSubject.Viewer {
        guard let uid = auth.currentUser?.id else { return .unknown }
        async let mine = feed.fetchProfileBadgesIfLoaded(uid)
        async let progress = feed.fetchOwnSealProgressIfLoaded()
        guard let held = await mine else { return .unknown }
        if held.contains(where: { $0.kind == kind }) { return .holds }
        guard let progress = await progress else { return .unknown }
        return .working(progress[kind.rawValue])
    }

    // MARK: - Badge swap-in

    /// The line that takes the handle's place while a badge is explaining itself.
    ///
    /// Renders from `lastShown`, never from `shownBadge`: during a revert the model is already
    /// nil (that is what drops the pill and undims its siblings) while this text is still fading
    /// out, and it must keep fading out as the SAME words. Present in the tree even before any
    /// tap, at zero opacity, so showing it never inserts a view mid-animation.
    private var badgeSwapLine: some View {
        let kind = lastShown?.kind
        let text = kind.map { "\($0.emoji) \($0.explanation)" } ?? ""
        return Text(text)
            .flimFont(BadgeSwapMetrics.pointSize, relativeTo: .footnote)
            .lineLimit(1)
            .minimumScaleFactor(BadgeSwapMetrics.minimumScale)
            .foregroundStyle(kind.map { badgeSwapColor(for: $0) } ?? .clear)
            // The 250ms in-place crossfade for tap-another-pill and for the second beat: the
            // words and colour trade without the layer itself moving.
            .contentTransition(.opacity)
            .opacity(badgeLineVisible ? 1 : 0)
            .offset(y: badgeLineVisible || reduceMotion ? 0 : -3)
            // Sharpening in from a slight blur is the film-develop cue, deliberate, and dropped
            // wholesale under Reduce Motion.
            .blur(radius: badgeLineVisible || reduceMotion ? 0 : 2)
            .allowsHitTesting(false)
    }

    /// The swapped line's colour: the metal the badge is struck from, or the viewer's accent for
    /// the accent rung. Founding and gold share the LIGHT gold, not the mid gold the pill
    /// gradient uses, because 13pt text against the near-black page needs the brighter cut of
    /// the same metal to stay legible.
    private func badgeSwapColor(for kind: ProfileBadgeKind) -> Color {
        switch kind.tier {
        case .founding, .gold: return FlimTheme.badgeGoldLight
        case .silver:          return FlimTheme.badgeSilver
        case .bronze:          return FlimTheme.badgeBronze
        case .accent:          return accent
        }
    }

    private func badgeTapped(_ badge: ProfileBadge) {
        // VoiceOver gets the words and none of the theatre: a timed visual swap a screen-reader
        // user cannot see would just be state churn under their focus. The pill's own hint
        // already carries the explanation; activating announces it and nothing else happens.
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: badge.kind.explanation)
            return
        }
        if let current = shownBadge {
            if current.id == badge.id {
                // Same pill: dismiss early. Revert now, clock cancelled.
                swapRevertTask?.cancel()
                revertSwap()
            } else {
                // Other pill: trade the words and colour in place, no bounce back to the handle
                // in between. The lift and dim move to the new pill on the shared spring via
                // `shownBadge`; the clock starts over for the new badge.
                withAnimation(.easeInOut(duration: 0.25)) {
                    shownBadge = badge
                    lastShown = badge
                }
                scheduleSwapRevert()
            }
            return
        }
        shownBadge = badge
        lastShown = badge
        if reduceMotion {
            withAnimation(.easeInOut(duration: 0.3)) {
                handleLineVisible = false
                badgeLineVisible = true
            }
        } else {
            withAnimation(.easeInOut(duration: 0.3)) { handleLineVisible = false }
            withAnimation(.easeOut(duration: 0.45).delay(0.1)) { badgeLineVisible = true }
        }
        scheduleSwapRevert()
    }

    /// The clock. 2.75s from the tap covers the show (the IN beat lands at 0.55s) plus the 2.2s
    /// hold, then the revert runs.
    ///
    /// One beat, deliberately. A second beat used to follow for a badge the viewer did not hold:
    /// the line crossfaded from the explanation to `howToEarn`. It was cut on 2026-08-21 because
    /// it turned one clear sentence about the person whose profile you are on into two, and the
    /// second one was about YOU. The place to learn how to earn a badge is the picker, which
    /// prints `howToEarn` plainly and is still the only surface that does.
    private func scheduleSwapRevert() {
        swapRevertTask?.cancel()
        swapRevertTask = Task {
            try? await Task.sleep(for: .seconds(2.75))
            guard !Task.isCancelled else { return }
            revertSwap()
        }
    }

    /// The full revert, deliberately the slowest beat: the page settling back matters more than
    /// it snapping back. `shownBadge` clears on the pills' own shared spring so the lift and the
    /// sibling dim let go together; `lastShown` is left alone so the departing words stay THESE
    /// words all the way out.
    private func revertSwap() {
        withAnimation(ProfileBadgePill.spring) { shownBadge = nil }
        if reduceMotion {
            withAnimation(.easeInOut(duration: 0.3)) {
                badgeLineVisible = false
                handleLineVisible = true
            }
        } else {
            withAnimation(.easeInOut(duration: 0.6)) { badgeLineVisible = false }
            withAnimation(.easeInOut(duration: 0.55).delay(0.12)) { handleLineVisible = true }
        }
    }

    /// Scroll or navigation: the explanation must not ride down the page or linger behind a
    /// pushed view, so everything settles in one plain fade with no travel.
    private func dismissSwapInstantly() {
        guard shownBadge != nil || badgeLineVisible else { return }
        swapRevertTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            shownBadge = nil
            badgeLineVisible = false
            handleLineVisible = true
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).flimFont(16, weight: .medium, relativeTo: .body).foregroundStyle(FlimTheme.textPrimary)
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.28), value: value)
            Text(label).flimFont(11, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
        }
    }

    private func monthSection(label: String, posts: [Post]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(label.uppercased())
                    .flimFont(12, weight: .medium, relativeTo: .caption).tracking(2)
                    .foregroundStyle(FlimTheme.textSecondary)
                Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            }
            .padding(.horizontal, 16)

            // Film, not a grid: rows of frames on a perforated road, the way the Darkroom
            // reads. The month is the strip, so a month of eight photographs ends its last
            // strip after two frames rather than ruling a line out to the margin.
            FilmStripGrid(items: posts) { post in
                Group {
                    if let author = profile {
                        // DO NOT add a zoom transition here. This grid opened the wrong photo
                        // through four attempted fixes, and the only thing the broken versions
                        // ever had in common was the `matchedTransitionSource` +
                        // `navigationTransition(.zoom:)` pair added on top of this link. Three
                        // different navigation forms were tried underneath it (eager destination,
                        // value-based, item-based) and every one misbehaved while those two
                        // modifiers were present: it pushed the detail view built for a
                        // previously-opened post, carrying that instance's state, so a tap could
                        // land on the earlier photo already showing its full-screen viewer.
                        //
                        // This is the plain push the screen shipped with and used correctly for
                        // the app's entire life before that commit. The zoom is a cosmetic upgrade
                        // and was not worth the cost; the Darkroom and roll grids still have
                        // theirs, and they are fine because they present via fullScreenCover(item:)
                        // rather than a navigation push.
                        NavigationLink { PostDetailView(item: FeedItem(post: post, author: author)) } label: {
                            PostThumb(path: post.displayPath, resolvedURL: postThumbURLs[post.displayPath])
                        }
                        .buttonStyle(.plain)
                        .modifier(OwnPostSpotlightMenu(post: post, isSelf: isSelf,
                                                       presentFirstTime: { spotlightFirstTimePost = $0 },
                                                       confirmTakeOut: { spotlightTakeOutPost = $0 }))
                    }
                }
            }
            .padding(.horizontal, 3)
        }
    }

    /// Twelve shimmer frames on the same perforated road `monthSection` draws, so the page does
    /// not reflow when the real posts replace it. Twelve is four full strips, which means the
    /// skeleton never shows a SHORT last strip and so never promises a month that ends where this
    /// one happens to.
    private var skeletonGrid: some View {
        FilmStripGrid(items: (0..<12).map(SkeletonFrame.init)) { _ in
            Color.clear
                .aspectRatio(FlimTheme.frameAspect, contentMode: .fit)
                .overlay { ShimmerPlaceholder(cornerRadius: 3) }
        }
        .padding(.horizontal, 3)
    }

    /// `FilmStripGrid` lays out identified items; the skeleton has none, so this stands in.
    private struct SkeletonFrame: Identifiable { let id: Int }

    /// What a page you can't see yet says above its one button. With a SPOTLIGHT shelf above,
    /// some of their photos are already on screen, so it's "the rest".
    private var lockedLine: String {
        let rest = spotlightWeeks.isEmpty ? "their photos" : "the rest of their photos"
        guard AppInfo.is17 else { return "Follow \(profile?.handle ?? "them") to see \(rest)." }
        let name = profile?.handle ?? "them"
        if isFollowing { return "Requested. You'll see \(rest) when \(name) adds you back." }
        if followsMe { return "Add \(name) back to see \(rest)." }
        return "Add \(name) as a friend to see \(rest)."
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            if !isSelf && !seesTheirPosts {
                // Posts are readable by followers (2026-09-13), by friends only in 1.7. The server
                // returns nothing here until then, so say what it takes rather than "No posts yet".
                Image(systemName: "eye.slash")
                    .font(.system(size: 26, weight: .ultraLight)).foregroundStyle(FlimTheme.textTertiary)
                Text(lockedLine)
                    .flimFont(14, relativeTo: .subheadline).foregroundStyle(FlimTheme.textSecondary)
                    .multilineTextAlignment(.center)
                FollowButton(userId: userId)
                    .padding(.top, 4)
            } else {
                Image(systemName: "square.stack.3d.up.slash")
                    .font(.system(size: 26, weight: .ultraLight)).foregroundStyle(FlimTheme.textTertiary)
                Text(isSelf ? "You haven't posted anything yet" : "No posts yet")
                    .flimFont(14, relativeTo: .subheadline).foregroundStyle(FlimTheme.textTertiary)
                // Every other empty state in the app offers the next thing; this one did not
                // (engineering audit, 2026-09-19). Your own page's next thing is a photo.
                if isSelf {
                    Button {
                        Haptics.tap()
                        NotificationCenter.default.post(name: .openCamera, object: nil)
                    } label: {
                        Label("Take a shot", systemImage: "camera.aperture")
                            .flimFont(14, weight: .medium, relativeTo: .subheadline)
                            .foregroundStyle(FlimTheme.ink(accent))
                            .padding(.horizontal, 20)
                            .frame(minHeight: 44)
                            .overlay(Capsule().strokeBorder(FlimTheme.ink(accent), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                }
            }
        }
        .padding(.top, 40)
        .padding(.horizontal, 32)
    }

    /// Replaces the post grid + follow affordance for a blocked account, mirrors
    /// BlockedUsersSheet's language and Unblock pill so the undo path stays consistent.
    private var blockedState: some View {
        VStack(spacing: 10) {
            Image(systemName: "hand.raised.slash")
                .font(.system(size: 26, weight: .ultraLight)).foregroundStyle(FlimTheme.textTertiary)
            Text("You blocked \(profile?.handle ?? "this account")")
                .flimFont(15, weight: .medium, relativeTo: .body).foregroundStyle(FlimTheme.textPrimary)
            Text("You won't see their posts, and they won't see yours.")
                .flimFont(13, relativeTo: .subheadline).foregroundStyle(FlimTheme.textTertiary)
                .multilineTextAlignment(.center).padding(.horizontal, 40)
            Button {
                guard let uid = auth.currentUser?.id else { return }
                Haptics.tap()
                Task { await feed.unblock(userId, from: uid) }
            } label: {
                Text("Unblock")
                    .flimFont(13, weight: .semibold, relativeTo: .subheadline).foregroundStyle(.black)
                    .padding(.horizontal, 18).padding(.vertical, 9)
                    .background(accent, in: Capsule())
            }
            // About 34 tall: 5 either side makes 44 without changing the pill.
            .expandTapTarget(by: 5)
            .padding(.top, 6)
        }
        .padding(.top, 40)
    }

    private var monthlySections: [(key: String, posts: [Post])] {
        let cal = Calendar.current
        let groups = Dictionary(grouping: gridPosts) { cal.dateComponents([.year, .month], from: $0.takenAt) }
        return groups.keys
            .sorted { ($0.year ?? 0, $0.month ?? 0) > ($1.year ?? 0, $1.month ?? 0) }
            .compactMap { comp in
                guard let date = cal.date(from: comp) else { return nil }
                let label = date.formatted(.dateTime.month(.wide).year())
                return (label, (groups[comp] ?? []).sorted { $0.takenAt > $1.takenAt })
            }
    }

    private func load() async {
        // The app usually already knows who this is: the feed unit or tag the tap came from
        // carries the whole profile. Seeding it paints the real handle, name and avatar
        // initial in the first frame, and the avatar's signed URL is almost always already
        // in the session cache (the feed's little band avatar signed the same path), so the
        // picture itself follows immediately rather than after four racing fetches.
        if profile == nil, let known = feed.knownProfile(id: userId) {
            profile = known
            if let path = known.avatarPath { avatarURL = await feed.signedURL(for: path) }
        }
        // Stale-while-revalidate for the stats row: the last counts this session saw go on
        // screen in the FIRST frame, before a single round trip, and the fetches below quietly
        // correct anything that moved. Without this, every visit flashed 0 / 0 / 0 while four
        // requests raced back, which read as the page forgetting who you are.
        if sharedCount == 0, followers == 0, following == 0,
           let cached = feed.profileStatsCache[userId] {
            (sharedCount, followers, following) = cached
            statsKnown = true
        }
        // Same contract for the grid itself: paint the posts this session last saw here in the
        // first frame (their images are already in DiskImageCache, so the whole page appears at
        // once), then let the fetch below quietly reconcile. Deliberately NOT a skip-if-cached:
        // the fetch still runs every visit, because visibility can change with no new post.
        if posts.isEmpty, let cachedPosts = feed.profilePostsCache[userId] {
            posts = cachedPosts
            // Fire-and-forget: this must not delay the `async let`s kicked off right after it.
            Task { await mintThumbURLs(for: cachedPosts) }
        }
        // Captured before any `await` below so the one write it guards (`effectiveDisplayedBadgeIds`,
        // see below) can't land after an account switch mid-flight: this is a pure read with
        // nothing else in this function to protect for correctness, so nothing else here needs it.
        let epoch = AccountEpoch.current
        async let p = feed.fetchProfile(id: userId)
        async let ps = feed.fetchUserPosts(userId: userId)
        async let fr = feed.followerCount(userId)
        async let fg = feed.followingCount(userId)
        async let bd = feed.fetchProfileBadges(userId)
        // Own profile only, one more round trip alongside everything else here rather than a
        // serial follow-up; see `displayedBadges` for how it turns into the actual four shown.
        async let eb: [String]? = {
            guard isSelf else { return nil }
            return await feed.fetchOwnEffectiveDisplayedBadgeIds()
        }()
        // Own profile only, backs the small "new badge" pill; see `unseenBadgeCount`. Cheap and
        // idempotent to re-check on every load (pull-to-refresh, a sheet's `onDismiss`), unlike
        // the old per-stamp reveal this replaced, there's no animation-timing state here to
        // protect from being refetched mid-flight.
        async let ub: Int = {
            guard isSelf else { return 0 }
            return await feed.fetchOwnUnseenBadgeIds().count
        }()
        profile = await p
        // nil is a FAILED fetch (see `fetchUserPosts`): keep whatever the grid is showing,
        // cached or empty, rather than collapsing it into "no posts yet". Mirrors loadFeed's
        // leave-in-place rule for a failed refresh.
        if let fetchedPosts = await ps {
            // Not following: the only grid posts left are the ones you are tagged in, and
            // those are known before the grid is shown so a chosen frame never flashes in it.
            if !isSelf, !seesTheirPosts, let uid = auth.currentUser?.id {
                taggedInPostIds = await feed.postIdsTagging(uid, in: fetchedPosts.map(\.id))
            }
            posts = fetchedPosts
            // Epoch-guarded because this cache is on the shared service and outlives this view:
            // a fetch that lands after an account switch must not seed the next account's pages.
            if AccountEpoch.isCurrent(epoch) { feed.profilePostsCache[userId] = fetchedPosts }
            await mintThumbURLs(for: gridPosts)
            // Your own page: what the long-press Spotlight item reads for this week's frames.
            if isSelf, let uid = auth.currentUser?.id {
                Task { await feed.loadSpotlightMenuInputs(for: fetchedPosts, userId: uid) }
            }
        }
        followers = await fr
        following = await fg
        sharedCount = gridPosts.count
        statsKnown = true
        // Guarded like the posts cache: the shared count now depends on who is looking (a page
        // you do not follow counts only the posts you are tagged in), so a load that lands after
        // an account switch must not seed the next account's view of this page.
        if AccountEpoch.isCurrent(epoch) { feed.profileStatsCache[userId] = (sharedCount, followers, following) }
        let badges = await bd
        let unseen = await ub
        let effectiveIds = await eb
        // Guarded on its own, unlike the writes below it: an account switch mid-flight must not
        // let a stale account's resolved badge order land on the new account's profile. Nothing
        // else in this function reads `effectiveDisplayedBadgeIds` afterward, so skipping the
        // write here (rather than returning early) is enough, the rest of `load()` still runs.
        // Animated because these writes reflow the header (pills swap, the "new badges" pill
        // comes or goes). They usually land while a sheet still covers the page, where animation
        // is moot; when one lands late, after the sheet is gone, easing beats popping.
        withAnimation(.easeInOut(duration: 0.25)) { unseenBadgeCount = unseenBadgeCount(from: unseen) }
        if AccountEpoch.isCurrent(epoch) {
            withAnimation(.easeInOut(duration: 0.25)) { effectiveDisplayedBadgeIds = effectiveIds }
        }
        // The signup number lives on the profile row itself and never depends on
        // `profile_badges`, so a profile still shows a clean number (and nothing else) if that
        // RPC fails, e.g. offline. An account with no number (the App Review account, which
        // holds no seat since 2026-09-29) still shows its badges, just without a number.
        if profile != nil {
            identity = ProfileIdentity(
                signupNumber: profile?.signupOrdinal,
                badges: badges
            )
        } else {
            identity = nil
        }
        if feed.followingIds.isEmpty, let uid = auth.currentUser?.id { await feed.loadFollowing(userId: uid) }
        if feed.followerIds.isEmpty, let uid = auth.currentUser?.id { await feed.loadFollowers(userId: uid) }
        // The set above can be a launch's cached copy, so check this one person against the
        // server: their request may have landed since (Add back, not Add friend).
        if !isSelf, let uid = auth.currentUser?.id { await feed.refreshFollowsMe(userId, me: uid) }
        if let uid = auth.currentUser?.id { await feed.loadBlocked(userId: uid) }
        if let path = profile?.avatarPath { avatarURL = await feed.signedURL(for: path) }
        // Recorded beside the URL because the cover has three possible sources; a cache key that
        // guessed wrong would file one source's bytes under another's name.
        // Cover = chosen cover, else the newest shared shot, else the avatar. The newest-shot
        // fallback uses cardPath (the ~1400px feed rendition), not storagePath (the full ~2048px
        // stored image): the cover renders at maxPixel 1000, so downloading the full file for it
        // is ~3x the bytes for no visible gain.
        if let cover = profile?.coverPath { coverURL = await feed.signedURL(for: cover); coverPath = cover }
        else if let newest = gridPosts.first?.cardPath { coverURL = await feed.signedURL(for: newest); coverPath = newest }
        else { coverURL = avatarURL; coverPath = profile?.avatarPath }
        loaded = true
    }

    /// One batched `signedURLs` call for the whole page's grid rather than one round trip per
    /// cell, mirroring `DayContactSheet`'s pattern. Only asks for paths not already resolved,
    /// so the cached-then-fetched double call in `load()` never re-signs the same object twice.
    private func mintThumbURLs(for posts: [Post]) async {
        let unresolved = Set(posts.map(\.displayPath)).subtracting(postThumbURLs.keys)
        guard !unresolved.isEmpty else { return }
        let resolved = await feed.signedURLs(for: Array(unresolved))
        for (path, url) in resolved { postThumbURLs[path] = url }
    }

    /// One batched call for every cover across the whole shelf, mirroring `mintThumbURLs`.
    private func mintChapterCoverURLs() async {
        let chosen = (chapterService.boxCoversByProfile[userId] ?? [:]).values
        let paths = Set(chapters.flatMap(\.coverPaths) + chosen).subtracting(chapterCoverURLs.keys)
        guard !paths.isEmpty else { return }
        let resolved = await feed.signedURLs(for: Array(paths))
        for (path, url) in resolved { chapterCoverURLs[path] = url }
    }

    /// Fetches the post first, like a `.post` push, so a frame that went away says so.
    private func openSpotlightFrame(_ frame: SpotlightFrame, weekKey: String) {
        guard openingSpotlightFrame == nil else { return }
        openingSpotlightFrame = frame.postId
        Task {
            let result = await feed.openSpotlightFrame(frame)
            openingSpotlightFrame = nil
            switch result {
            case .item(let item):
                spotlightRoute = SpotlightPostRoute(item: item, weekKey: weekKey)
            case .gone:
                Haptics.error()
                UndoCenter.shared.showNotice(SpotlightRefusal.gone)
            case .failed:
                Haptics.error()
                UndoCenter.shared.showNotice(SpotlightRefusal.openNetwork)
            }
        }
    }

    private func toggleFollow() {
        guard let uid = auth.currentUser?.id, !followBusy else { return }
        Haptics.tap()
        followBusy = true
        // Read once, before the write flips it optimistically.
        let wasFollowing = isFollowing
        Task {
            // The count only moves if the write landed: the service already reverts the BUTTON
            // on failure (via followingIds), and a count bumped unconditionally here drifted one
            // off from that reverted button until the next full load.
            let landed: Bool
            if wasFollowing {
                landed = await feed.unfollow(userId, from: uid)
                if landed { followers = max(0, followers - 1) }
            } else {
                landed = await feed.follow(userId, from: uid)
                if landed { followers += 1 }
            }
            followBusy = false
            // The button has already reverted; say so, the way `FollowButton` does.
            if !landed { Haptics.error() }
        }
    }
}

// MARK: - Post thumbnail

struct PostThumb: View {
    let path: String
    /// Minted once, batched, by the page's own `mintThumbURLs` for the whole grid at once. Nil
    /// for a straggler (a post that arrived after the batch already resolved), in which case
    /// this cell falls back to minting its own.
    var resolvedURL: URL? = nil
    @Environment(FeedService.self) private var feed
    @State private var fallbackURL: URL?

    private var url: URL? { resolvedURL ?? fallbackURL }

    var body: some View {
        Color.clear
            .aspectRatio(FlimTheme.frameAspect, contentMode: .fit)
            .overlay {
                if let url {
                    CachedImage(url: url, maxPixel: 400, cacheKey: path) { $0.resizable().scaledToFill() } placeholder: { ShimmerPlaceholder(cornerRadius: 3) }
                } else { ShimmerPlaceholder(cornerRadius: 3) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .task {
                guard resolvedURL == nil else { return }
                fallbackURL = await feed.signedURL(for: path)
            }
    }
}

// MARK: - Discover people

struct DiscoverPeopleView: View {
    @Environment(\.flimAccent) private var accent
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed
    @Environment(\.dismiss) private var dismiss

    @State private var sections: [FeedService.DiscoverSection] = []
    @State private var results: [UserProfile] = []
    @State private var searchText = ""
    @State private var loaded = false
    @State private var showInvite = false
    @State private var showJoinRoll = false
    /// The query the current `results` answer, and whether that request failed. "No one
    /// matches" is said only for the exact query that came back empty, never while a request is
    /// still in flight and never for a request that failed.
    @State private var answeredQuery = ""
    @State private var searchFailed = false
    @State private var searchGeneration = 0   // bumped by Try again to rerun the same query

    /// 1.7 pushes Find onto the screen it came from (Blend 2, 6k: a full screen with Back), so
    /// a person opened from it is full screen too; 1.6 keeps the sheet.
    var pushed = false

    private var searching: Bool { !searchText.isEmpty }
    private var searchSettled: Bool { searching && answeredQuery == searchText && !searchFailed }
    private var searchInFlight: Bool { searching && answeredQuery != searchText }

    var body: some View {
        if pushed {
            findContent.background(DeskGround()).deskPlainBack()
        } else {
            NavigationStack { findContent }.flimSheetSurface()
        }
    }

    private var findContent: some View {
            ZStack {
                VStack(spacing: 0) {
                    PeopleSearchField(query: $searchText, prompt: "Search by name or username")

                    if searching && searchFailed && answeredQuery == searchText {
                        Spacer()
                        VStack(spacing: 12) {
                            Text("Couldn't search right now.")
                                .flimFont(14, relativeTo: .subheadline).foregroundStyle(FlimTheme.textTertiary)
                            Button("Try again") { answeredQuery = ""; searchFailed = false; searchGeneration += 1 }
                                .flimFont(14, weight: .medium, relativeTo: .subheadline)
                                .foregroundStyle(FlimTheme.ink(accent))
                        }
                        .padding(40)
                        Spacer()
                    } else if searchInFlight && results.isEmpty {
                        Spacer()
                        ProgressView().tint(FlimTheme.textPrimary)
                        Spacer()
                    } else if searchSettled && results.isEmpty && AppInfo.is17 {
                        // Blend 2, 8g.
                        Spacer()
                        DeskEmptyState(title: "No one called “\(searchText)”.",
                                       message: "Check the spelling, or ask them for their username.") {
                            Button { showInvite = true } label: { DeskPill("Invite a friend to FLIM", style: .box) }
                        }
                        Spacer(); Spacer()
                    } else if searchSettled && results.isEmpty {
                        Spacer()
                        VStack(spacing: 12) {
                            Text("No one matches “\(searchText)”")
                                .flimFont(14, relativeTo: .subheadline).foregroundStyle(FlimTheme.textTertiary)
                                .multilineTextAlignment(.center)
                            Button { showInvite = true } label: {
                                Text("Invite them")
                                    .flimFont(14, weight: .medium, relativeTo: .subheadline)
                                    .foregroundStyle(FlimTheme.ink(accent))
                            }
                        }
                        .padding(40)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                if searching {
                                    ForEach(results) { profile in personLink(profile) }
                                } else {
                                    if AppInfo.is17 {
                                        // Blend 1, 4e: join a roll by code, then the invite.
                                        deskJoinRow
                                    }
                                    inviteRow
                                    if sections.isEmpty && loaded {
                                        Text("No one to suggest yet. Search by name, or invite someone you shoot with.")
                                            .flimFont(14, relativeTo: .subheadline)
                                            .foregroundStyle(FlimTheme.textTertiary)
                                            .padding(.horizontal, AppInfo.is17 ? 24 : 20).padding(.top, 24)
                                    }
                                    ForEach(sections) { section in
                                        sectionHeader(section.title)
                                        ForEach(section.profiles) { profile in personLink(profile) }
                                    }
                                }
                            }
                            .padding(.vertical, 8)
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .flimInlineTitle(AppInfo.is17 ? "Find" : "Find friends")
            .toolbarColorScheme(AppInfo.is17 ? nil : .dark, for: .navigationBar)
            .toolbar {
                if !pushed {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }.foregroundStyle(FlimTheme.textPrimary)
                    }
                }
            }
            .sheet(isPresented: $showInvite) { InviteSheet() }
            .sheet(isPresented: $showJoinRoll) { JoinRollView(initialCode: "") }
            .task {
                if let uid = auth.currentUser?.id {
                    await feed.loadFollowing(userId: uid)
                    await feed.loadFollowers(userId: uid)
                    await feed.loadBlocked(userId: uid)
                    sections = await feed.discoverSections(excluding: uid)
                }
                loaded = true
            }
            .task(id: "\(searchText)|\(searchGeneration)") {
                // Debounced server-side search so it scales past a scrollable list.
                let query = searchText
                guard !query.isEmpty else { results = []; answeredQuery = ""; searchFailed = false; return }
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let uid = auth.currentUser?.id else { return }
                let found = await feed.searchProfiles(query: query, excluding: uid)
                // Only the request for the query still on screen may answer it.
                guard !Task.isCancelled, query == searchText else { return }
                if let found { results = found; searchFailed = false } else { searchFailed = true }
                answeredQuery = query
            }
    }

    /// Why each group of people is here. Uppercase tracked caps, the same voice as the old
    /// single "SUGGESTED" header this replaces.
    @ViewBuilder
    private func sectionHeader(_ title: String) -> some View {
        if AppInfo.is17 {
            Text(title.uppercased())
                .font(DeskType.data(10.5)).tracking(1.7)
                .foregroundStyle(FlimTheme.textTertiary)
                .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 4)
        } else {
            Text(title.uppercased())
                .flimFont(11, weight: .medium, relativeTo: .caption).tracking(2)
                .foregroundStyle(FlimTheme.textTertiary)
                .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 2)
        }
    }

    /// 1.7: a roll code can be joined from Find as well as from Rolls (Blend 1, 4e).
    private var deskJoinRow: some View {
        Button { showJoinRoll = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "film.stack")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(FlimTheme.textPrimary)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(FlimTheme.surface))
                Text("Join a roll by code")
                    .flimFont(15, weight: .semibold, relativeTo: .body)
                    .foregroundStyle(FlimTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(FlimTheme.textTertiary)
            }
            .padding(.horizontal, 24).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func personLink(_ profile: UserProfile) -> some View {
        NavigationLink { UserPageView(userId: profile.id) } label: {
            PersonRow(profile: profile)
        }
        .buttonStyle(.plain)
    }

    /// The graph grows by invitation, so the invite lives where people go looking for people.
    private var inviteRow: some View {
        Button { showInvite = true } label: {
            HStack(spacing: 12) {
                Image(systemName: AppInfo.is17 ? "square.and.arrow.up" : "plus")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(AppInfo.is17 ? FlimTheme.textPrimary : .black)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(AppInfo.is17 ? FlimTheme.surface : .white))
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppInfo.is17 ? "Invite a friend to FLIM" : "Invite a friend")
                        .flimFont(15, weight: .medium, relativeTo: .body)
                        .foregroundStyle(FlimTheme.textPrimary)
                    Text("Your code, in a message.")
                        .flimFont(12, relativeTo: .caption)
                        .foregroundStyle(FlimTheme.textTertiary)
                }
                Spacer()
            }
            .padding(.horizontal, AppInfo.is17 ? 24 : 20).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A reusable person row (avatar + handle + bio + follow button) for people lists.
struct PersonRow: View {
    let profile: UserProfile
    @Environment(AuthService.self) private var auth

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(path: profile.avatarPath, name: profile.username, size: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.handle).flimFont(15, weight: AppInfo.is17 ? .semibold : .medium, relativeTo: .body).foregroundStyle(FlimTheme.textPrimary)
                if let bio = profile.bio, !bio.isEmpty {
                    Text(bio).flimFont(12, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary).lineLimit(1)
                }
            }
            Spacer()
            // Never a follow button on your own row, this list can legitimately include you
            // (you can be your own suggestion source's neighbor, or appear in someone else's
            // followers/following), and following yourself isn't a real action.
            if profile.id != auth.currentUser?.id {
                FollowButton(userId: profile.id)
            }
        }
        .padding(.horizontal, AppInfo.is17 ? 24 : 18).padding(.vertical, 8)
    }
}

// MARK: - Followers / following list

enum FollowList: Identifiable {
    case followers, following
    var id: Int { self == .followers ? 0 : 1 }
}

struct FollowListView: View {
    let userId: UUID
    let mode: FollowList
    @Environment(\.dismiss) private var dismiss
    @Environment(FeedService.self) private var feed
    @Environment(AuthService.self) private var auth

    @State private var profiles: [UserProfile] = []
    @State private var loaded = false
    @State private var query = ""

    /// The people actually shown, once search narrows the loaded list.
    private var shown: [UserProfile] { profiles.filter { personMatches($0, query: query) } }

    var body: some View {
        NavigationStack {
            ZStack {
                VStack(spacing: 0) {
                    PeopleSearchField(query: $query)

                    if shown.isEmpty && loaded {
                        Spacer()
                        // Two different emptys: nobody here at all, versus nobody matching the
                        // search. Reusing the "no followers yet" copy while a search is active
                        // would tell someone with 40 followers that they have none.
                        Text(profiles.isEmpty
                             ? (mode == .followers ? "No followers yet" : "Not following anyone yet")
                             : "No one matches “\(query)”")
                            .flimFont(14, relativeTo: .subheadline).foregroundStyle(FlimTheme.textTertiary)
                            .multilineTextAlignment(.center).padding(40)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 4) {
                                ForEach(shown) { profile in
                                    NavigationLink { UserPageView(userId: profile.id) } label: {
                                        PersonRow(profile: profile)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .flimInlineTitle(mode == .followers ? "Followers" : "Following")
            .toolbarColorScheme(AppInfo.is17 ? nil : .dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.foregroundStyle(FlimTheme.textPrimary)
                }
            }
            .task {
                if let uid = auth.currentUser?.id {
                    await feed.loadFollowing(userId: uid)
                    await feed.loadFollowers(userId: uid)   // so rows can offer "Follow back"
                    await feed.loadBlocked(userId: uid)   // so the list below filters blocked users
                }
                profiles = mode == .followers
                    ? await feed.fetchFollowers(of: userId)
                    : await feed.fetchFollowingProfiles(of: userId)
                loaded = true
            }
        }
        .flimSheetSurface()
    }
}

/// A compact follow/unfollow pill used in lists.
struct FollowButton: View {
    @Environment(\.flimAccent) private var accent
    let userId: UUID
    /// Reports a failed follow/unfollow with the sentence to show, for callers that host a
    /// toast on their own screen. The default (no-op) means the caller has no such host; the
    /// haptic and the automatic revert (already inside `FeedService.follow`/`unfollow`) still
    /// happen regardless, only the in-place notice is opt-in.
    var onFailure: (String) -> Void = { _ in }
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed
    /// In-flight guard: a second tap before the first request lands must not fire a second,
    /// possibly-conflicting request.
    @State private var busy = false

    var body: some View {
        let following = feed.isFollowing(userId)
        Button {
            guard let uid = auth.currentUser?.id, !busy else { return }
            let undoKey = FollowButton.undoKey(userId)
            // 1.7: taking back a friend or a request goes behind the undo capsule, like every
            // other removal (the "Friends ✓" chip reads as a status as much as a button).
            if AppInfo.is17, following {
                Haptics.warning()
                let service = feed
                let target = userId
                let wasFriend = feed.followsMe(userId)
                service.followingIds.remove(target)
                UndoCenter.shared.stage(
                    title: wasFriend ? "Removed as a friend" : "Request cancelled",
                    failureText: "That didn't go through. Check your connection and try again.",
                    key: undoKey,
                    revert: { service.followingIds.insert(target) },
                    commit: {
                        service.followingIds.insert(target)   // unfollow flips it out itself
                        return await service.unfollow(target, from: uid)
                    })
                return
            }
            // Tapped again while that removal is still waiting in the capsule: it is the same as
            // Undo. Nothing reached the server, so there is nothing to follow back.
            if AppInfo.is17, !following, UndoCenter.shared.staged?.key == undoKey {
                UndoCenter.shared.undo()
                return
            }
            Haptics.tap()
            busy = true
            Task {
                // A removal of this person already on its way to the server finishes first, so
                // this follow lands after it rather than being undone by it.
                if AppInfo.is17 { await UndoCenter.shared.supersede(key: undoKey) }
                let landed = following
                    ? await feed.unfollow(userId, from: uid)
                    : await feed.follow(userId, from: uid)
                busy = false
                guard !landed else { return }
                // `feed.follow`/`unfollow` already put the optimistic flip back on failure
                // (the "restore input" half); this is the "say so and stay retryable" half.
                Haptics.error()
                if AppInfo.is17 {
                    onFailure("That didn't go through. Check your connection and try again.")
                } else {
                    onFailure(following
                        ? "Couldn't unfollow. Check your connection and try again."
                        : "Couldn't follow. Check your connection and try again.")
                }
            }
        } label: {
            if AppInfo.is17 {
                deskLabel(FeedService.FollowRelationship.deskState(following: following, followsMe: feed.followsMe(userId)),
                          followsMe: feed.followsMe(userId))
            } else {
                Text(FeedService.FollowRelationship.buttonLabel(following: following, followsMe: feed.followsMe(userId)))
                    .flimFont(13, weight: .semibold, relativeTo: .subheadline)
                    .foregroundStyle(following ? .white : .black)
                    .padding(.horizontal, 16).padding(.vertical, 7)
                    .background(following ? Color.white.opacity(0.12) : accent, in: Capsule())
            }
        }
        .disabled(busy)
    }
}

extension FollowButton {
    /// What a staged removal of this person is filed under in the undo capsule, so a second tap
    /// can find it (nightly review, 2026-11-12).
    static func undoKey(_ userId: UUID) -> String { "follow.\(userId.uuidString)" }

    /// 1.7's three states (Blend 1, 4b): Add friend solid, Requested outlined, Friends with a tick
    /// on the box tone.
    @ViewBuilder
    fileprivate func deskLabel(_ state: FeedService.FollowRelationship.DeskState, followsMe: Bool) -> some View {
        let title = FeedService.FollowRelationship.deskLabel(state, followsMe: followsMe)
        HStack(spacing: 5) {
            Text(title)
            if state == .friends { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)) }
        }
        .flimFont(13, weight: .semibold, relativeTo: .subheadline)
        .foregroundStyle(state == .add ? DeskColor.onSolid : (state == .requested ? FlimTheme.textSecondary : FlimTheme.textPrimary))
        .padding(.horizontal, 14)
        .frame(minHeight: 34)
        .background(state == .add ? DeskColor.solid : (state == .friends ? FlimTheme.surface : .clear), in: Capsule())
        .overlay { if state == .requested { Capsule().strokeBorder(FlimTheme.stroke, lineWidth: 1.5) } }
        // 34pt to look at, 44pt to hit.
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityHint(state == .requested ? "Cancels the request" : (state == .friends ? "Removes them as a friend" : ""))
    }
}

/// The swapped-in line's type metrics, named so the fit test measures exactly what ships.
///
/// The acceptance is that EVERY badge's explanation fits ONE line at FULL size on a 393pt
/// device. `BadgeSwapLineTests` measures each with CoreText at these numbers; a new badge whose
/// copy does not fit fails the build, and the fix is to shorten the copy, never to grow the
/// line. That rule is the conclusion of three attempts, two of which shipped and were rejected
/// on device: scaling the longest copy to 0.52 made it an illegible squint, and reserving a
/// two-line box left a hole under one-line copy and pushed the handle off its name.
enum BadgeSwapMetrics {
    /// Matches `.footnote`'s base size; the Text uses `relativeTo: .footnote` so Dynamic Type
    /// still scales it.
    static let pointSize: CGFloat = 13
    /// The floor under `minimumScaleFactor`. A safety net for Dynamic Type and for narrower
    /// hardware than the 393pt the test measures, NOT a design allowance: every shipped
    /// explanation is expected to render at full size, and the fit test is what keeps that true.
    /// 0.85 is roughly 11pt, the smallest this line stays comfortably legible at.
    static let minimumScale: CGFloat = 0.85
    /// The handle row's own horizontal padding in `pageHeader`.
    static let horizontalPadding: CGFloat = 28
}

/// Your own grid's long press: the Spotlight item for that post, the same one its own menu
/// carries. Nothing on anyone else's page, and no menu at all while the item is hidden (the
/// week's entry not read yet), since an empty context menu still lifts the tile.
private struct OwnPostSpotlightMenu: ViewModifier {
    let post: Post
    let isSelf: Bool
    let presentFirstTime: (Post) -> Void
    let confirmTakeOut: (Post) -> Void
    @Environment(FeedService.self) private var feed
    @Environment(AuthService.self) private var auth

    /// No menu at all for a past week's post: its only item would be "Put it up" disabled with
    /// "Only frames shot this week can go up", a long press that lifts a tile to say no. A
    /// chosen frame, or one waiting on its week's publish, still gets its menu.
    private var showsMenu: Bool {
        guard isSelf else { return false }
        switch feed.spotlightMenuItem(for: post, viewerId: auth.currentUser?.id) {
        case .hidden: return false
        case .disabled(let reason): return reason != SpotlightMenuItem.notThisWeekReason
        default: return true
        }
    }

    func body(content: Content) -> some View {
        if showsMenu {
            content.contextMenu {
                SpotlightMenuSection(post: post, presentFirstTime: presentFirstTime,
                                     confirmTakeOut: confirmTakeOut)
            }
        } else {
            content
        }
    }
}

/// iOS 26 frosts the top of a scroll view where it runs under the bar, which on a page with only
/// glyphs up there reads as a header that isn't one. In 1.7 the page scrolls under its glyphs
/// clear, the way the Feed's search and bell float.
private struct NoTopEdgeFrost: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollEdgeEffectHidden(active, for: .top)
        } else {
            content
        }
    }
}

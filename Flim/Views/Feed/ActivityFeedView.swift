import SwiftUI

/// Builds a postId -> signed thumbnail URL lookup from activity items and a path -> URL map.
/// Multiple activity items legitimately share the same post (two reactions on one photo, a
/// reaction and a comment on the same photo, several tags in one photo), so this must tolerate
/// duplicate postIds, `Dictionary(uniqueKeysWithValues:)` doesn't, and crashed on exactly this
/// once already.
func buildActivityThumbURLs(items: [ActivityItem], urlsByPath: [String: URL]) -> [UUID: URL] {
    Dictionary(items.compactMap { item -> (UUID, URL)? in
        guard let post = item.post, let url = urlsByPath[post.displayPath] else { return nil }
        return (post.id, url)
    }, uniquingKeysWith: { a, _ in a })
}

/// The Activity screen's one sentence per row, top-level (not a method on the view) so it's
/// testable without standing up `ActivityFeedView` itself, same reasoning as
/// `buildActivityThumbURLs` above. `@MainActor` because it reads `ReactionRenderabilityCache.shared`,
/// same as every other caller of that cache.
@MainActor
func activityActionText(_ kind: ActivityItem.Kind) -> String {
    switch kind {
    case .like(let emoji):
        // Don't splice a string this device can't draw into the sentence, an unrenderable
        // emoji would leave tofu sitting mid-line; see `ReactionGlyph.swift`.
        switch reactionGlyph(for: emoji, renders: ReactionRenderabilityCache.shared.renders) {
        case .emoji(let text): return "reacted \(text) to your photo"
        case .placeholder: return "reacted to your photo"
        }
    case .likeTagged(let emoji):
        // Matches the push that names this exact event ("N people reacted to a photo you're
        // in", `send-social-push`), so the sentence you land on from the push agrees with the
        // one that sent it. Not "your photo": you're tagged in it, you don't own it.
        switch reactionGlyph(for: emoji, renders: ReactionRenderabilityCache.shared.renders) {
        case .emoji(let text): return "reacted \(text) to a photo you're in"
        case .placeholder: return "reacted to a photo you're in"
        }
    case .comment(let body): return "commented: “\(body)”"
    case .commentLiked(let body): return "liked your comment: “\(body)”"
    case .follow: return "started following you"
    case .tagged: return "tagged you in a photo"
    case .mentioned(let body): return "mentioned you: “\(body)”"
    case .replied(let body): return "replied to your comment: “\(body)”"
    // The roll-photo analog of `.comment`, same sentence: the destination (a roll's viewer
    // instead of a post) is what tells these apart, not the wording.
    case .rollPhotoComment(let body): return "commented: “\(body)”"
    case .rollPhotoReaction(let emoji):
        switch reactionGlyph(for: emoji, renders: ReactionRenderabilityCache.shared.renders) {
        case .emoji(let text): return "reacted \(text) to your photo"
        case .placeholder: return "reacted to your photo"
        }
    // "also", never the owner's "commented", so a thread participant doesn't read this as their
    // own photo getting commented on; matches send-social-push's "{name} also commented" title.
    case .threadComment(let body): return "also commented: “\(body)”"
    case .rollPhotoThreadComment(let body): return "also commented on a roll photo: “\(body)”"
    // Actor-less: the row renders this as the whole sentence, with no handle in front.
    case .spotlight: return "Your frame is in Spotlight"
    }
}

/// Where tapping an Activity row should go: any roll-photo kind opens the roll itself (a roll
/// photo has no `Post`, so there is no `PostDetailView` to push), a post-based kind opens
/// `PostDetailView`, and anything with neither (`.follow`) opens the actor's profile. Pure and
/// top-level so it's testable without standing up the view, same reasoning as
/// `buildActivityThumbURLs` above.
/// Whether a row is about a THREAD (a comment, a like on your comment, a mention) rather than
/// the photograph. Thread rows open the comments sheet directly over Activity, so closing it is
/// one gesture back to where you were; a reaction or a tag opens the post, because the
/// photograph is the point. Top-level so the rule is testable (v2 batch 2, 2026-09-15).
/// Whether a row's post opens with the comment composer already focused. The row is about a
/// thread, so the thread is what you came for; but it opens ON the photograph, the same place a
/// comment push lands (`MainTabView.route(to: .post(comments: true))`). It used to present a
/// bare `CommentsSheet` over Activity instead (2026-09-15, "one gesture back"): that sheet
/// never showed the photo the comment was about, and at its 0.75 detent the Activity row
/// beneath showed through under the composer. Owner's call, 2026-09-20: "it should direct you
/// to the photo."
func activityOpensThread(_ kind: ActivityItem.Kind) -> Bool {
    switch kind {
    case .comment, .commentLiked, .mentioned, .replied, .threadComment: return true
    default: return false
    }
}

enum ActivityDestination: Equatable {
    case post(FeedItem)
    /// `photoId`/`comments` mirror the `photo`/`comments` riders `send-social-push` puts on the
    /// matching "reveal" push (see `PushDestination.reveal`), so tapping this row and tapping the
    /// push it came from land in exactly the same place: the roll's viewer, already open to this
    /// photo, with its thread showing when the event was a comment or mention.
    case roll(rollId: UUID, photoId: UUID? = nil, comments: Bool = false)
    case profile(userId: UUID)
    /// The row was genuinely about a post (`postId` is set) but that post could not be resolved:
    /// deleted, or its author blocked either way since the activity happened. Distinct from
    /// `.follow`, which never had a post to begin with and correctly opens the actor's profile;
    /// falling through to the profile here instead silently sent someone to a stranger's page
    /// with no explanation for why a comment or reaction row landed there.
    case unavailable
}

func activityDestination(for item: ActivityItem) -> ActivityDestination {
    if let rollId = item.rollId {
        // Matches send-social-push's own `comments: true` rule exactly: set on a comment or a
        // mention (both have a thread worth opening to), never on a bare reaction.
        let comments: Bool
        switch item.kind {
        case .rollPhotoComment, .mentioned, .replied, .rollPhotoThreadComment: comments = true
        default: comments = false
        }
        return .roll(rollId: rollId, photoId: item.rollPhotoId, comments: comments)
    }
    if let post = item.post, let author = item.postAuthor { return .post(FeedItem(post: post, author: author)) }
    // `postId` set but the post/author never resolved: this row IS about a post, it just isn't
    // reachable any more. Only `.follow` (postId nil) should ever fall through to the profile.
    if item.postId != nil { return .unavailable }
    guard let actor = item.actor else { return .unavailable }
    return .profile(userId: actor.id)
}

struct ActivityFeedView: View {
    @Environment(\.flimAccent) private var accent
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed
    @Environment(\.dismiss) private var dismiss

    @State private var items: [ActivityItem] = []
    @State private var loaded = false
    /// Signed thumbnail URLs, keyed by post id (not path) so a row's lookup is a single hop.
    @State private var thumbURLs: [UUID: URL] = [:]
    /// Signed thumbnail URLs for roll-photo rows, keyed directly by storage path: unlike posts,
    /// a roll photo has no id of its own carried on `ActivityItem` worth re-keying by (only the
    /// path itself), and `feed.signedURLs(for:)` already returns exactly this shape.
    @State private var rollPhotoThumbURLs: [String: URL] = [:]
    @State private var profileRoute: ProfileRoute?
    @State private var postRoute: FeedItem?
    /// Armed with the post whose row was a thread row, so its `PostDetailView` opens with the
    /// composer focused. One-shot: cleared by the view once consumed (see
    /// `PostDetailView.onCommentsFocusConsumed` for why it must be cleared at all).
    @State private var focusCommentsPostId: UUID?
    /// Top-slot toast for a tap that can't go anywhere (the post it was about is gone) and for a
    /// follow/unfollow that failed server-side; both stay on Activity and say so, rather than
    /// falling through to a stranger's profile or silently reverting with no explanation.
    @State private var toastMessage: String?
    @State private var toastDismiss: Task<Void, Never>?
    /// When Activity was last opened, captured BEFORE this visit stamped it. Anything newer sits
    /// under "New". nil means no New section (first ever visit, or the caller didn't pass one).
    var seenBefore: Date?
    /// Called once the list has loaded successfully, the moment the unread state may be cleared,
    /// with the instant the query was ISSUED: everything on screen is at least that old, so that
    /// is the honest watermark. Stamping "now" after the thumbnails were signed would mark a
    /// reply that arrived during the signing as seen without it ever being shown (audit A4).
    var onLoaded: (Date) -> Void = { _ in }
    /// 1.7: pushed onto the Feed's stack (Blend 1, 4d) rather than presented as its own sheet, so
    /// it has no stack or Done of its own and the tab bar stays.
    var embedded = false

    @ViewBuilder
    var body: some View {
        if embedded {
            content
                .background(DeskGround())
        } else {
            NavigationStack {
                content
            }
            // A sheet paints over the tab host's capsule: without its own, a notice or an undo
            // staged from a post opened here would never be seen.
            .undoCapsuleHost(bottomPadding: 24)
            .flimSheetSurface()
        }
    }

    /// 1.7's title: Caslon, under the back button, scrolling with the list.
    private var deskTitle: some View {
        Text("Activity")
            .font(DeskType.serif(30, relativeTo: .largeTitle))
            .foregroundStyle(FlimTheme.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 4)
    }

    private var content: some View {
            ZStack {
                if let error = feed.activityError, items.isEmpty, loaded {
                    if AppInfo.is17 {
                        VStack(spacing: 0) {
                            deskTitle
                            Spacer()
                            DeskFailedState(title: "Couldn't load your activity.", message: DeskFailedState.standardMessage) { await load() }
                            Spacer(); Spacer()
                        }
                    } else {
                        ErrorState(message: error) { await load() }
                    }
                } else if items.isEmpty && loaded && AppInfo.is17 {
                    // Blend 2, 8f. No dot on the bell while this is empty.
                    VStack(spacing: 0) {
                        deskTitle
                        Spacer()
                        DeskEmptyState(title: "Nothing yet.",
                                       message: "Friend requests, comments, reactions and rolls opening show up here.")
                        Spacer(); Spacer()
                    }
                } else if items.isEmpty && loaded {
                    VStack(spacing: 10) {
                        Image(systemName: "bell.slash")
                            .font(.system(size: 26, weight: .ultraLight))
                            .foregroundStyle(FlimTheme.textTertiary)
                        Text("No activity yet")
                            .flimFont(14, relativeTo: .subheadline).foregroundStyle(FlimTheme.textTertiary)
                        Text("Reactions, comments, tags, and new followers will show up here.")
                            .flimFont(12, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
                            .multilineTextAlignment(.center).padding(.horizontal, 50)
                    }
                } else if !loaded {
                    if AppInfo.is17 {
                        // The title is already where it will be when the list lands.
                        VStack(spacing: 0) {
                            deskTitle
                            Spacer()
                            ProgressView().tint(FlimTheme.textPrimary)
                            Spacer(); Spacer()
                        }
                    } else {
                        ProgressView().tint(FlimTheme.textPrimary)
                    }
                } else {
                    ScrollView {
                        if AppInfo.is17 { deskTitle }
                        // NOT pinned. A pinned header floats over the rows passing beneath it,
                        // and since the header is only as tall as its own text, avatars and
                        // thumbnails slid out either side of it and overlapped the label. Making
                        // the header opaque enough to hide them would mean a bar sitting over the
                        // list permanently. These just scroll away with their section.
                        LazyVStack(spacing: 2) {
                            ForEach(sections, id: \.section.id) { group in
                                Section {
                                    ForEach(group.items) { row($0) }
                                } header: {
                                    sectionHeader(group.section)
                                }
                            }
                        }
                        .padding(.vertical, 8)
                    }
                    // Someone following a thread should not have to close and reopen the sheet
                    // to see the reply. A failed refresh keeps what is on screen.
                    .refreshableToCompletion { await load(keepingOnFailure: true) }
                }
            }
            // The whole screen, in every state: a bare spinner sized the stack to itself, and the
            // desk's ground behind it covered only that much, leaving the rest of the screen plain
            // white or black while Activity loaded (owner, 2026-11-14).
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                if let toastMessage {
                    FlimToast(toastMessage, kind: .error)
                        .padding(.top, 8)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .modifier(ActivityChrome(embedded: embedded, dismiss: { dismiss() }))
            .navigationDestination(item: $profileRoute) { UserPageView(userId: $0.id) }
            // No zoom transition here either. The identical pair of modifiers on the profile
            // grid's push to this same destination caused it to open a previously-opened post,
            // and survived three different navigation forms underneath it. This one was added in
            // the same commit and has never been verified; it is not worth carrying a construct
            // that has already cost four attempts elsewhere for an animation nobody asked for.
            .navigationDestination(item: $postRoute) { item in
                PostDetailView(
                    item: item,
                    focusCommentsOnAppear: focusCommentsPostId == item.post.id,
                    onCommentsFocusConsumed: { focusCommentsPostId = nil })
            }
            .task { await load() }
    }

    private func load(keepingOnFailure: Bool = false) async {
        guard let uid = auth.currentUser?.id else { loaded = true; return }
        // followingIds only otherwise loads lazily from UserPageView, so a follow
        // notification opened before visiting any profile this session would read as
        // "not following" even when you already are. Runs alongside the activity fetch,
        // not after, so it doesn't add to first paint.
        let queriedAt = Date()
        async let activityTask = feed.fetchActivity(userId: uid)
        async let followingTask: Void = loadFollowingIfNeeded(uid)
        async let followersTask: Void = loadFollowersIfNeeded(uid)
        let fetched = await activityTask
        if keepingOnFailure, feed.activityError != nil, fetched.isEmpty, !items.isEmpty {
            await followingTask; await followersTask
            return   // a refresh that failed leaves the loaded list where it is
        }
        items = fetched
        await followingTask
        await followersTask
        // Thumbnails are the smallest rendition in the pipeline (~30KB) and deduped
        // by post here, five reactions on the same photo mint one signed URL, not
        // five, so this costs about the same as any other thumbnail row in the app.
        let paths = Array(Set(items.compactMap { $0.post?.displayPath }))
        let urls = await feed.signedURLs(for: paths)
        thumbURLs = buildActivityThumbURLs(items: items, urlsByPath: urls)

        let rollPaths = Array(Set(items.compactMap { $0.rollPhotoDisplayPath }))
        rollPhotoThumbURLs = await feed.signedURLs(for: rollPaths)
        loaded = true
        if feed.activityError == nil { onLoaded(queriedAt) }
    }

    /// The rows grouped by when they happened. `items` already arrives newest-first, so grouping
    /// preserves that within each section.
    private var sections: [(section: ActivitySection, items: [ActivityItem])] {
        groupedActivity(items, date: \.date, seenBefore: seenBefore)
    }

    /// A little extra room above each heading (except the first) so a section reads as a break in
    /// the list rather than another row. No background needed now that it isn't pinned: nothing
    /// ever passes underneath it.
    private func sectionHeader(_ section: ActivitySection) -> some View {
        HStack {
            if AppInfo.is17 {
                // Blend 1, 4d: a mono label, the board's TONIGHT / YESTERDAY.
                Text(section.title.uppercased())
                    .font(DeskType.data(10.5))
                    .tracking(1.7)
                    .foregroundStyle(section == .new ? FlimTheme.newRed : FlimTheme.textTertiary)
            } else {
                Text(section.title)
                    .flimFont(13, weight: .semibold, relativeTo: .subheadline)
                    .foregroundStyle(section == .new ? FlimTheme.ink(accent) : FlimTheme.textSecondary)
            }
            Spacer()
        }
        .padding(.horizontal, AppInfo.is17 ? 24 : 18)
        .padding(.top, section == sections.first?.section ? 4 : 20)
        .padding(.bottom, 8)
    }

    /// Two tap regions per row: the avatar opens the actor's profile; everything else (the
    /// action sentence, date, and photo preview) opens the post it's about. `.follow` has no
    /// post, so both regions land on the same place there, there's nothing else to open.
    @ViewBuilder
    private func row(_ item: ActivityItem) -> some View {
        if let actor = item.actor {
            actorRow(item, actor: actor)
        } else {
            actorlessRow(item)
        }
    }

    /// A row nobody did: your frame in Spotlight. The glyph sits where an avatar would, the
    /// sentence has no handle, and the meta names the week rather than a time.
    private func actorlessRow(_ item: ActivityItem) -> some View {
        HStack(spacing: 12) {
            SpotlightGlyphBadge(size: 40)
            Button { openDestination(item) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activityActionText(item.kind))
                        .flimFont(14, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if case .spotlight(let weekKey) = item.kind {
                        Text(SpotlightWeekLabel.sentence(weekKey))
                            .flimFont(11, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { openDestination(item) } label: { thumbnail(item) }
                .buttonStyle(.plain)
        }
        .padding(.horizontal, AppInfo.is17 ? 24 : 18).padding(.vertical, 10)
    }

    private func actorRow(_ item: ActivityItem, actor: UserProfile) -> some View {
        HStack(spacing: 12) {
            Button { profileRoute = ProfileRoute(id: actor.id) } label: {
                AvatarView(path: actor.avatarPath, name: actor.username, size: 40)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                // One sentence, so one Text.
                //
                // The handle used to be its own Button sitting beside the action text, which made
                // the pair two COLUMNS rather than one paragraph: a comment long enough to wrap
                // began its second line under the opening quote instead of at the row's edge, so
                // the single wrapped row in a list people scan was the only one that did not line
                // up. That tap target was also a duplicate, since the avatar beside it already
                // opens the profile (see the note on `row`), and it was what cost the typography.
                ActivityLine(
                    handle: actor.handle,
                    action: {
                        if case .follow = item.kind {
                            // Mutual = friends; the row exists because they follow you.
                            return FeedService.FollowRelationship.activityFollowText(isFriend: feed.isFollowing(actor.id))
                        }
                        return activityActionText(item.kind)
                    }(),
                    onHandle: { profileRoute = ProfileRoute(id: actor.id) },
                    onBody: { openDestination(item) }
                )
                Button { openDestination(item) } label: {
                    Text(item.date.formatted(.relative(presentation: .named)))
                        .flimFont(11, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if case .follow = item.kind {
                followBackControl(actor)
            } else {
                Button { openDestination(item) } label: { thumbnail(item) }
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, AppInfo.is17 ? 24 : 18).padding(.vertical, 10)
    }

    private func openDestination(_ item: ActivityItem) {
        switch activityDestination(for: item) {
        case .post(let feedItem):
            focusCommentsPostId = activityOpensThread(item.kind) ? feedItem.post.id : nil
            postRoute = feedItem
        case .roll(let rollId, let photoId, let comments):
            // A roll photo has no `Post`/`PostDetailView` home; it opens in the roll's own
            // viewer, the same place a push notification's `.reveal` destination lands
            // (`PushDestination.swift`, `MainTabView.route(to:)`), carrying the same `photoId`/
            // `comments` riders so the row opens to exactly what the underlying push would have.
            // This sheet holds no roll data of its own to push onto a `NavigationStack`, so
            // rather than duplicate `RollDetailView`'s fetch-then-push dance here, it dismisses
            // and reuses the exact mechanism a live push tap already goes through.
            dismiss()
            NotificationCenter.default.post(
                name: .openPushDestination,
                object: PushDestination.reveal(rollId: rollId, photoId: photoId, comments: comments)
            )
        case .profile(let userId):
            profileRoute = ProfileRoute(id: userId)
        case .unavailable:
            // Stay on Activity rather than opening nothing (the old fall-through-to-profile
            // behavior) or a broken destination: say why, in place, and let the rest of the
            // list stay tappable.
            Haptics.error()
            showToast("That photo isn't there anymore.")
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastMessage = text }
        toastDismiss?.cancel()
        toastDismiss = Task {
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            withAnimation { toastMessage = nil }
        }
    }

    private func loadFollowingIfNeeded(_ uid: UUID) async {
        guard feed.followingIds.isEmpty else { return }
        await feed.loadFollowing(userId: uid)
    }

    /// Every `.follow` row here is already someone who follows you, that's why the row exists, so
    /// this only matters for the `FollowButton`'s label ("Follow back" vs "Follow"). Same
    /// lazy-load shape as `loadFollowingIfNeeded` above.
    private func loadFollowersIfNeeded(_ uid: UUID) async {
        guard feed.followerIds.isEmpty else { return }
        await feed.loadFollowers(userId: uid)
    }

    /// Replaces the static "someone followed you" icon: a real follow-back button if you don't
    /// already follow them, nothing at all if you do. The old icon (a generic person+plus) showed
    /// unconditionally, implying "add this person" even on rows where you'd already followed back.
    /// 1.7.11: a follow row is a friend request until you add them back, so it carries Decline
    /// beside Add back, like the Requests tab. Declined, the row leaves (the follow it was about
    /// is gone from the server too).
    @ViewBuilder
    private func followBackControl(_ actor: UserProfile) -> some View {
        if !feed.isFollowing(actor.id) {
            HStack(spacing: 4) {
                if AppInfo.is17 {
                    Button("Decline") { declineRequest(actor) }
                        .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.textSecondary)
                        .frame(minHeight: 44)
                        .padding(.horizontal, 4)
                        .buttonStyle(.plain)
                }
                FollowButton(userId: actor.id, onFailure: { showToast($0) })
            }
        }
    }

    private func declineRequest(_ actor: UserProfile) {
        Haptics.tap()
        Task {
            switch await feed.declineRequest(from: actor.id) {
            case .declined:
                withAnimation {
                    items.removeAll { item in
                        if case .follow = item.kind { return item.actor?.id == actor.id }
                        return false
                    }
                }
            case .unchanged:
                // Nothing to remove: the request was already gone, or you added them back on
                // another phone and are friends. The follow sets say which; a friend's row
                // loses its buttons (`followBackControl`) once you follow them.
                if let uid = auth.currentUser?.id {
                    await feed.loadFollowing(userId: uid)
                    await feed.loadFollowers(userId: uid)
                }
                if !feed.isFollowing(actor.id), !feed.followsMe(actor.id) {
                    withAnimation {
                        items.removeAll { item in
                            if case .follow = item.kind { return item.actor?.id == actor.id }
                            return false
                        }
                    }
                }
            case .failed:
                Haptics.error()
                showToast("That didn't go through. Check your connection and try again.")
            }
        }
    }

    /// A photo preview with a small badge for what happened (matching the reaction emoji, or
    /// a comment/tag icon), for anything that's about a post OR a roll photo. `.follow` keeps
    /// the plain person icon, there's no photo to show.
    @ViewBuilder
    private func thumbnail(_ item: ActivityItem) -> some View {
        if let post = item.post {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let url = thumbURLs[post.id] {
                        CachedImage(url: url, maxPixel: 88, cacheKey: post.displayPath) {
                            $0.resizable().scaledToFill()
                        } placeholder: {
                            ShimmerPlaceholder(cornerRadius: 8)
                        }
                    } else {
                        ShimmerPlaceholder(cornerRadius: 8)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppInfo.is17 ? FlimTheme.stroke : Color.white.opacity(0.08), lineWidth: 1))

                badge(item.kind).offset(x: 6, y: 6)
            }
        } else if let path = item.rollPhotoDisplayPath {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let url = rollPhotoThumbURLs[path] {
                        CachedImage(url: url, maxPixel: 88, cacheKey: path) {
                            $0.resizable().scaledToFill()
                        } placeholder: {
                            ShimmerPlaceholder(cornerRadius: 8)
                        }
                    } else {
                        ShimmerPlaceholder(cornerRadius: 8)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppInfo.is17 ? FlimTheme.stroke : Color.white.opacity(0.08), lineWidth: 1))

                badge(item.kind).offset(x: 6, y: 6)
            }
        } else {
            Image(systemName: icon(item.kind))
                .font(.system(size: 14))
                .foregroundStyle(FlimTheme.ink(accent))
                .frame(width: 44, height: 44)
        }
    }

    /// A small corner badge notched into the thumbnail (the FlimTheme.bg stroke matches the
    /// screen background, cutting the badge visually out of the photo), the reaction emoji
    /// itself for a like, or an icon for what else can happen to a post.
    @ViewBuilder
    private func badge(_ kind: ActivityItem.Kind) -> some View {
        switch kind {
        case .like(let emoji), .likeTagged(let emoji), .rollPhotoReaction(let emoji):
            // `emoji` arrived over the network from whoever reacted, possibly on a newer OS than
            // this device's; see `ReactionGlyph.swift`. `ReactionBar`'s own picker never produces
            // anything this device can't draw, but a row here can be about a reaction someone else
            // sent.
            switch reactionGlyph(for: emoji, renders: ReactionRenderabilityCache.shared.renders) {
            case .emoji(let text):
                Text(text)
                    .flimFont(11, relativeTo: .caption)
                    .frame(width: 20, height: 20)
                    .background(FlimTheme.bg, in: Circle())
                    .overlay(Circle().stroke(FlimTheme.bg, lineWidth: 2))
            case .placeholder:
                Image(systemName: "questionmark.square.dashed")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(FlimTheme.textPrimary.opacity(0.85))
                    .frame(width: 20, height: 20)
                    .background(FlimTheme.bg, in: Circle())
                    .overlay(Circle().stroke(FlimTheme.bg, lineWidth: 2))
            }
        case .comment, .tagged, .commentLiked, .rollPhotoComment, .mentioned, .replied, .threadComment, .rollPhotoThreadComment:
            Image(systemName: icon(kind))
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(accent, in: Circle())
                .overlay(Circle().stroke(FlimTheme.bg, lineWidth: 2))
        case .follow:
            EmptyView()   // .follow never reaches the post-thumbnail branch above
        case .spotlight:
            EmptyView()   // the glyph already sits in the avatar slot; the frame stands alone
        }
    }

/// One activity sentence: bold handle, regular action, wrapping as a single paragraph, with the
/// handle still opening the profile.
///
/// Its own view because concatenating `Text` requires both halves to BE `Text`, and `flimFont` is
/// a ViewModifier returning `some View`. The scaling it provides is reproduced here with the same
/// `ScaledMetric` mechanism against the same text style, so this line grows with Dynamic Type
/// exactly as the rest of the row does rather than quietly opting out of it.
///
/// Both halves are links rather than a `Button` wrapping a linked `Text`. A Button consumes the
/// touch before a link inside its label ever sees it, so the handle would render as something you
/// can tap and then not be one. Routing both ranges through `openURL` means the tap is resolved by
/// WHICH range was hit, with no gesture priority to get wrong. The scheme is internal and every
/// case is handled here, so nothing can escape to the system.
private struct ActivityLine: View {
    let handle: String
    let action: String
    let onHandle: () -> Void
    let onBody: () -> Void

    @ScaledMetric(relativeTo: .subheadline) private var size: CGFloat = 14

    private static let handleURL = URL(string: "flim-activity://handle")!
    private static let bodyURL = URL(string: "flim-activity://body")!

    private var line: AttributedString {
        var name = AttributedString(handle)
        name.font = .system(size: size, weight: .semibold)
        // Set explicitly: a link run would otherwise take the accent colour, and a handle tinted
        // differently from the sentence it starts reads as a mistake rather than as emphasis.
        name.foregroundColor = FlimTheme.textPrimary
        name.link = Self.handleURL

        var rest = AttributedString(" " + action)
        rest.font = .system(size: size)
        rest.foregroundColor = FlimTheme.textPrimary
        rest.link = Self.bodyURL

        return name + rest
    }

    var body: some View {
        Text(line)
            // Two lines, then truncate. Deliberately NOT a manual character cap on the comment
            // body: the layout knows the width and the reader's text size and this does not, so a
            // cap that looked right at the default size would clip early on a large one and leave
            // a short line on a small one. A notification points at the thing; the comment is read
            // in full by tapping through.
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, OpenURLAction { url in
                if url == Self.handleURL { onHandle(); return .handled }
                if url == Self.bodyURL { onBody(); return .handled }
                return .systemAction
            })
    }
}

    private func icon(_ kind: ActivityItem.Kind) -> String {
        switch kind {
        case .like, .likeTagged, .rollPhotoReaction: return "heart.fill"
        case .comment, .rollPhotoComment, .threadComment, .rollPhotoThreadComment: return "bubble.right.fill"
        case .commentLiked: return "heart.fill"
        case .follow: return "person.fill.badge.plus"
        case .tagged: return "tag.fill"
        case .mentioned: return "at"
        case .replied: return "arrowshape.turn.up.left.fill"
        case .spotlight: return SpotlightGlyph.systemName
        }
    }
}

/// The sheet's inline title and Done (1.6), or nothing but the system back button when 1.7
/// pushes Activity onto the Feed (its Caslon title is in the content).
private struct ActivityChrome: ViewModifier {
    let embedded: Bool
    let dismiss: () -> Void

    func body(content: Content) -> some View {
        if embedded {
            content.deskPlainBack()
        } else {
            content
                .flimInlineTitle("Activity")
                .toolbarColorScheme(AppInfo.is17 ? nil : .dark, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }.foregroundStyle(FlimTheme.textPrimary)
                    }
                }
        }
    }
}

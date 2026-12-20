import StoreKit
import SwiftUI
import UIKit

/// Whether a finished drag on the post detail view should pop back.
///
/// Deliberately strict: a clearly-vertical DOWNWARD drag, far enough to be deliberate, and only
/// when the scroll was already at the very top. Anywhere else a downward drag means "scroll up",
/// and stealing it would make a long comment thread feel broken. Free function so the thresholds
/// are testable without a scroll view.
func shouldDismissPostDetail(translation: CGSize, atTop: Bool, threshold: CGFloat = 110) -> Bool {
    guard atTop, translation.height > threshold else { return false }
    return translation.height > abs(translation.width)
}

/// Whether a finished drag should pop back as a sideways swipe.
///
/// Rightward only, the direction iOS already means "back"; a leftward swipe means "forward" and
/// must not close anything. Works anywhere in the scroll, not just at the top, because a
/// horizontal drag never competes with vertical scrolling, which is why this can be the more
/// forgiving of the two gestures. It widens the system's own left-EDGE swipe to the whole screen
/// rather than replacing it.
func shouldDismissPostDetailSideways(translation: CGSize, threshold: CGFloat = 90) -> Bool {
    guard translation.width > threshold else { return false }
    return translation.width > abs(translation.height)
}

struct PostDetailView: View {
    @Environment(\.flimAccent) private var accent
    let item: FeedItem
    /// Focuses the comment composer once this post's content has loaded, for a "post" push
    /// destination whose payload carried `"comments": true`. Defaults false so every existing
    /// caller (the profile grid, Activity) is unaffected.
    var focusCommentsOnAppear: Bool = false
    /// Called right after this view has actually set `commentFocused = true` in response to
    /// `focusCommentsOnAppear`, so the caller can clear whatever one-shot flag armed it. Not
    /// called at all when `focusCommentsOnAppear` is false, and never called synchronously by the
    /// caller right after pushing: doing that would race SwiftUI's own destination-construction
    /// pass for THIS push and cancel the very focus it was meant to arm. See `MainTabView`'s
    /// `focusCommentsPostId` for why the flag must be cleared at all.
    var onCommentsFocusConsumed: (() -> Void)?
    /// Set when this post was opened from a Spotlight surface (the strip, the sheet of past
    /// weeks, a shelf): the week it was chosen for. For a viewer who neither follows the
    /// photographer nor is tagged, the frame shows its photograph, caption and reactions, and
    /// the thread stays with the photographer's followers.
    var spotlightWeekKey: String? = nil
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed
    @Environment(PhotoService.self) private var photoService

    @State private var url: URL?
    /// Read from the shared cache every feed card reads, so a reaction made here is on the card
    /// when the person goes back, and a failed write rolls back here and there alike.
    private var reactions: [PostReaction] {
        (feed.reactionsByPost[post.id] ?? []).filter { !feed.blockedIds.contains($0.userId) }
    }
    /// Drives the heart that blooms over a double tap, matching the feed's.
    @State private var heartBurst = false
    @State private var comments: [CommentInfo] = []
    @State private var draft = ""
    /// Who `draft` is replying to, if anyone. Owned here, not inferred from `draft`'s text, so
    /// `CommentComposer` can show an explicit "Replying to…" banner.
    @State private var replyTarget: String?
    /// The thread `draft` replies into, set with `replyTarget` and cleared with it.
    @State private var replyParentId: UUID?
    /// Threads opened past their first replies with "View N more replies".
    @State private var expandedThreads: Set<UUID> = []
    @State private var sending = false
    @State private var shareItem: ShareImage?
    /// A delete that didn't reach the server. Distinct from dismissing: staying on a post that
    /// still exists is correct, so a failed delete must leave this screen open, not close it.
    @State private var route: ProfileRoute?
    @State private var showEditTags = false
    @State private var editingTags: [PendingTag] = []
    @State private var showEditCaption = false
    @State private var captionDraft = ""
    /// The caption after a save attempt has resolved, overriding `item.post.caption`. `item` is
    /// a value passed in at push time (e.g. from a profile grid's own post list, not from
    /// `FeedService.feed`), so it never sees the write this screen just made; without this a
    /// successful edit would only show after leaving and returning. Double-optional: `nil` means
    /// "no attempt has resolved yet, use item's caption", `.some(nil)` means "resolved to no
    /// caption" (an edit to an empty caption, on a post that started with none). A FAILED save
    /// resolves to `.some(item.post.caption)`, i.e. whatever the server still holds, never the
    /// attempted text: see `resolvedCaption(afterSaving:attempted:previous:)`.
    @State private var captionOverride: String??
    /// What a caption edit didn't manage to save, so reopening "Edit caption" starts from the
    /// attempted text rather than the unchanged server value it was never able to replace.
    @State private var pendingCaptionRetry: String?
    @State private var captionFailedToast = false
    /// A comment that didn't reach the server. Mirrors `CommentsSheet.send()`'s restore
    /// semantics (draft and reply target both come back so the send is retryable), and says so
    /// in the composer, where the comment was written, until the next send.
    @State private var commentSendFailed = false
    /// A reaction that didn't land (the bar has already rolled it back): the toast this screen
    /// uses for every other failed action.
    @State private var reactionFailedToast = false
    @State private var reactionToastGeneration = 0
    /// Swipe-down-to-go-back state: only armed at the top of the scroll.
    @State private var atTop = true
    @State private var dragY: CGFloat = 0
    @State private var dragX: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview
    @FocusState private var commentFocused: Bool

    private var post: Post {
        var p = item.post
        if let captionOverride { p.caption = captionOverride }
        return p
    }
    private var isOwn: Bool { post.isOwned(by: auth.currentUser?.id) }
    /// The post the Spotlight first-time sheet is about, while it is up.
    @State private var spotlightFirstTimePost: Post?
    /// The chosen frame the "Take it out" confirmation is about, while it is up.
    @State private var spotlightTakeOutPost: Post?

    /// A chosen frame seen by someone outside its circle: no thread, no composer. The server
    /// returns no comments to a stranger and refuses their insert; this keeps the screen from
    /// offering what it cannot do.
    private var isSpotlightStranger: Bool {
        guard spotlightWeekKey != nil, !isOwn else { return false }
        // Confirmed, not the optimistic flip: the server returns the thread and accepts a
        // comment only once the follow row has landed, so a composer shown on the tap would
        // post into a refusal.
        if feed.confirmedFollowingIds.contains(post.userId) { return false }
        if let uid = auth.currentUser?.id, feed.isTagged(uid, in: post.id) { return false }
        return true
    }

    // Named for the diagnostics (ScreenTrail).
    var body: some View {
        screenBody.traceScreen("postDetail")
    }

    @ViewBuilder
    private var screenBody: some View {
        ZStack {
            DeskGround()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    authorRow

                    Group {
                        if let url {
                            // cardPath, matching the feed card's own key exactly: the feed the
                            // viewer arrived from already cached this object, so most opens are a
                            // disk hit instead of a second download of the master.
                            CachedImage(url: url, maxPixel: 1400, cacheKey: post.cardPath) { $0.resizable().scaledToFit() } placeholder: { ShimmerPlaceholder(cornerRadius: 14).aspectRatio(3.0 / 4.0, contentMode: .fit) }
                        } else { ShimmerPlaceholder(cornerRadius: 14).aspectRatio(3.0 / 4.0, contentMode: .fit) }
                    }
                        .frame(maxWidth: .infinity)
                        // No decorative GrainOverlay: see FeedUnitCard, the same white dots.
                        .overlay {
                            PhotoTags(tags: feed.tagsByPost[post.id] ?? [], profiles: feed.tagProfiles) { route = ProfileRoute(id: $0) }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        // Tapping used to open a bare full-screen viewer on top of this one. It
                        // was a second screen showing the same photograph: this page already
                        // renders it at 1400px against the same dark background, and pinching now
                        // lifts it out over a dimmed backdrop, which is the whole of what that
                        // viewer offered. All the extra tap bought was an X to get back.
                        .pinchToZoom()
                        .overlay {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 90))
                                .foregroundStyle(.white)
                                .shadow(radius: 8)
                                .scaleEffect(heartBurst ? 1 : 0.4)
                                .opacity(heartBurst ? 0.9 : 0)
                                .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.55),
                                           value: heartBurst)
                                .allowsHitTesting(false)
                        }
                        .contentShape(Rectangle())
                        // The same double tap as the feed. Reaching a photo through someone's
                        // profile used to be the one route where the gesture everyone tries
                        // first did nothing at all.
                        .onTapGesture(count: 2) { doubleTapLike() }

                    if let caption = post.caption, !caption.isEmpty {
                        Text(caption).flimFont(15, relativeTo: .body).foregroundStyle(FlimTheme.textPrimary)
                    }

                    reactionBar

                    Divider().overlay((AppInfo.is17 ? FlimTheme.stroke : Color.white.opacity(0.08)))

                    if isSpotlightStranger, let spotlightWeekKey {
                        spotlightStrangerNote(weekKey: spotlightWeekKey)
                    } else {
                        commentsSection
                    }
                }
                .padding(16)
            }
            // See FeedView: without this, focusing the comment composer left the keyboard with
            // no way out but Send. Rides alongside the swipe-to-go-back gesture below the same
            // way scrolling itself already does (that gesture is `simultaneousGesture`, not
            // `gesture`, specifically so it never steals recognition from the ScrollView's own
            // pan), so a downward drag at the top can both walk the keyboard down and build up
            // the pop transition at once. That double effect only happens right at the top with
            // the keyboard already up, and swiping there to go back was already possible before
            // this change; this doesn't add a new way to leave the screen, only a new thing that
            // can happen alongside it.
            .scrollDismissesKeyboard(.interactively)
            // Tracks whether the content is at the very top, which is the only place the
            // swipe-down below is allowed to take over from scrolling.
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                atTop = y <= 0.5
            }
            .offset(x: dragX, y: dragY)
            // simultaneousGesture, NOT gesture: the ScrollView keeps its own scrolling entirely
            // intact and this only rides alongside it. Swiping down to go back came free with the
            // zoom transition; that had to be removed because it broke which photo this screen
            // opened, so the gesture is reimplemented on its own here.
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        // Rightward drags follow horizontally (swipe back), downward drags follow
                        // vertically (swipe out), and each only while it's the dominant axis, so
                        // the content never slides diagonally.
                        let horizontal = value.translation.width > abs(value.translation.height)
                        if horizontal, value.translation.width > 0 {
                            dragX = value.translation.width * 0.6
                            dragY = 0
                        } else if atTop, value.translation.height > 0 {
                            dragY = value.translation.height * 0.6   // damped, follows without racing away
                            dragX = 0
                        }
                    }
                    .onEnded { value in
                        let dismissing = shouldDismissPostDetail(translation: value.translation, atTop: atTop)
                            || shouldDismissPostDetailSideways(translation: value.translation)
                        withAnimation(.easeOut(duration: 0.2)) { dragY = 0; dragX = 0 }
                        if dismissing {
                            Haptics.tap()
                            dismiss()
                        }
                    }
            )
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(AppInfo.is17 ? nil : .dark, for: .navigationBar)
        .navigationDestination(item: $route) { UserPageView(userId: $0.id) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if isOwn {
                        if let lock = feed.spotlightCaptionLockReason(for: post.id) {
                            // Up for Spotlight or chosen: the server refuses a caption change.
                            Button {} label: {
                                Text("Edit caption")
                                Text(lock)
                                Image(systemName: "pencil")
                            }
                            .disabled(true)
                        } else {
                            Button { captionDraft = pendingCaptionRetry ?? post.caption ?? ""; showEditCaption = true } label: { Label("Edit caption", systemImage: "pencil") }
                        }
                        if let lock = feed.spotlightTagLockReason(for: post.id) {
                            // Up for Spotlight or chosen: the server refuses a tag, so say why.
                            Button {} label: {
                                Text((feed.tagsByPost[post.id] ?? []).isEmpty ? "Tag people" : "Edit tags")
                                Text(lock)
                                Image(systemName: "person.crop.circle.badge.plus")
                            }
                            .disabled(true)
                        } else {
                            Button { beginEditingTags() } label: {
                                Label((feed.tagsByPost[post.id] ?? []).isEmpty ? "Tag people" : "Edit tags",
                                      systemImage: "person.crop.circle.badge.plus")
                            }
                        }
                        SpotlightMenuSection(post: post,
                                             presentFirstTime: { spotlightFirstTimePost = $0 },
                                             confirmTakeOut: { spotlightTakeOutPost = $0 })
                        Button { saveToCameraRoll() } label: { Label("Save to Camera Roll", systemImage: "square.and.arrow.down") }
                        Button(role: .destructive) { deletePost() } label: { Label("Delete post", systemImage: "trash") }
                    } else {
                        if let uid = auth.currentUser?.id, feed.isTagged(uid, in: post.id) {
                            Button { removeMyTag() } label: {
                                Label("Remove me from this photo", systemImage: "person.crop.circle.badge.xmark")
                            }
                        }
                        Button { reportPost() } label: { Label("Report", systemImage: "flag") }
                        Button(role: .destructive) { blockAuthor() } label: { Label("Block \(item.author.handle)", systemImage: "hand.raised") }
                    }
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(FlimTheme.ink(accent))
                }
                .accessibilityLabel("Post options")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !isSpotlightStranger { commentInput }
        }
        .spotlightPutUpFlow(firstTimePost: $spotlightFirstTimePost, takeOutPost: $spotlightTakeOutPost)
        .overlay(alignment: .top) {
            if captionFailedToast {
                FlimToast("Couldn't save caption. Try again.", kind: .error)
            } else if reactionFailedToast {
                FlimToast(ReactionFailure.text, kind: .error)
            }
        }
        .sheet(item: $shareItem) { SharePreviewSheet(photo: $0.image, caption: $0.caption) }
        .sheet(isPresented: $showEditTags) {
            TagPhotoSheet(url: url, tags: $editingTags) {
                let target = post.id
                let tags = editingTags
                Task {
                    if await feed.setTags(tags, on: target) == .refusedInSpotlight {
                        Haptics.error()
                        UndoCenter.shared.showNotice(SpotlightRefusal.taggedOnSpotlight)
                    }
                }
            }
        }
        .sheet(isPresented: $showEditCaption) {
            EditCaptionSheet(caption: $captionDraft) {
                guard let uid = auth.currentUser?.id else { return }
                let trimmed = captionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                let newCaption = trimmed.isEmpty ? nil : trimmed
                // Read BEFORE the write, not `item.post.caption`: a prior edit this session may
                // already have moved `captionOverride` past whatever `item` still holds, and a
                // failure below must fall back to that, not revert an already-accepted edit.
                let previousCaption = post.caption
                Task {
                    let outcome = await feed.updatePostCaption(postId: post.id, caption: newCaption, userId: uid)
                    let saved = outcome.saved
                    // Cancelled, not failed: something else superseded this save (the view going
                    // away, a second edit racing this one), so leave everything untouched rather
                    // than accuse the user of a failure that didn't happen.
                    guard saved != nil else { return }
                    captionOverride = resolvedCaption(afterSaving: saved, attempted: newCaption, previous: previousCaption)
                    if outcome == .refusedInSpotlight {
                        // Put up from another phone since the menu read its state: keep the
                        // draft, and say why in the capsule's place, as a refused tag does.
                        pendingCaptionRetry = trimmed
                        Haptics.error()
                        UndoCenter.shared.showNotice(SpotlightRefusal.captionOnSpotlight)
                        Task { await feed.refreshOwnSpotlight(userId: uid) }
                    } else if saved == false {
                        // Keep what was typed so reopening "Edit caption" starts from the
                        // attempted text, not the caption that failed to change.
                        pendingCaptionRetry = trimmed
                        Haptics.error()
                        withAnimation { captionFailedToast = true }
                        try? await Task.sleep(for: .seconds(2)); withAnimation { captionFailedToast = false }
                    } else {
                        pendingCaptionRetry = nil
                    }
                }
            }
        }
        // Keyed on the post, so everything below re-runs if this view is ever handed a different
        // one rather than being rebuilt. Belt and braces alongside the caller passing the tapped
        // post explicitly: a plain `.task` would not re-run on a reused instance, which is how
        // this screen once opened showing the PREVIOUS photo.
        .task(id: post.id) {
            // Opened full screen (a push, Activity, a profile), the post is seen as surely as
            // its feed card would have made it; otherwise that card later reads "1 new" for a
            // photograph already looked at. A no-op while no account is active.
            FeedSeenStore.shared.markSeen(post.id)
            await load()
            if focusCommentsOnAppear {
                commentFocused = true
                onCommentsFocusConsumed?()
            }
        }
        .task(id: post.id) {
            await photoService.fetchSuggestedEmoji(photoIds: [post.photoId])
        }
        // The rating prompt's Spotlight moment: the first time you open your own chosen frame.
        // `spotlightWeekKey` is only ever set by a Spotlight surface, and those list chosen
        // frames alone, so an own post opened with one IS your chosen frame. Spent once the
        // screen has sat still (or the guards refused), never by a glance that left at once.
        .task(id: post.id) {
            guard spotlightWeekKey != nil, isOwn else { return }
            let key = ReviewPrompt.spotlightOpenedKey(postId: post.id)
            guard !UserDefaults.standard.bool(forKey: key) else { return }
            // The extra beat covers the push animation that brought this screen in.
            let settled = await ReviewPrompt.askWhenSettled(
                .spotlightChosen, user: auth.currentUser, requestReview: requestReview,
                extraDelay: .milliseconds(400)
            ) { !commentFocused && scenePhase == .active }
            if settled { UserDefaults.standard.set(true, forKey: key) }
        }
        // A stranger who follows from the Spotlight note gets the thread once the follow has
        // landed server-side (comments are readable by followers, so asking earlier returns none).
        .onChange(of: feed.confirmedFollowingIds.contains(post.userId)) { _, following in
            guard following, spotlightWeekKey != nil else { return }
            Task { await reloadComments() }
        }
        // Someone else's reaction lands while you're looking at the photo, instead of only after
        // you leave and come back. Keyed on scenePhase as well as the post so a backgrounded app
        // isn't polling, and so returning to the foreground restarts at the fast interval.
        .task(id: LivePollKey(postId: post.id, active: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            let startedAt = Date.now
            while !Task.isCancelled {
                guard let delay = LiveRefresh.reactionPollDelay(elapsed: Date.now.timeIntervalSince(startedAt))
                else { return }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await feed.refreshReactions(postIds: [post.id])
            }
        }
    }

    /// Restarts the poll when either the post or the foreground state changes.
    private struct LivePollKey: Equatable {
        let postId: UUID
        let active: Bool
    }

    /// Seeds the editor from the post's current tags, so saving doesn't wipe what's there.
    // Undo-first (confirmations redesign rule 1), matching `FeedUnitCard`'s three exactly:
    // optimistic commit, server call staged behind the shared undo capsule. This screen also
    // dismisses immediately: the capsule outlives it, and an undo puts the post back in the
    // feed underneath.

    private func deletePost() {
        Haptics.warning()
        let target = post
        let feedService = feed
        let removed = feedService.feed.filter { $0.post.id == target.id }
        withAnimation { feedService.feed.removeAll { $0.post.id == target.id } }
        dismiss()
        UndoCenter.shared.stage(
            title: "Post removed",
            subtitle: "The photo is still in your Darkroom",
            failureText: "Couldn't delete. The post is still up.",
            revert: { feedService.restore(removed) },
            commit: { await feedService.deletePost(id: target.id) != false })
    }

    private func reportPost() {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        let target = post
        let feedService = feed
        UndoCenter.shared.stage(
            title: "Reported. We'll look into it.",
            failureText: "Couldn't send that report",
            commit: { await feedService.reportPost(target, from: uid) })
    }

    private func blockAuthor() {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.warning()
        let authorId = post.userId
        let handle = item.author.handle
        let feedService = feed
        let removed = feedService.feed.filter { $0.author.id == authorId }
        withAnimation { feedService.feed.removeAll { $0.author.id == authorId } }
        dismiss()
        UndoCenter.shared.stage(
            title: "Blocked \(handle), and unfollowed them",
            subtitle: "Reversible in Blocked accounts",
            failureText: "Couldn't block \(handle)",
            revert: { feedService.restore(removed) },
            commit: {
                await feedService.block(authorId, from: uid)
                return feedService.isBlocked(authorId)
            })
    }

    private func beginEditingTags() {
        editingTags = (feed.tagsByPost[post.id] ?? []).compactMap { tag in
            feed.tagProfiles[tag.taggedUserId].map { PendingTag(user: $0, x: tag.x, y: tag.y) }
        }
        showEditTags = true
    }

    private func removeMyTag() {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        Task { await feed.removeMyTag(from: post.id, userId: uid) }
    }

    /// Saves the master, not the card rendition on screen: this genuinely needs `storagePath`.
    ///
    /// Checks the disk cache's raw bytes for this exact object first, the same path
    /// `DarkroomView.share` uses, so a save doesn't re-download the master when it's already on
    /// the device from an earlier repair pass or a previous share this session.
    private func saveToCameraRoll() {
        Task {
            if let raw = await DiskImageCache.loadRaw(path: post.storagePath), let image = UIImage(data: raw) {
                shareItem = ShareImage(image: image,
                                   caption: BrandedExport.Caption(date: post.takenAt))
                return
            }
            guard let saveURL = await feed.signedURL(for: post.storagePath),
                  let (data, _) = try? await URLSession.shared.data(from: saveURL),
                  let image = UIImage(data: data) else {
                Haptics.error()
                return
            }
            DiskImageCache.saveRaw(data, path: post.storagePath)
            shareItem = ShareImage(image: image,
                                   caption: BrandedExport.Caption(date: post.takenAt))
        }
    }

    private var authorRow: some View {
        HStack(spacing: 10) {
            Button { route = ProfileRoute(id: post.userId) } label: {
                HStack(spacing: 10) {
                    // AvatarView resolves the real profile photo and falls back to the initial
                    // itself. This row used to hand-roll the initials circle without ever
                    // requesting the image, so every author here showed a letter even when
                    // they had a photo everywhere else in the app.
                    AvatarView(path: item.author.avatarPath, name: item.author.handle, size: 34)
                    Text(item.author.handle).flimFont(15, weight: .semibold, relativeTo: .body).foregroundStyle(FlimTheme.textPrimary)
                }
            }
            Spacer()
            Text(post.takenAt.formatted(date: .abbreviated, time: .omitted))
                .flimFont(12, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
        }
    }

    /// Adds a heart on a double tap, the way the feed does. It never removes one: a double tap
    /// is an enthusiastic gesture, and having it undo the like you just gave reads as the tap
    /// not registering.
    private func doubleTapLike() {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        if !reduceMotion {
            heartBurst = true
            Task { try? await Task.sleep(for: .milliseconds(650)); heartBurst = false }
        }
        guard !reactions.contains(where: { $0.emoji == "\u{2764}\u{FE0F}" && $0.userId == uid }) else { return }
        Task { await react("\u{2764}\u{FE0F}", userId: uid) }
    }

    /// The write, then the toast if `reactToPost` rolled it back.
    private func react(_ emoji: String, userId: UUID) async {
        guard await !feed.reactToPost(post.id, emoji: emoji, userId: userId, authorId: post.userId) else { return }
        // Keyed: an earlier failure's timer must not take down a later one's toast early.
        reactionToastGeneration += 1
        let generation = reactionToastGeneration
        withAnimation { reactionFailedToast = true }
        try? await Task.sleep(for: .seconds(2))
        guard generation == reactionToastGeneration else { return }
        withAnimation { reactionFailedToast = false }
    }

    private var reactionBar: some View {
        ReactionBar(
            defaults: photoService.reactionDefaults(for: post.photoId),
            counts: Dictionary(grouping: reactions, by: \.emoji).mapValues(\.count),
            mine: Set(reactions.filter { $0.userId == auth.currentUser?.id }.map(\.emoji))
        ) { toggle($0) }
    }

    private var commentsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(comments.isEmpty ? "No comments yet" : "\(comments.count) comment\(comments.count == 1 ? "" : "s")")
                .flimFont(11, weight: .medium, relativeTo: .caption).tracking(1.5)
                .foregroundStyle(FlimTheme.textTertiary)

            ForEach(CommentThreads.build(comments, rootsBefore: CommentThreads.byLikes)) { thread in
                let visible = CommentThreads.visibleReplies(thread, expanded: expandedThreads.contains(thread.id))
                if let root = thread.root {
                    commentRow(root)
                } else {
                    Text("Comment unavailable")
                        .flimFont(12, relativeTo: .subheadline).italic()
                        .foregroundStyle(FlimTheme.textTertiary)
                }
                ForEach(visible.shown) { reply in
                    commentRow(reply).padding(.leading, CommentThreads.replyIndent)
                }
                if visible.hidden > 0 {
                    Button {
                        Haptics.tap()
                        withAnimation(.snappy(duration: 0.22)) { _ = expandedThreads.insert(thread.id) }
                    } label: {
                        Text(CommentThreads.moreRepliesLabel(visible.hidden))
                            .flimFont(11, weight: .medium, relativeTo: .caption)
                            .foregroundStyle(FlimTheme.textTertiary)
                    }
                    .padding(.leading, CommentThreads.replyIndent)
                }
            }
        }
    }

    /// One comment on this page: a top-level comment and a reply look the same, the reply only
    /// indented under its comment by `commentsSection`.
    private func commentRow(_ info: CommentInfo) -> some View {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Button { route = ProfileRoute(id: info.comment.userId) } label: {
                                Text(info.handle)
                                    .flimFont(13, weight: .semibold, relativeTo: .subheadline).foregroundStyle(FlimTheme.textPrimary)
                            }
                            Text(info.comment.createdAt.formatted(.relative(presentation: .named)))
                                .flimFont(10, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
                            if info.comment.userId == auth.currentUser?.id {
                                Button { delete(info) } label: {
                                    Image(systemName: "trash").font(.system(size: 9)).foregroundStyle(FlimTheme.textTertiary)
                                }
                                .accessibilityLabel("Delete your comment")
                                // 9 + 17.5 either side = 44, same reach as everywhere else this small.
                                .expandTapTarget(by: 17.5)
                            } else {
                                // Same rule as the comments sheet: into the comment's thread,
                                // never on your own.
                                Button { reply(to: info) } label: {
                                    Text("Reply").flimFont(10, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
                                }
                                .accessibilityLabel("Reply to \(info.handle)")
                                .expandTapTarget(by: 17.5)
                            }
                        }
                        MentionText(text: info.comment.body, color: FlimTheme.textSecondary) { username in
                            Haptics.tap()
                            Task {
                                if let profile = await feed.fetchProfile(username: username) {
                                    route = ProfileRoute(id: profile.id)
                                }
                            }
                        }
                    }
                    Spacer()
                    // Heart the comment
                    Button { toggleCommentLike(info) } label: {
                        VStack(spacing: 2) {
                            Image(systemName: info.likedByMe ? "heart.fill" : "heart")
                                .font(.system(size: 13))
                                .foregroundStyle(info.likedByMe ? accent : FlimTheme.textTertiary)
                                .contentTransition(.symbolEffect(.replace))
                                .flimSymbolBounce(value: info.likedByMe)
                            if info.likeCount > 0 {
                                Text("\(info.likeCount)").flimFont(10, relativeTo: .caption).foregroundStyle(FlimTheme.textTertiary)
                            }
                        }
                    }
                    .accessibilityLabel(info.likedByMe ? "Unlike comment" : "Like comment")
                    // 13 + 15.5 either side = 44.
                    .expandTapTarget(by: 15.5)
                }
    }

    private func reply(to info: CommentInfo) {
        Haptics.tap()
        draft = prefillingReply(to: info.handle, in: draft)
        replyTarget = info.handle
        replyParentId = info.comment.parentId ?? info.id
        commentFocused = true
    }

    /// Pinned above the keyboard. This screen IS the comment thread (the full list renders
    /// inline above, in `commentsSection`), so there's no separate sheet to route into here the
    /// way the feed's "View all comments" does; the composer stays inline and reads as part of
    /// the PAGE: the page's own opaque ground, full width, square edges, one hairline against
    /// the thread above. Anything more dressed becomes a third surface sandwiched between the
    /// page and the keyboard's own rounded panel, which is exactly what read wrong on device
    /// twice (first a frosted material band, then a rounded sheet-surface card). Two layers on
    /// this screen, never three: the page, and the keyboard.
    private var commentInput: some View {
        CommentComposer(draft: $draft, style: .surface, isSending: sending,
                        replyTarget: $replyTarget,
                        failureText: commentSendFailed ? CommentComposer.sendFailedText : nil,
                        focus: $commentFocused) { send() }
            .onChange(of: draft) { _, new in
                if new.isEmpty { commentSendFailed = false }
            }
            // The banner's X cancels the reply, and with it the thread it was going into.
            .onChange(of: replyTarget) { _, new in
                if new == nil { replyParentId = nil }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(
                FlimTheme.bg
                    .overlay(alignment: .top) {
                        Rectangle().fill((AppInfo.is17 ? FlimTheme.stroke : Color.white.opacity(0.10))).frame(height: 1)
                    }
                    .ignoresSafeArea(edges: .bottom)
            )
    }

    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func load() async {
        url = await feed.signedURL(for: post.cardPath)
        // Seeds the shared cache for a post opened from a profile or Activity, which the feed
        // may never have loaded. Epoch-guarded, and skips a post with a reaction write in flight.
        await feed.refreshReactions(postIds: [post.id])
        await feed.loadTags(for: post.id)
        // Whether this viewer follows the photographer decides the thread on a Spotlight frame;
        // a cold push can land here before the feed has loaded the follow graph.
        if spotlightWeekKey != nil, feed.followingIds.isEmpty, let uid = auth.currentUser?.id {
            await feed.loadFollowing(userId: uid)
        }
        if isOwn, let uid = auth.currentUser?.id {
            await feed.ensureSpotlightPhotographer(photoIds: [post.photoId], userId: uid)
        }
        guard !isSpotlightStranger else { return }
        await reloadComments()
    }

    /// Where the thread would be, for a stranger on a chosen frame: why there is no thread,
    /// and the follow control that would open it.
    private func spotlightStrangerNote(weekKey: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("In Spotlight, \(SpotlightWeekLabel.phrase(weekKey)). Comments stay with the people who follow \(item.author.handle).")
                .flimType(.body)
                .foregroundStyle(FlimTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            FollowButton(userId: post.userId)
        }
    }

    private func reloadComments() async {
        guard let uid = auth.currentUser?.id else { return }
        // A failed read keeps what is on screen, and on a first load falls back to the feed's
        // cached thread for this post, rather than reading as "No comments yet" (audit A-4).
        if let fresh = await feed.fetchComments(postId: post.id, currentUserId: uid) {
            comments = fresh
        } else if comments.isEmpty, let cached = feed.commentsByPost[post.id] {
            comments = cached
        }
    }

    private func toggleCommentLike(_ info: CommentInfo) {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        // Optimistic update, local list AND the shared feed cache, so the feed card reflects
        // the change immediately instead of staying stale until a refresh.
        if let i = comments.firstIndex(where: { $0.id == info.id }) {
            comments[i].likedByMe.toggle()
            comments[i].likeCount += comments[i].likedByMe ? 1 : -1
        }
        if var cached = feed.commentsByPost[post.id], let i = cached.firstIndex(where: { $0.id == info.id }) {
            cached[i].likedByMe.toggle()
            cached[i].likeCount += cached[i].likedByMe ? 1 : -1
            feed.commentsByPost[post.id] = cached
        }
        Task {
            if info.likedByMe { await feed.unlikeComment(id: info.comment.id, userId: uid) }
            else { await feed.likeComment(id: info.comment.id, userId: uid) }
            await reloadComments()
        }
    }

    /// Same path as the feed card: `reactToPost` applies the change to the shared cache at once
    /// and rolls it back with `Haptics.error()` if the write never lands, and this screen's toast
    /// says so.
    private func toggle(_ emoji: String) {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        Task { await react(emoji, userId: uid) }
    }

    private func send() {
        guard let uid = auth.currentUser?.id, canSend else { return }
        let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = replyTarget
        let parent = replyParentId
        draft = ""
        replyTarget = nil
        replyParentId = nil
        commentFocused = false
        commentSendFailed = false
        sending = true
        Task {
            // The Bool-returning wrapper, same as `CommentsSheet.send()`: `addComment` alone
            // returns nil on failure with nothing here checking it, which is how a comment
            // that never reached the server still cleared the draft as if it had.
            let ok = await feed.commentOnPost(post.id, body: body, userId: uid, authorId: post.userId,
                                              commenter: auth.currentUser, parentId: parent)
            await reloadComments()
            sending = false
            if ok, let parent { expandedThreads.insert(parent) }
            if !ok {
                draft = body   // don't lose what they typed, restore and let them retry
                replyTarget = target
                replyParentId = parent
                commentSendFailed = true
                Haptics.error()
                ReviewPrompt.noteVisibleFailure()
                AccessibilityNotification.Announcement(CommentComposer.sendFailedText).post()
            }
        }
    }

    private func delete(_ info: CommentInfo) {
        Task {
            await feed.deleteComment(id: info.comment.id)
            await reloadComments()
        }
    }
}

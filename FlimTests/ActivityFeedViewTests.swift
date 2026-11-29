import Testing
import XCTest
@testable import Flim

/// `buildActivityThumbURLs` builds the Activity screen's postId -> signed-thumbnail-URL lookup.
/// The regression this guards against: it used to use `Dictionary(uniqueKeysWithValues:)`,
/// which fatally crashes on a duplicate key, and multiple activity items legitimately share
/// the same post (two reactions on one photo, a reaction and a comment on the same photo,
/// several tags in one photo), so that crashed the app the instant Activity was opened with
/// any of those ordinary, common cases in the list.
final class ActivityFeedViewTests: XCTestCase {
    private func profile(_ username: String = "someone") -> UserProfile {
        UserProfile(id: UUID(), username: username, avatarPath: nil, bio: nil,
                    displayName: nil, coverPath: nil, createdAt: .now)
    }

    private func post(id: UUID = UUID(), userId: UUID = UUID(), thumbPath: String) -> Post {
        Post(id: id, userId: userId, photoId: UUID(), storagePath: "\(thumbPath)-full",
             thumbPath: thumbPath, feedPath: nil, takenAt: .now, caption: nil, createdAt: .now)
    }

    private func item(kind: ActivityItem.Kind, post: Post? = nil) -> ActivityItem {
        ActivityItem(kind: kind, actor: profile(), date: .now, postId: post?.id,
                     post: post, postAuthor: post.map { _ in profile() })
    }

    /// Two reactions on the same photo, the exact shape that used to crash the app.
    func testMultipleItemsSharingAPostDoNotCrashAndProduceOneEntry() {
        let shared = post(thumbPath: "shared.jpg")
        let url = URL(string: "https://example.com/shared.jpg")!
        let items = [
            item(kind: .like("❤️"), post: shared),
            item(kind: .comment("nice!"), post: shared)
        ]

        let result = buildActivityThumbURLs(items: items, urlsByPath: ["shared.jpg": url])

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[shared.id], url)
    }

    /// `.follow` items carry no post, they must not appear in the thumbnail lookup at all.
    func testFollowItemsAreExcluded() {
        let items = [item(kind: .follow)]
        XCTAssertTrue(buildActivityThumbURLs(items: items, urlsByPath: [:]).isEmpty)
    }

    /// A post whose thumbnail URL wasn't resolved (a signing failure, say) is dropped rather
    /// than crashing or inserting a nil.
    func testPostWithNoMatchingURLIsDroppedGracefully() {
        let orphan = post(thumbPath: "missing.jpg")
        let items = [item(kind: .tagged, post: orphan)]
        XCTAssertTrue(buildActivityThumbURLs(items: items, urlsByPath: [:]).isEmpty)
    }

    /// Two distinct posts resolve to two distinct entries.
    func testDistinctPostsEachGetTheirOwnEntry() {
        let postA = post(thumbPath: "a.jpg")
        let postB = post(thumbPath: "b.jpg")
        let urlA = URL(string: "https://example.com/a.jpg")!
        let urlB = URL(string: "https://example.com/b.jpg")!
        let items = [item(kind: .like("🔥"), post: postA), item(kind: .tagged, post: postB)]

        let result = buildActivityThumbURLs(items: items, urlsByPath: ["a.jpg": urlA, "b.jpg": urlB])

        XCTAssertEqual(result[postA.id], urlA)
        XCTAssertEqual(result[postB.id], urlB)
    }
}

/// `activityActionText`, the sentence-per-kind logic behind each Activity row.
///
/// Regression this guards: a push exists ("N people reacted to a photo you're in",
/// `send-social-push`) for a reaction on a post you're TAGGED in but don't own, and until
/// `.likeTagged` existed the app had no row for that event at all, opening Activity from that
/// push showed nothing. This pins that `.likeTagged` renders its own, correctly-worded sentence
/// rather than reusing `.like`'s "to your photo" (false: the viewer doesn't own the post).
final class ActivityActionTextTests: XCTestCase {
    @MainActor
    func testOwnPostReactionSaysYourPhoto() {
        XCTAssertEqual(activityActionText(.like("❤️")), "reacted ❤️ to your photo")
    }

    @MainActor
    func testTaggedPostReactionSaysAPhotoYoureIn() {
        // Matches the push's own wording, "to a photo you're in", so the sentence you land on
        // from the push agrees with the one that sent it.
        XCTAssertEqual(activityActionText(.likeTagged("🔥")), "reacted 🔥 to a photo you're in")
    }

    @MainActor
    func testTaggedPostReactionNeverClaimsOwnership() {
        let text = activityActionText(.likeTagged("😍"))
        XCTAssertFalse(text.contains("your photo"), "`.likeTagged` must never say \"your photo\": \(text)")
    }

    @MainActor
    func testOtherKindsAreUnaffected() {
        XCTAssertEqual(activityActionText(.comment("nice!")), "commented: “nice!”")
        XCTAssertEqual(activityActionText(.follow), "started following you")
        XCTAssertEqual(activityActionText(.tagged), "tagged you in a photo")
    }

    /// `.commentLiked` carries the LIKED comment's own body, quoted the same way `.comment` quotes
    /// the comment itself, so the row reads as "which comment got liked" rather than a bare "liked
    /// your comment" with nothing to identify it.
    @MainActor
    func testCommentLikedQuotesTheLikedCommentsBody() {
        XCTAssertEqual(activityActionText(.commentLiked("nice!")), "liked your comment: “nice!”")
    }

    /// `.mentioned` is the fix for the reported bug: an @mention in a comment (a post's or a roll
    /// photo's) must read as an explicit summons, not a generic "commented" row.
    @MainActor
    func testMentionedQuotesWhatTheyWrote() {
        XCTAssertEqual(activityActionText(.mentioned("check this out @sam")),
                       "mentioned you: “check this out @sam”")
    }

    /// `.rollPhotoComment` reads exactly like `.comment`: the two are told apart by WHERE they
    /// route (a roll's viewer vs. `PostDetailView`, see `ActivityDestinationTests` below), not by
    /// wording.
    @MainActor
    func testRollPhotoCommentReadsLikeAnOrdinaryComment() {
        XCTAssertEqual(activityActionText(.rollPhotoComment("love this shot")),
                       "commented: “love this shot”")
    }

    /// `.rollPhotoReaction` reads exactly like `.like` ("to your photo"): a roll photo you own
    /// reacted to is still your own photo, unlike `.likeTagged`.
    @MainActor
    func testRollPhotoReactionSaysYourPhoto() {
        XCTAssertEqual(activityActionText(.rollPhotoReaction("🔥")), "reacted 🔥 to your photo")
    }

    /// `.threadComment` (the "also commented" thread push, closing the last push-only gap) reads
    /// distinctly from `.comment`: "also", never the plain "commented", so a thread participant
    /// doesn't mistake it for their own photo getting commented on.
    @MainActor
    func testThreadCommentSaysAlsoCommented() {
        XCTAssertEqual(activityActionText(.threadComment("count me in")),
                       "also commented: “count me in”")
    }

    @MainActor
    func testRollPhotoThreadCommentNamesARollPhoto() {
        XCTAssertEqual(activityActionText(.rollPhotoThreadComment("same here")),
                       "also commented on a roll photo: “same here”")
    }
}

/// `activityDestination(for:)`: where tapping an Activity row should go. The regression this
/// guards is the reported bug's tap-through half: a roll photo has no `Post`, so before this
/// existed, nothing routed a roll-photo event anywhere sensible; `openDestination` fell through to
/// whatever `item.post`/`item.postAuthor` happened to be (nil for a roll photo), which meant
/// nothing happened at all when a mention row was tapped.
final class ActivityDestinationTests: XCTestCase {
    private func profile(_ username: String = "someone") -> UserProfile {
        UserProfile(id: UUID(), username: username, avatarPath: nil, bio: nil,
                    displayName: nil, coverPath: nil, createdAt: .now)
    }

    private func post(userId: UUID = UUID()) -> Post {
        Post(id: UUID(), userId: userId, photoId: UUID(), storagePath: "full.jpg",
             thumbPath: "thumb.jpg", feedPath: nil, takenAt: .now, caption: nil, createdAt: .now)
    }

    /// A roll-photo event (any kind carrying `rollId`) routes to the roll, never to a post, even
    /// when (implausibly) both `rollId` and `post` are somehow set: a roll photo is never also a
    /// `Post`, but `rollId` alone is what a real roll-photo row carries, so it must win.
    ///
    /// Also pins the `photoId`/`comments` riders against `send-social-push`'s own rule for the
    /// equivalent "reveal" push: a mention has a thread worth opening to (`comments: true`), same
    /// as a comment; a bare reaction does not.
    func testRollPhotoMentionRoutesToTheRollAndPhotoWithComments() {
        let rollId = UUID()
        let photoId = UUID()
        let item = ActivityItem(kind: .mentioned("hey @you"), actor: profile(), date: .now,
                                 postId: nil, post: nil, postAuthor: nil,
                                 rollId: rollId, rollPhotoId: photoId, rollPhotoDisplayPath: "photo.jpg")
        XCTAssertEqual(activityDestination(for: item), .roll(rollId: rollId, photoId: photoId, comments: true))
    }

    func testRollPhotoCommentRoutesToTheRollAndPhotoWithComments() {
        let rollId = UUID()
        let photoId = UUID()
        let item = ActivityItem(kind: .rollPhotoComment("nice"), actor: profile(), date: .now,
                                 postId: nil, post: nil, postAuthor: nil,
                                 rollId: rollId, rollPhotoId: photoId, rollPhotoDisplayPath: "photo.jpg")
        XCTAssertEqual(activityDestination(for: item), .roll(rollId: rollId, photoId: photoId, comments: true))
    }

    func testRollPhotoReactionRoutesToTheRollAndPhotoWithoutComments() {
        let rollId = UUID()
        let photoId = UUID()
        let item = ActivityItem(kind: .rollPhotoReaction("❤️"), actor: profile(), date: .now,
                                 postId: nil, post: nil, postAuthor: nil,
                                 rollId: rollId, rollPhotoId: photoId, rollPhotoDisplayPath: "photo.jpg")
        XCTAssertEqual(activityDestination(for: item), .roll(rollId: rollId, photoId: photoId, comments: false))
    }

    /// A roll-photo row whose `rollPhotoId` never arrived (a defensive case, every real query now
    /// selects `photo_id`) still routes to the roll itself rather than being dropped.
    func testRollPhotoRowWithNoPhotoIdStillRoutesToTheRoll() {
        let rollId = UUID()
        let item = ActivityItem(kind: .rollPhotoComment("nice"), actor: profile(), date: .now,
                                 postId: nil, post: nil, postAuthor: nil,
                                 rollId: rollId, rollPhotoDisplayPath: "photo.jpg")
        XCTAssertEqual(activityDestination(for: item), .roll(rollId: rollId, photoId: nil, comments: true))
    }

    /// A mention on a POST (not a roll photo) opens that post, exactly like `.comment` does, since
    /// it carries a real `post`/`postAuthor` pair and no `rollId`.
    func testPostMentionRoutesToThePost() {
        let author = profile("author")
        let p = post(userId: author.id)
        let item = ActivityItem(kind: .mentioned("hey @you"), actor: profile(), date: .now,
                                 postId: p.id, post: p, postAuthor: author)
        XCTAssertEqual(activityDestination(for: item), .post(FeedItem(post: p, author: author)))
    }

    func testOrdinaryPostCommentRoutesToThePost() {
        let author = profile("author")
        let p = post(userId: author.id)
        let item = ActivityItem(kind: .comment("nice!"), actor: profile(), date: .now,
                                 postId: p.id, post: p, postAuthor: author)
        XCTAssertEqual(activityDestination(for: item), .post(FeedItem(post: p, author: author)))
    }

    /// `.follow` carries neither a post nor a roll: it opens the actor's profile.
    func testFollowRoutesToTheActorsProfile() {
        let actor = profile()
        let item = ActivityItem(kind: .follow, actor: actor, date: .now, postId: nil)
        XCTAssertEqual(activityDestination(for: item), .profile(userId: actor.id))
    }

    /// A row that WAS about a post (`postId` set) but whose post never resolved (deleted, or the
    /// author blocked either way since) must not fall through to the actor's profile: that
    /// silently sent someone to a stranger's page with no explanation. It routes `.unavailable`
    /// instead, so the caller can say why in place and leave the row retryable-looking (there's
    /// nothing to retry, but nothing pretends to have worked either).
    func testPostBasedRowWhosePostNeverResolvedIsUnavailable() {
        let item = ActivityItem(kind: .comment("nice!"), actor: profile(), date: .now,
                                 postId: UUID(), post: nil, postAuthor: nil)
        XCTAssertEqual(activityDestination(for: item), .unavailable)
    }

    /// Same rule for a reaction row, not just a comment: the discriminator is `postId`, not the
    /// kind.
    func testReactionOnAPostThatNoLongerResolvesIsUnavailable() {
        let item = ActivityItem(kind: .like("❤️"), actor: profile(), date: .now,
                                 postId: UUID(), post: nil, postAuthor: nil)
        XCTAssertEqual(activityDestination(for: item), .unavailable)
    }

    /// A roll-photo row never carries `postId` at all, so a missing `post` there must keep
    /// routing to the roll (already covered above), never to `.unavailable`.
    func testRollPhotoRowNeverBecomesUnavailable() {
        let rollId = UUID()
        let item = ActivityItem(kind: .rollPhotoReaction("❤️"), actor: profile(), date: .now,
                                 postId: nil, post: nil, postAuthor: nil, rollId: rollId)
        XCTAssertNotEqual(activityDestination(for: item), .unavailable)
    }

    /// A thread comment on a post you commented on but do not own routes exactly like an ordinary
    /// `.comment`: the post, with the thread open (`PostDetailView` always shows its own comments).
    func testPostThreadCommentRoutesToThePost() {
        let author = profile("author")
        let p = post(userId: author.id)
        let item = ActivityItem(kind: .threadComment("me too"), actor: profile(), date: .now,
                                 postId: p.id, post: p, postAuthor: author)
        XCTAssertEqual(activityDestination(for: item), .post(FeedItem(post: p, author: author)))
    }

    /// A roll-photo thread comment routes to the roll and photo WITH comments, same as
    /// `.rollPhotoComment` and `.mentioned`: it has a thread worth opening to.
    func testRollPhotoThreadCommentRoutesToTheRollAndPhotoWithComments() {
        let rollId = UUID()
        let photoId = UUID()
        let item = ActivityItem(kind: .rollPhotoThreadComment("same here"), actor: profile(), date: .now,
                                 postId: nil, post: nil, postAuthor: nil,
                                 rollId: rollId, rollPhotoId: photoId, rollPhotoDisplayPath: "photo.jpg")
        XCTAssertEqual(activityDestination(for: item), .roll(rollId: rollId, photoId: photoId, comments: true))
    }

    // MARK: - v2 batch 2: thread rows open the sheet over Activity, photo rows open the post

    func testThreadRowsOpenThePostWithTheComposerFocusedAndPhotoRowsOpenItPlain() {
        XCTAssertTrue(activityOpensThread(.comment("hi")))
        XCTAssertTrue(activityOpensThread(.commentLiked("hi")))
        XCTAssertTrue(activityOpensThread(.mentioned("@you")))
        XCTAssertTrue(activityOpensThread(.threadComment("me too")))
        XCTAssertFalse(activityOpensThread(.like("❤️")))
        XCTAssertFalse(activityOpensThread(.likeTagged("❤️")))
        XCTAssertFalse(activityOpensThread(.tagged))
        XCTAssertFalse(activityOpensThread(.follow))
    }
}

// MARK: - The tab dots (2026-09-19)

/// A failed `feed_unseen_count` (offline on foreground) leaves the Feed dot alone (1.6.1, A-10).
@Suite struct TabSignalsFailedCountTests {
    @Test func failedUnseenCountKeepsALitDot() {
        #expect(TabSignals.feedDotAfterRefresh(unseenShots: nil, unreadActivity: 0, current: true))
    }

    @Test func failedUnseenCountDoesNotLightADarkDot() {
        #expect(!TabSignals.feedDotAfterRefresh(unseenShots: nil, unreadActivity: 0, current: false))
    }

    @Test func failedUnseenCountStillLetsActivityLightIt() {
        #expect(TabSignals.feedDotAfterRefresh(unseenShots: nil, unreadActivity: 2, current: false))
    }

    @Test func realAnswerDecidesOnItsOwn() {
        #expect(!TabSignals.feedDotAfterRefresh(unseenShots: 0, unreadActivity: 0, current: true))
        #expect(TabSignals.feedDotAfterRefresh(unseenShots: 3, unreadActivity: 0, current: false))
    }
}

/// The Feed dot lit on most opens with nothing new (2026-11-29): the server's seven-day count
/// and the loaded feed both wrote it on every foreground, and the later answer won.
@Suite struct TabSignalsFeedKeepsDotTests {
    @Test func aLoadedFeedKeepsItsDarkDotAgainstAnOldUnseenShot() {
        #expect(!TabSignals.feedDotAfterRefresh(unseenShots: 4, unreadActivity: 0, current: false, feedKeepsDot: true))
    }

    @Test func aLoadedFeedKeepsItsLitDotAgainstAZeroCount() {
        #expect(TabSignals.feedDotAfterRefresh(unseenShots: 0, unreadActivity: 0, current: true, feedKeepsDot: true))
    }

    @Test func beforeTheFeedLoadsTheCountStillLightsIt() {
        #expect(TabSignals.feedDotAfterRefresh(unseenShots: 4, unreadActivity: 0, current: false, feedKeepsDot: false))
    }

    @MainActor @Test func theFeedKeepsTheDotOnlyForItsOwnAccount() {
        let signals = TabSignals()
        #expect(!signals.feedKeepsDot)
        signals.feedTookOverDot()
        #expect(signals.feedKeepsDot)
        signals.resetForAccountChange()
        #expect(!signals.feedKeepsDot)
        signals.feedTookOverDot()
        AccountEpoch.bump()
        #expect(!signals.feedKeepsDot)
    }
}

/// Before the feed has loaded, the dot judges the feed's first page against this phone's marks,
/// as the feed itself will: an old unseen shot further down lit it on every launch (2026-11-29).
@Suite struct TabSignalsFirstPageTests {
    let me = UUID()

    func item(by author: UUID, ageInDays: Double = 0, id: UUID = UUID()) -> FeedItem {
        let profile = UserProfile(id: author, username: "u", avatarPath: nil, bio: nil,
                                  displayName: nil, coverPath: nil, createdAt: .now)
        let at = Date.now.addingTimeInterval(-ageInDays * 86400)
        return FeedItem(post: Post(id: id, userId: author, photoId: UUID(), storagePath: "full.jpg",
                                   thumbPath: nil, feedPath: nil, takenAt: at, caption: nil, createdAt: at),
                        author: profile)
    }

    @Test func aFirstPageAllSeenLeavesTheDotOff() {
        let page = [item(by: UUID()), item(by: UUID())]
        let shots = TabSignals.unseenOnFirstPage(page, currentUserId: me, isSeen: { _ in true })
        #expect(shots == 0)
        #expect(!TabSignals.feedDotAfterRefresh(unseenShots: shots, unreadActivity: 0, current: false))
    }

    @Test func aFriendsUnseenShotOnTheFirstPageLightsIt() {
        let fresh = UUID()
        let page = [item(by: UUID(), id: fresh), item(by: UUID())]
        let shots = TabSignals.unseenOnFirstPage(page, currentUserId: me, isSeen: { $0 != fresh })
        #expect(shots == 1)
    }

    @Test func yourOwnShotsNeverCount() {
        let shots = TabSignals.unseenOnFirstPage([item(by: me)], currentUserId: me, isSeen: { _ in false })
        #expect(shots == 0)
    }

    @Test func shotsPastTheFeedsSevenDaysNeverCount() {
        let shots = TabSignals.unseenOnFirstPage([item(by: UUID(), ageInDays: 8)], currentUserId: me,
                                                 isSeen: { _ in false })
        #expect(shots == 0)
    }

    @Test func anEmptyOrFailedReadKeepsTheDotAsItWas() {
        let shots = TabSignals.unseenOnFirstPage([], currentUserId: me, isSeen: { _ in false })
        #expect(shots == nil)
        #expect(TabSignals.feedDotAfterRefresh(unseenShots: shots, unreadActivity: 0, current: true))
    }
}

final class TabSignalsTests: XCTestCase {
    func testFeedDotLightsForUnseenPostsOrUnreadActivity() {
        XCTAssertTrue(TabSignals.feedDot(unseen: true, unreadActivity: 0))
        XCTAssertTrue(TabSignals.feedDot(unseen: false, unreadActivity: 1))
        XCTAssertFalse(TabSignals.feedDot(unseen: false, unreadActivity: 0))
    }

    func testRollsDotLightsForADevelopedRollNotYetWatched() {
        let now = Date()
        func roll(_ revealAt: Date) -> Roll {
            Roll(id: UUID(), name: "r", inviteCode: "ABC123", createdBy: UUID(), createdAt: now.addingTimeInterval(-86400), coverPath: nil, revealAt: revealAt, parentRollId: nil)
        }
        let developed = roll(now.addingTimeInterval(-60)), pending = roll(now.addingTimeInterval(3600))
        XCTAssertTrue(TabSignals.rollsDot(rolls: [developed, pending], revealSeen: { _ in false }, now: now))
        XCTAssertFalse(TabSignals.rollsDot(rolls: [developed], revealSeen: { $0 == developed.id }, now: now))
        XCTAssertFalse(TabSignals.rollsDot(rolls: [pending], revealSeen: { _ in false }, now: now))
        XCTAssertFalse(TabSignals.rollsDot(rolls: [], revealSeen: { _ in false }, now: now))
    }
}

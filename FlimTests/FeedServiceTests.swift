import Testing
import XCTest
@testable import Flim

/// A failed read is not an empty result (1.6.1, audit section A). The network reads themselves
/// hit the live client, so these pin the one writer each read goes through: `nil` (failed)
/// changes nothing, and an answer is applied exactly.
@MainActor
@Suite struct FeedServiceFailedReadTests {
    private func tag(on postId: UUID, user: UUID = UUID()) -> PostTag {
        PostTag(id: UUID(), postId: postId, taggedUserId: user, x: 0.5, y: 0.5)
    }

    @Test func failedFollowsReadLeavesFollowingUnchanged() {
        let service = FeedService()
        let friend = UUID()
        service.followingIds = [friend]
        service.confirmedFollowingIds = [friend]

        #expect(service.applyFollowingRead(nil) == false)
        #expect(service.followingIds == [friend])
        #expect(service.confirmedFollowingIds == [friend])
    }

    @Test func followsReadThatLandedReplacesBothSets() {
        let service = FeedService()
        service.followingIds = [UUID()]
        let fresh: Set<UUID> = [UUID(), UUID()]

        #expect(service.applyFollowingRead(fresh))
        #expect(service.followingIds == fresh)
        #expect(service.confirmedFollowingIds == fresh)
    }

    /// A real empty answer (you unfollowed everyone) still lands; only a failure is ignored.
    @Test func emptyFollowsAnswerIsStillAnAnswer() {
        let service = FeedService()
        service.followingIds = [UUID()]

        #expect(service.applyFollowingRead([]))
        #expect(service.followingIds.isEmpty)
    }

    @Test func tagsReadMissingARequestedPostClearsThatPost() {
        let service = FeedService()
        let untagged = UUID()
        let stillTagged = UUID()
        let kept = tag(on: stillTagged)
        service.tagsByPost = [untagged: [tag(on: untagged)], stillTagged: [tag(on: stillTagged)]]

        service.applyTagRead(FeedService.TagRead(tags: [stillTagged: [kept]], profiles: [:]),
                             requested: [untagged, stillTagged])

        #expect(service.tagsByPost[untagged]?.isEmpty == true)
        #expect(service.tagsByPost[stillTagged]?.map(\.id) == [kept.id])
        #expect(service.isTagged(kept.taggedUserId, in: stillTagged))
    }

    @Test func failedTagsReadChangesNothing() {
        let service = FeedService()
        let postId = UUID()
        let existing = tag(on: postId)
        let profile = UserProfile(id: existing.taggedUserId, username: "a", avatarPath: nil, bio: nil,
                                  displayName: nil, coverPath: nil, createdAt: .now)
        service.tagsByPost = [postId: [existing]]
        service.tagProfiles = [profile.id: profile]

        service.applyTagRead(nil, requested: [postId])

        #expect(service.tagsByPost[postId]?.map(\.id) == [existing.id])
        #expect(service.tagProfiles[profile.id] == profile)
    }

    /// Posts that weren't asked about are none of this read's business.
    @Test func tagsReadLeavesPostsItWasNotAskedAbout() {
        let service = FeedService()
        let asked = UUID()
        let other = UUID()
        let otherTag = tag(on: other)
        service.tagsByPost = [other: [otherTag]]

        service.applyTagRead(FeedService.TagRead(tags: [:], profiles: [:]), requested: [asked])

        #expect(service.tagsByPost[asked]?.isEmpty == true)
        #expect(service.tagsByPost[other]?.map(\.id) == [otherTag.id])
    }

    /// A batch read that left before a tag edit must not land after it and erase the new tag.
    @Test func tagsReadOlderThanAnEditLeavesThatPost() {
        let service = FeedService()
        let edited = UUID()
        let untouched = UUID()
        let readStart = service.tagWriteClock
        service.markTagWrite(edited)
        let added = tag(on: edited)
        service.tagsByPost = [edited: [added], untouched: [tag(on: untouched)]]

        service.applyTagRead(FeedService.TagRead(tags: [:], profiles: [:]),
                             requested: [edited, untouched], readStartedAt: readStart)

        #expect(service.tagsByPost[edited]?.map(\.id) == [added.id])
        #expect(service.tagsByPost[untouched]?.isEmpty == true)

        // A read sent after the edit applies as usual.
        service.applyTagRead(FeedService.TagRead(tags: [:], profiles: [:]),
                             requested: [edited], readStartedAt: service.tagWriteClock)
        #expect(service.tagsByPost[edited]?.isEmpty == true)
    }

    private func reaction(on postId: UUID, emoji: String = "\u{2764}\u{FE0F}") -> PostReaction {
        PostReaction(id: UUID(), postId: postId, userId: UUID(), emoji: emoji)
    }

    /// A `refreshReactions` poll already in flight when a push's reaction button lands
    /// (`noteReactionMadeElsewhere`) must not overwrite it with the pre-reaction snapshot it
    /// fetched before the poll started.
    @Test func reactionsReadOlderThanAPushReactionLeavesThatPost() {
        let service = FeedService()
        let postId = UUID()
        let untouched = UUID()
        let readStart = service.reactionWriteClock
        service.reactionsByPost = [postId: [], untouched: [reaction(on: untouched)]]

        service.noteReactionMadeElsewhere(postId: postId, emoji: "\u{2764}\u{FE0F}", userId: UUID())

        service.applyReactionsRead([postId: [], untouched: []], requested: [postId, untouched], readStartedAt: readStart)

        #expect(service.reactionsByPost[postId]?.count == 1)
        #expect(service.reactionsByPost[untouched]?.isEmpty == true)
    }

    private func comment(on postId: UUID) -> CommentInfo {
        CommentInfo(comment: PostComment(id: UUID(), postId: postId, userId: UUID(), body: "hi", createdAt: .now),
                    author: nil, likeCount: 0, likedByMe: false)
    }

    /// A post opened from a notification is usually not on the feed's first page. The feed's own
    /// reload used to replace the caches with that page's answer, so the open post's reactions
    /// vanished until its poll came round, 8 seconds later.
    @Test func pageReadLeavesPostsItWasNotAskedAbout() {
        let service = FeedService()
        let onPage = UUID()
        let opened = UUID()
        let openedReaction = reaction(on: opened)
        let openedComment = comment(on: opened)
        service.reactionsByPost = [opened: [openedReaction]]
        service.commentsByPost = [opened: [openedComment]]

        service.applyPageRead(reactions: [onPage: [reaction(on: onPage)]], comments: [:], requested: [onPage])

        #expect(service.reactionsByPost[opened]?.map(\.id) == [openedReaction.id])
        #expect(service.commentsByPost[opened]?.map(\.id) == [openedComment.id])
        #expect(service.reactionsByPost[onPage]?.count == 1)
    }

    /// A post on the page whose last reaction was removed is absent from the answer; it must read
    /// as zero, not keep the withdrawn reaction.
    @Test func pageReadMissingARequestedPostClearsThatPost() {
        let service = FeedService()
        let postId = UUID()
        service.reactionsByPost = [postId: [reaction(on: postId)]]
        service.commentsByPost = [postId: [comment(on: postId)]]

        service.applyPageRead(reactions: [:], comments: [:], requested: [postId])

        #expect(service.reactionsByPost[postId]?.isEmpty == true)
        #expect(service.commentsByPost[postId]?.isEmpty == true)
    }

    @Test func failedPageReadChangesNothing() {
        let service = FeedService()
        let postId = UUID()
        let existing = reaction(on: postId)
        let existingComment = comment(on: postId)
        service.reactionsByPost = [postId: [existing]]
        service.commentsByPost = [postId: [existingComment]]

        service.applyPageRead(reactions: nil, comments: nil, requested: [postId])

        #expect(service.reactionsByPost[postId]?.map(\.id) == [existing.id])
        #expect(service.commentsByPost[postId]?.map(\.id) == [existingComment.id])
    }
}

/// `FeedService`'s pure cache-maintenance helpers. `FeedService` is `@MainActor`, so these tests
/// hop to the main actor too, XCTest's async test methods handle the actor hop fine.
@MainActor
final class FeedServiceTests: XCTestCase {

    // MARK: - purgeCachedContent

    private func comment(userId: UUID, postId: UUID, likeCount: Int = 0,
                          createdAt: Date = .now) -> CommentInfo {
        let raw = PostComment(id: UUID(), postId: postId, userId: userId, body: "hi", createdAt: createdAt)
        return CommentInfo(comment: raw, author: nil, likeCount: likeCount, likedByMe: false)
    }

    /// Seeds all three caches with entries from a just-blocked user and other users, then asserts
    /// only the blocked user's entries are removed and everyone else survives untouched.
    func testPurgeCachedContentRemovesOnlyTheBlockedUsersEntries() async {
        let service = FeedService()
        let blocked = UUID()
        let other = UUID()
        let postA = UUID()
        let postB = UUID()

        service.reactionsByPost = [
            postA: [
                PostReaction(id: UUID(), postId: postA, userId: blocked, emoji: "🔥"),
                PostReaction(id: UUID(), postId: postA, userId: other, emoji: "❤️")
            ]
        ]
        service.commentsByPost = [
            postB: [comment(userId: blocked, postId: postB), comment(userId: other, postId: postB)]
        ]
        service.tagsByPost = [
            postA: [
                PostTag(id: UUID(), postId: postA, taggedUserId: blocked, x: 0.5, y: 0.5),
                PostTag(id: UUID(), postId: postA, taggedUserId: other, x: 0.2, y: 0.2)
            ]
        ]

        service.purgeCachedContent(from: blocked)

        XCTAssertEqual(service.reactionsByPost[postA]?.map(\.userId), [other])
        XCTAssertEqual(service.commentsByPost[postB]?.map(\.comment.userId), [other])
        XCTAssertEqual(service.tagsByPost[postA]?.map(\.taggedUserId), [other])
    }

    // MARK: - FollowRelationship (follows-me / I-follow button label + badge)

    func testButtonLabelWhenNeitherFollows() {
        XCTAssertEqual(FeedService.FollowRelationship.buttonLabel(following: false, followsMe: false), "Follow")
    }

    func testButtonLabelWhenTheyFollowMeButIDoNotFollowBack() {
        XCTAssertEqual(FeedService.FollowRelationship.buttonLabel(following: false, followsMe: true), "Follow back")
    }

    func testButtonLabelWhenIFollowButTheyDoNotFollowMe() {
        XCTAssertEqual(FeedService.FollowRelationship.buttonLabel(following: true, followsMe: false), "Following")
    }

    func testButtonLabelWhenBothFollowEachOther() {
        // Mutual: "Following" wins, there's nothing left to prompt a follow-back for.
        XCTAssertEqual(FeedService.FollowRelationship.buttonLabel(following: true, followsMe: true), "Following")
    }

    func testFollowsYouBadgeShowsOnlyWhenTheyFollowMe() {
        XCTAssertTrue(FeedService.FollowRelationship.showsFollowsYouBadge(followsMe: true))
        XCTAssertFalse(FeedService.FollowRelationship.showsFollowsYouBadge(followsMe: false))
    }

    // MARK: - followsMe / isFollowing

    func testFollowsMeReadsTheFollowerIdsSetIndependentlyOfFollowingIds() {
        let service = FeedService()
        let them = UUID()
        service.followerIds = [them]
        XCTAssertTrue(service.followsMe(them))
        XCTAssertFalse(service.isFollowing(them))
    }

    /// A launch starts from the cached graph, so a request that landed since is missing until
    /// the page checks that one edge. Before the check, the page offers Add friend.
    func testARequestNewerThanTheCachedGraphShowsAsAddBack() {
        let service = FeedService()
        let newcomer = UUID()
        service.followerIds = [UUID()]
        XCTAssertEqual(FeedService.FollowRelationship.buttonLabel(following: false, followsMe: service.followsMe(newcomer)),
                       FeedService.FollowRelationship.buttonLabel(following: false, followsMe: false))
        service.applyFollowsMeRead(newcomer, follows: true)
        XCTAssertTrue(service.followsMe(newcomer))
        XCTAssertEqual(FeedService.FollowRelationship.buttonLabel(following: false, followsMe: service.followsMe(newcomer)),
                       FeedService.FollowRelationship.buttonLabel(following: false, followsMe: true))
    }

    func testAWithdrawnRequestLeavesTheFollowerSet() {
        let service = FeedService()
        let them = UUID()
        service.followerIds = [them]
        service.applyFollowsMeRead(them, follows: false)
        XCTAssertFalse(service.followsMe(them))
    }

    // MARK: - resetForAccountChange clears followerIds too

    func testResetForAccountChangeClearsFollowerIds() {
        let service = FeedService()
        service.followerIds = [UUID()]
        service.resetForAccountChange()
        XCTAssertTrue(service.followerIds.isEmpty)
    }

    /// Without this, a departing account's in-flight `markTagWrite` landing after the incoming
    /// account signs in could still outrank a read started for the SAME post id under the new
    /// account, since the clock itself never reset.
    func testResetForAccountChangeClearsTagWriteHistorySoAStaleWriteCannotSuppressTheNextRead() {
        let service = FeedService()
        let postId = UUID()
        let readStart = service.tagWriteClock
        service.markTagWrite(postId)

        service.resetForAccountChange()

        let fresh = PostTag(id: UUID(), postId: postId, taggedUserId: UUID(), x: 0.5, y: 0.5)
        service.applyTagRead(FeedService.TagRead(tags: [postId: [fresh]], profiles: [:]),
                             requested: [postId], readStartedAt: readStart)
        XCTAssertEqual(service.tagsByPost[postId]?.map(\.id), [fresh.id])
    }

    /// setTags/removeMyTag's trailing `markTagWrite` call (after the write has landed) must not
    /// advance the clock for an account that is no longer signed in, or a departing account's
    /// call can still poison the clock for a post id the incoming account reads next, even after
    /// resetForAccountChange has cleared tagWrittenAt (2026-10-21 reopen of this row).
    func testMarkTagWriteGuardedByAStaleEpochDoesNotAdvanceTheClock() {
        let service = FeedService()
        let postId = UUID()
        let epoch = AccountEpoch.current
        let readStart = service.tagWriteClock

        AccountEpoch.bump()   // stands in for a sign-out/sign-in mid-request
        if AccountEpoch.isCurrent(epoch) { service.markTagWrite(postId) }

        XCTAssertEqual(service.tagWriteClock, readStart, "a stale epoch must not advance the clock")

        let fresh = PostTag(id: UUID(), postId: postId, taggedUserId: UUID(), x: 0.5, y: 0.5)
        service.applyTagRead(FeedService.TagRead(tags: [postId: [fresh]], profiles: [:]),
                             requested: [postId], readStartedAt: readStart)
        XCTAssertEqual(service.tagsByPost[postId]?.map(\.id), [fresh.id])
    }

    // MARK: - ownSpotlightThumb

    /// `performPutUp`'s optimistic write flips `ownSpotlightEntry.photoId` to the incoming frame
    /// before the round trip resolves, so the identity check alone would blank the "Up now" row
    /// for the whole send. While a write is in flight, the cached thumbnail holds as-is instead.
    func testOwnSpotlightThumbHoldsTheOutgoingFrameWhileAWriteIsInFlight() throws {
        let service = FeedService()
        let outgoing = UUID()
        let incoming = UUID()
        let url = try XCTUnwrap(URL(string: "https://example.invalid/outgoing.jpg"))
        service.ownSpotlightThumbPhotoId = outgoing
        service.ownSpotlightThumbPath = "outgoing.jpg"
        service.ownSpotlightThumbURL = url
        service.ownSpotlightEntry = OwnSpotlightEntry(
            weekKey: "2026-10-19", weekStartsAt: .now, weekClosesAt: .now.addingTimeInterval(86_400),
            canPutUp: true, postId: UUID(), photoId: outgoing, postCreatedAt: .now, putUpAt: .now)

        // The send starts: the entry's photoId flips optimistically, but the thumbnail cache
        // has not been asked about the incoming frame yet.
        service.spotlightWriteInFlight = true
        service.ownSpotlightEntry?.photoId = incoming

        let thumb = service.ownSpotlightThumb
        XCTAssertEqual(thumb.url, url)
        XCTAssertEqual(thumb.path, "outgoing.jpg")

        // Once the send settles, the usual identity check applies again.
        service.spotlightWriteInFlight = false
        XCTAssertNil(service.ownSpotlightThumb.url)
    }

    // MARK: - myPostedPhotoIds (Darkroom "shared to your page" badge / pager share button)

    /// A photo already in the batched set reads as shared; one that isn't, doesn't. This is the
    /// pure logic behind PhotoGridCell's badge and PhotoPagerView's share button, both of which
    /// just read `myPostedPhotoIds`/`hasSharedPhoto` rather than issuing their own query.
    func testHasSharedPhotoReadsTheBatchedSet() {
        let service = FeedService()
        let shared = UUID()
        let unshared = UUID()
        service.myPostedPhotoIds = [shared]
        XCTAssertTrue(service.hasSharedPhoto(shared))
        XCTAssertFalse(service.hasSharedPhoto(unshared))
    }

    /// Sharing a photo during the session (PhotoPagerView's `confirmShare`) inserts straight into
    /// this set rather than a local, view-only one, so a photo shared mid-session immediately
    /// reads as shared everywhere that reads the set, including the Darkroom grid it returns to.
    func testSharingDuringSessionMovesThePhotoIntoTheSet() {
        let service = FeedService()
        let photo = UUID()
        XCTAssertFalse(service.hasSharedPhoto(photo))
        service.myPostedPhotoIds.insert(photo)   // optimistic insert, mirrors confirmShare
        XCTAssertTrue(service.hasSharedPhoto(photo))
    }

    /// A share that fails to reach the server rolls the optimistic insert back, mirrors
    /// `confirmShare`'s `catch` branch, so the button comes back for a retry rather than lying
    /// about a share that never landed.
    func testFailedShareRollsBackTheOptimisticInsert() {
        let service = FeedService()
        let photo = UUID()
        service.myPostedPhotoIds.insert(photo)
        service.myPostedPhotoIds.remove(photo)
        XCTAssertFalse(service.hasSharedPhoto(photo))
    }

    func testResetForAccountChangeClearsMyPostedPhotoIds() {
        let service = FeedService()
        service.myPostedPhotoIds = [UUID()]
        service.resetForAccountChange()
        XCTAssertTrue(service.myPostedPhotoIds.isEmpty)
    }

    // MARK: - dropPosts(forDeletedPhotoIds:) / dropPost(forDeletedPhotoId:)
    //
    // The stale-cache counterpart to `deletePhoto`/`deletePhotos`: called only once PhotoService
    // has CONFIRMED the delete landed server-side, never speculatively.

    private func post(photoId: UUID, userId: UUID = UUID()) -> Post {
        Post(id: UUID(), userId: userId, photoId: photoId, storagePath: "p", thumbPath: nil,
             feedPath: nil, takenAt: .now, caption: nil, createdAt: .now)
    }

    /// The photo's card disappears from the feed, and everything cached under its post id
    /// (reactions, comments, tags) goes with it, so nothing keeps pointing at a post that no
    /// longer exists.
    func testDropPostRemovesTheFeedItemAndItsKeyedCaches() {
        let service = FeedService()
        let author = UserProfile(id: UUID(), username: "a", avatarPath: nil, bio: nil,
                                  displayName: nil, coverPath: nil, createdAt: .now)
        let photoId = UUID()
        let deletedPost = post(photoId: photoId)
        let survivingPost = post(photoId: UUID())

        service.feed = [
            FeedItem(post: deletedPost, author: author),
            FeedItem(post: survivingPost, author: author)
        ]
        service.reactionsByPost = [
            deletedPost.id: [PostReaction(id: UUID(), postId: deletedPost.id, userId: UUID(), emoji: "🔥")],
            survivingPost.id: [PostReaction(id: UUID(), postId: survivingPost.id, userId: UUID(), emoji: "❤️")]
        ]
        service.commentsByPost = [deletedPost.id: [comment(userId: UUID(), postId: deletedPost.id)]]
        service.tagsByPost = [deletedPost.id: [PostTag(id: UUID(), postId: deletedPost.id, taggedUserId: UUID(), x: 0.5, y: 0.5)]]
        service.myPostedPhotoIds = [photoId, survivingPost.photoId]

        service.dropPost(forDeletedPhotoId: photoId)

        XCTAssertEqual(service.feed.map(\.post.id), [survivingPost.id])
        XCTAssertNil(service.reactionsByPost[deletedPost.id])
        XCTAssertNil(service.commentsByPost[deletedPost.id])
        XCTAssertNil(service.tagsByPost[deletedPost.id])
        XCTAssertNotNil(service.reactionsByPost[survivingPost.id])
        XCTAssertFalse(service.myPostedPhotoIds.contains(photoId))
        XCTAssertTrue(service.myPostedPhotoIds.contains(survivingPost.photoId))
    }

    /// A deleted photo that was never posted (the sort deck only ever deletes unsorted photos,
    /// which by construction have no post) has nothing in `feed` to remove; this must still be a
    /// harmless no-op rather than a crash on a missing key.
    func testDropPostOnAPhotoWithNoPostIsANoOp() {
        let service = FeedService()
        let unrelatedPost = post(photoId: UUID())
        let author = UserProfile(id: UUID(), username: "a", avatarPath: nil, bio: nil,
                                  displayName: nil, coverPath: nil, createdAt: .now)
        service.feed = [FeedItem(post: unrelatedPost, author: author)]

        service.dropPost(forDeletedPhotoId: UUID())

        XCTAssertEqual(service.feed.map(\.post.id), [unrelatedPost.id])
    }

    /// Clears `myPostedPhotoIds` even when there's no matching feed item, e.g. the feed page that
    /// would have shown this post was never loaded this session. Otherwise the "already shared"
    /// badge would keep reading true for a photo that no longer has a post at all.
    func testDropPostClearsMyPostedPhotoIdsEvenWithoutAMatchingFeedItem() {
        let service = FeedService()
        let photoId = UUID()
        service.myPostedPhotoIds = [photoId]

        service.dropPost(forDeletedPhotoId: photoId)

        XCTAssertFalse(service.myPostedPhotoIds.contains(photoId))
    }

    /// The batch form (DarkroomView's multi-select delete) drops every matching post in one pass,
    /// not just the first.
    func testDropPostsRemovesEveryMatchingFeedItem() {
        let service = FeedService()
        let author = UserProfile(id: UUID(), username: "a", avatarPath: nil, bio: nil,
                                  displayName: nil, coverPath: nil, createdAt: .now)
        let photoA = UUID()
        let photoB = UUID()
        let postA = post(photoId: photoA)
        let postB = post(photoId: photoB)
        let survivor = post(photoId: UUID())
        service.feed = [
            FeedItem(post: postA, author: author),
            FeedItem(post: postB, author: author),
            FeedItem(post: survivor, author: author)
        ]

        service.dropPosts(forDeletedPhotoIds: [photoA, photoB])

        XCTAssertEqual(service.feed.map(\.post.id), [survivor.id])
    }

    /// An empty batch (e.g. a cancelled multi-select delete that ended up deleting nothing) must
    /// not touch the feed at all.
    func testDropPostsWithNoIdsIsANoOp() {
        let service = FeedService()
        let author = UserProfile(id: UUID(), username: "a", avatarPath: nil, bio: nil,
                                  displayName: nil, coverPath: nil, createdAt: .now)
        let survivor = post(photoId: UUID())
        service.feed = [FeedItem(post: survivor, author: author)]

        service.dropPosts(forDeletedPhotoIds: [])

        XCTAssertEqual(service.feed.map(\.post.id), [survivor.id])
    }

    // MARK: - rank

    func testHigherLikeCountSortsFirst() async {
        let postId = UUID()
        let a = comment(userId: UUID(), postId: postId, likeCount: 1)
        let b = comment(userId: UUID(), postId: postId, likeCount: 5)
        let ranked = FeedService.rank([a, b])
        XCTAssertEqual(ranked.map(\.id), [b.id, a.id])
    }

    func testEqualLikeCountTiesBreakOldestCreatedFirst() async {
        let postId = UUID()
        let older = comment(userId: UUID(), postId: postId, likeCount: 2,
                             createdAt: Date(timeIntervalSince1970: 1_000))
        let newer = comment(userId: UUID(), postId: postId, likeCount: 2,
                             createdAt: Date(timeIntervalSince1970: 2_000))
        let ranked = FeedService.rank([newer, older])
        XCTAssertEqual(ranked.map(\.id), [older.id, newer.id])
    }

    // MARK: - nextFeedCursor(afterPage:) / keysetFilter(after:) / dedupedItems(_:excluding:)
    //
    // `loadMoreFeed`'s keyset pagination, pulled out as pure functions so the cursor-advance and
    // tie-break rules are pinned once instead of trusted inline in a function that also does
    // network I/O. See the fix for the duplicate-posts bug: paging by row POSITION
    // (`.range(from:to:)`) drifted under concurrent inserts/deletes into `posts`; anchoring to the
    // last-loaded row's own place in the feed's `created_at DESC, id DESC` order cannot drift,
    // because nothing about inserting or deleting elsewhere in that order can move where an
    // already-anchored row sits relative to its own neighbors.

    /// A page is already ordered `created_at DESC, id DESC` by the query itself, so the LAST post
    /// in the array is the oldest one shown, i.e. the correct anchor for "everything after this".
    /// Anchoring to the first post instead would re-request rows already on screen forever.
    func testNextFeedCursorAnchorsToTheLastPostInThePage() {
        let newest = post(photoId: UUID())
        let middle = post(photoId: UUID())
        let oldest = post(photoId: UUID())
        let cursor = FeedService.nextFeedCursor(afterPage: [newest, middle, oldest])
        XCTAssertEqual(cursor, FeedService.FeedCursor(createdAt: oldest.createdAt, id: oldest.id))
    }

    /// An empty page (the end of the feed, or a page that was entirely filtered) has no row to
    /// anchor to; `loadMoreFeed` relies on this to leave a still-valid cursor untouched rather than
    /// overwrite it with nothing.
    func testNextFeedCursorIsNilForAnEmptyPage() {
        XCTAssertNil(FeedService.nextFeedCursor(afterPage: []))
    }

    /// The exact PostgREST filter syntax `loadMoreFeed` sends: strictly older than the cursor, OR
    /// tied on `created_at` and strictly before it on `id`. Pinned as a literal string because the
    /// duplicate/skip bug this replaces was exactly this kind of off-by-one in the comparison, not
    /// something a looser assertion (e.g. "contains lt") would have caught.
    func testKeysetFilterComparesCreatedAtThenBreaksTiesById() {
        let id = UUID()
        let cursor = FeedService.FeedCursor(createdAt: Date(timeIntervalSince1970: 1_700_000_000), id: id)
        let filter = FeedService.keysetFilter(after: cursor)
        XCTAssertEqual(
            filter,
            "created_at.lt.2023-11-14T22:13:20.000Z,and(created_at.gte.2023-11-14T22:13:20.000Z,"
                + "created_at.lt.2023-11-14T22:13:20.001Z,id.lt.\(id.uuidString))"
        )
    }

    /// Same immunity `PhotoServicePaginationTests` pins for `PhotoService`'s twin: a `created_at`
    /// value finer than the millisecond precision the client itself ever writes must still fall
    /// inside the cursor's own tie band, not slip past the `eq`-only branch this replaced.
    func testKeysetFilterBandContainsAMicrosecondPrecisionCursorValue() {
        let id = UUID()
        let cursor = FeedService.FeedCursor(createdAt: Date(timeIntervalSince1970: 1_700_000_000.411792), id: id)
        let filter = FeedService.keysetFilter(after: cursor)
        XCTAssertEqual(
            filter,
            "created_at.lt.2023-11-14T22:13:20.411Z,and(created_at.gte.2023-11-14T22:13:20.411Z,"
                + "created_at.lt.2023-11-14T22:13:20.412Z,id.lt.\(id.uuidString))"
        )
    }

    /// The band's upper bound is exclusive: the ceiling millisecond appears only as an `lt`
    /// bound in the filter, never as a `gte`/`eq` bound.
    func testKeysetFilterBandUpperBoundIsExclusive() {
        let id = UUID()
        let cursor = FeedService.FeedCursor(createdAt: Date(timeIntervalSince1970: 1_700_000_000), id: id)
        let filter = FeedService.keysetFilter(after: cursor)
        XCTAssertTrue(filter.contains("created_at.lt.2023-11-14T22:13:20.001Z"))
        XCTAssertFalse(filter.contains("created_at.gte.2023-11-14T22:13:20.001Z"))
    }

    /// Two posts sharing the exact boundary timestamp (the real case `created_at`'s missing
    /// uniqueness constraint allows, e.g. a batch insert) still produce distinct filters keyed by
    /// their own `id`, so a tie is resolved consistently rather than by whichever the client
    /// happened to load first.
    func testKeysetFilterDiffersForTwoCursorsAtTheSameTimestamp() {
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let a = FeedService.FeedCursor(createdAt: ts, id: UUID())
        let b = FeedService.FeedCursor(createdAt: ts, id: UUID())
        XCTAssertNotEqual(FeedService.keysetFilter(after: a), FeedService.keysetFilter(after: b))
    }

    // MARK: - KeysetPagination.cursorAdvanced(from:to:)

    /// Same guard `PhotoServicePaginationTests` pins for `PhotoService`: a non-empty page whose
    /// last row equals the cursor it was fetched after must not look like progress, or
    /// `loadMoreFeed`'s `while hasMoreFeed` loop would spin on one page forever.
    func testCursorDidNotAdvanceWhenNextEqualsPrevious() {
        let cursor = FeedService.FeedCursor(createdAt: .now, id: UUID())
        XCTAssertFalse(KeysetPagination.cursorAdvanced(from: cursor, to: cursor))
    }

    func testCursorAdvancedFromNilAlwaysAdvances() {
        let next = FeedService.FeedCursor(createdAt: .now, id: UUID())
        XCTAssertTrue(KeysetPagination.cursorAdvanced(from: nil, to: next))
    }

    private func feedItem(post: Post) -> FeedItem {
        let author = UserProfile(id: post.userId, username: "a", avatarPath: nil, bio: nil,
                                  displayName: nil, coverPath: nil, createdAt: .now)
        return FeedItem(post: post, author: author)
    }

    /// The backstop behind the keyset query's own `id <` tiebreaker: a post already on screen is
    /// dropped from a newly-fetched page rather than appended a second time.
    func testDedupedItemsDropsPostsAlreadyInExistingIds() {
        let kept = feedItem(post: post(photoId: UUID()))
        let duplicate = feedItem(post: post(photoId: UUID()))
        let result = FeedService.dedupedItems([kept, duplicate], excluding: [duplicate.post.id])
        XCTAssertEqual(result.map(\.post.id), [kept.post.id])
    }

    /// A refresh's `existingIds` is empty (`loadMoreFeed` never dedups a `replacingFeed` page
    /// against the feed it's about to replace), so every item in the page survives unchanged.
    func testDedupedItemsKeepsEverythingWhenExcludingNothing() {
        let items = [feedItem(post: post(photoId: UUID())), feedItem(post: post(photoId: UUID()))]
        let result = FeedService.dedupedItems(items, excluding: [])
        XCTAssertEqual(result.map(\.post.id), items.map(\.post.id))
    }
}

/// Friend requests after 1.7.11 (nightly review, 2026-11-19 and 11-25): a decline, a follow made
/// elsewhere and a Friends load that genuinely found nobody all reach the copy kept on disk, so
/// a relaunch or the next Friends visit never brings back what was just changed.
@MainActor
@Suite(.serialized) struct FriendGraphPersistenceTests {
    private func person(_ id: UUID = UUID()) -> UserProfile {
        UserProfile(id: id, username: "p", avatarPath: nil, bio: nil,
                    displayName: nil, coverPath: nil, createdAt: .now)
    }

    /// A service whose graph belongs to `me` with both halves read, so it writes to disk.
    private func service(me: UUID, followers: [UserProfile], following: [UserProfile]) -> FeedService {
        let service = FeedService()
        service.cacheFriendsLists(userId: me, followers: followers, following: following, confirmed: true)
        service.applyFollowingRead(Set(following.map(\.id)))
        service.applyFollowersRead(Set(followers.map(\.id)))
        return service
    }

    private func forget(_ me: UUID) {
        guard let root = SocialGraphCache.defaultRoot() else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent("\(me.uuidString.lowercased()).json"))
    }

    @Test func aDeclinedRequestLeavesTheListsAndTheDisk() {
        let me = UUID(), asker = person()
        defer { forget(me) }
        let service = service(me: me, followers: [asker], following: [])

        service.noteRequestDeclined(asker.id)

        #expect(!service.followsMe(asker.id))
        #expect(service.friendsLists?.followers.isEmpty == true)
        let saved = SocialGraphCache.load(for: me)
        #expect(saved?.followerIds.isEmpty == true)
        #expect(saved?.followers?.isEmpty == true)
    }

    @Test func aFollowMadeElsewhereReachesTheDisk() {
        let me = UUID(), friend = UUID()
        defer { forget(me) }
        let service = service(me: me, followers: [], following: [])

        service.noteFollowMadeElsewhere(friend)

        #expect(SocialGraphCache.load(for: me)?.followingIds == [friend])
    }

    @Test func aFriendsLoadThatFoundNobodyReplacesTheListsWhenBothReadsLanded() {
        let me = UUID()
        defer { forget(me) }
        let service = service(me: me, followers: [person()], following: [])

        service.cacheFriendsLists(userId: me, followers: [], following: [], confirmed: true)

        #expect(service.friendsLists?.followers.isEmpty == true)
    }

    @Test func anUnconfirmedEmptyLoadStillKeepsTheLists() {
        let me = UUID()
        defer { forget(me) }
        let service = service(me: me, followers: [person()], following: [])

        service.cacheFriendsLists(userId: me, followers: [], following: [])

        #expect(service.friendsLists?.followers.count == 1)
    }
}

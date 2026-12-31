import Foundation
import Observation
import Supabase
import os

/// Backs the social layer: the follow graph, shared posts, the home feed, and
/// reactions + comments on posts.
@MainActor
@Observable
final class FeedService {
    private var commentDrafts: [UUID: PostCommentDraft] = [:]

    func commentDraft(for postID: UUID) -> PostCommentDraft {
        if let draft = commentDrafts[postID] { return draft }
        let draft = PostCommentDraft()
        commentDrafts[postID] = draft
        return draft
    }

    func hasCommentDraft(for postID: UUID) -> Bool {
        commentDrafts[postID]?.hasPendingWork == true
    }
    private static let log = Logger(subsystem: "com.flim.app", category: "feed")

    var feed: [FeedItem] = []
    var followingIds: Set<UUID> = []
    /// `followingIds` as the SERVER knows it. `followingIds` moves before the network call so
    /// the button answers the tap; this set moves only after the insert or delete lands. Posts
    /// are readable by followers, so a page that refetches on the optimistic flip can beat the
    /// insert and come back empty; it watches this set instead (audit A1, 2026-09-13).
    var confirmedFollowingIds: Set<UUID> = []
    /// Who follows ME. Loaded once (mirrors `followingIds`) rather than per-profile, so "follows
    /// you" is a free membership check anywhere in the app: a badge on a profile, "Follow back"
    /// copy on a button, or a suggestion-ranking signal, all read this one set.
    var followerIds: Set<UUID> = []
    /// Ids of the signed-in user's own photos that already have a post, the Darkroom grid's
    /// "shared to your page" badge and the pager's share button both read this instead of a
    /// per-photo `hasPosted` round trip. Mirrors `followingIds`/`followerIds`: loaded once,
    /// updated optimistically by `createPost`/`deletePost`'s callers.
    var myPostedPhotoIds: Set<UUID> = []
    /// The signed-in user's own posts by photo id, for the Spotlight item on surfaces that hold
    /// a photo rather than a post: the Darkroom's grid and viewer, a roll's grid and viewer.
    /// Filled by `loadOwnPosts(forPhotoIds:userId:refresh:)` for the photos a surface has
    /// loaded; `createPost` adds, the deletes remove. No entry is no post, or not asked yet.
    var ownPostsByPhotoId: [UUID: Post] = [:]
    /// Photo ids already asked about, post or not, so a surface asks once per photo.
    var ownPostsAsked: Set<UUID> = []
    /// Photo ids with a lookup on the wire, so two surfaces (the grid and its viewer) never
    /// ask about the same photo at once.
    var ownPostsInFlight: Set<UUID> = []
    var ownPostsGeneration = 0
    var isLoadingFeed = false
    /// Set when a feed page fails to load, so an unreachable server reads as "couldn't load,
    /// retry" rather than as an empty feed. Cleared on the next successful page.
    var feedError: String?
    /// The same, for the activity list.
    var activityError: String?
    /// One `unreadActivityCount` run in flight at a time per (user, since): both `TabSignals.refresh`
    /// and `FeedView.reload` call this on cold launch and every foreground, and the query itself is
    /// roughly ten round trips. Concurrent callers await the SAME task instead of paying for it
    /// twice; see `unreadActivityCount`.
    private var unreadActivityCountTasks: [String: Task<Int, Never>] = [:]

    // Reactions + comments for the loaded feed, batch-fetched once per page (vs a query per
    // card). Feed cards read + mutate these, so they're the single source of truth.
    var reactionsByPost: [UUID: [PostReaction]] = [:]
    /// Posts with a reaction write in flight. `refreshReactions` skips these so a poll can't
    /// clobber an optimistic toggle with a server read taken before the write landed.
    private var reactionWritesInFlight: Set<UUID> = []
    /// Ticks whenever `noteReactionMadeElsewhere` lands a reaction outside `reactToPost`'s own
    /// round trip (a push's reaction button), so a `refreshReactions` poll already in flight at
    /// that moment does not overwrite it once its own read resolves. Same shape as `tagWriteClock`.
    @ObservationIgnored private(set) var reactionWriteClock = 0
    @ObservationIgnored private var reactionWrittenAt: [UUID: Int] = [:]
    /// One reaction write at a time per post. Two quick taps used to race: the second request
    /// could land before the first, and a failure in either rolled the WHOLE post back to a
    /// snapshot taken before both, wiping the one that succeeded. Writes now queue per post, and
    /// a failure undoes only its own change.
    private var reactionQueues: [UUID: Task<Bool, Never>] = [:]
    /// The latest intent per (post, emoji, user): which tap currently owns what the screen
    /// shows. A failed write only rolls the screen back if it is still the owner; a later tap
    /// that already changed the intent wins, and the queue's later write reconciles the server.
    private var reactionRevisions: [String: Int] = [:]
    var commentsByPost: [UUID: [CommentInfo]] = [:]
    /// Photo tags per post, and the profiles of tagged users (for their labels).
    var tagsByPost: [UUID: [PostTag]] = [:]
    var tagProfiles: [UUID: UserProfile] = [:]

    // Infinite-scroll pagination.
    //
    // Keyset (cursor), not offset: `posts` has no uniqueness on `created_at` and is inserted into
    // constantly, so a page fetched by ROW POSITION (`.range(from:to:)`) silently drifts under
    // concurrent writes. An insert above the window shifts every row below it down by one, so the
    // next page re-asks for positions that now hold rows already shown (a duplicate); a delete
    // shifts everything the other way, so the next page skips a row nobody ever saw. Anchoring to
    // the last-loaded row's own place in the feed's order, and asking for "everything after that
    // point" rather than "rows N through M", makes both classes of drift impossible: inserting or
    // deleting anywhere in the list can never move where an already-anchored cursor points.
    /// Posts per feed page. Page one is also what the Feed tab's dot judges before the feed
    /// itself has loaded (`TabSignals.refresh`), so the two agree.
    static let pageSize = 15
    private let feedPageSize = FeedService.pageSize
    private var feedCursor: FeedCursor?
    var hasMoreFeed = true
    var isLoadingMoreFeed = false

    /// A boundary in the feed's own `created_at DESC, id DESC` order: "everything strictly after
    /// this row", see `keysetFilter(after:)`. `id` is the tiebreaker `created_at` alone can't be:
    /// `posts.created_at` is `TIMESTAMPTZ DEFAULT NOW()` with no uniqueness constraint, so two posts
    /// sharing the exact same timestamp (same insert transaction, e.g. a seed script, or two shares
    /// landing in the same request) are a real, not hypothetical, case. `id` is a primary key, so
    /// pairing it with `created_at` is always a strict total order, and a tie is resolved the same
    /// way every time rather than by insertion-order luck.
    struct FeedCursor: Equatable {
        let createdAt: Date
        let id: UUID
    }

    // MARK: - Friend graph cache

    /// The account the follow sets belong to, so a read can be filed on disk under it.
    private var graphOwner: UUID?
    /// The follow sets came from disk (`SocialGraphCache`) and no read has replaced both halves
    /// yet: good for showing counts, and nothing is written back from them.
    private(set) var followSetsFromCache = false
    /// Which half of a disk-restored graph is still waiting for its first read.
    private var followingReadPending = true
    private var followersReadPending = true
    /// Whether the follow sets are worth counting: read this session, or restored from disk.
    var followSetsKnown: Bool { followSetsFromCache || (!followingReadPending && !followersReadPending) }
    /// Friends' two people lists as last loaded, so Friends opens on them at once.
    private(set) var friendsLists: (followers: [UserProfile], following: [UserProfile])?

    /// The last known friend graph for `userId`, on screen before any read comes back (owner,
    /// 2026-11-18: counts sat at 0 or a dash for a while). Only fills what nothing has loaded.
    func restoreSocialGraph(for userId: UUID) {
        graphOwner = userId
        guard let snapshot = SocialGraphCache.load(for: userId) else { return }
        if followingIds.isEmpty, followerIds.isEmpty {
            followingIds = snapshot.followingIds
            confirmedFollowingIds = snapshot.followingIds
            followerIds = snapshot.followerIds
            followSetsFromCache = true
        }
        if friendsLists == nil, let followers = snapshot.followers, let following = snapshot.following {
            friendsLists = (followers, following)
        }
    }

    /// Friends' lists after a load, kept for the next visit and the next launch. A load that came
    /// back with nobody at all never replaces lists that had people in them, unless both reads
    /// are known to have landed (`confirmed`): then nobody is the truth, and keeping the old
    /// lists kept a withdrawn request on screen and on disk for good (review, 2026-11-19).
    func cacheFriendsLists(userId: UUID, followers: [UserProfile], following: [UserProfile],
                           confirmed: Bool = false) {
        guard graphOwner == nil || graphOwner == userId else { return }
        if !confirmed, followers.isEmpty, following.isEmpty, let known = friendsLists,
           !known.followers.isEmpty || !known.following.isEmpty { return }
        graphOwner = userId
        friendsLists = (followers, following)
        persistGraph()
    }

    private func persistGraph() {
        // Only a whole graph is written: both halves read this session, never a cached half.
        guard let owner = graphOwner, !followingReadPending, !followersReadPending else { return }
        SocialGraphCache.save(.init(userId: owner, followingIds: followingIds, followerIds: followerIds,
                                    followers: friendsLists?.followers, following: friendsLists?.following))
    }

    // MARK: - Follows

    /// Returns whether the read landed; a failed one keeps the last known set.
    @discardableResult
    func loadFollowing(userId: UUID) async -> Bool {
        // Same write as loadFeed's, reached from Activity and profile screens on appear, so it
        // needs the same guard.
        let epoch = AccountEpoch.current
        let following = await fetchFollowingIds(userId: userId)
        guard AccountEpoch.isCurrent(epoch) else { return false }
        if graphOwner == nil { graphOwner = userId }
        return applyFollowingRead(following)
    }

    /// The one writer of a follows READ into `followingIds`/`confirmedFollowingIds`, shared by
    /// `loadFollowing`, `loadFeed` and `peekFeed`. `nil` is a read that failed, and it changes
    /// nothing: the old `?? []` turned a flaky foreground into "you follow nobody", which
    /// flipped every Follow button, raised People You Know, paged the feed with only your own
    /// id and could put "You don't follow anyone yet" over a full feed (audit A-1, 1.6.1).
    /// Returns whether the read was applied, so a caller can bail out of a load it can't do
    /// honestly without the follow graph.
    @discardableResult
    func applyFollowingRead(_ following: Set<UUID>?) -> Bool {
        guard let following else { return false }
        followingIds = following
        confirmedFollowingIds = following
        followingReadPending = false
        if followSetsFromCache { followSetsFromCache = followersReadPending }
        persistGraph()
        return true
    }

    /// Paged by `.range`, so every page is ordered on the row's unique key within this filter:
    /// with no order, Postgres may hand back rows in a different order per request, and pages
    /// past the first 1000 skip some rows and repeat others.
    ///
    /// `nil` when ANY page fails. A partial set is as wrong as an empty one (the people past
    /// the failed page would read as unfollowed), so `allPages` rethrows and nothing partial
    /// comes back.
    private func fetchFollowingIds(userId: UUID) async -> Set<UUID>? {
        struct Row: Decodable { let following_id: UUID }
        do {
            let rows: [Row] = try await QueryBatch.allPages { from, to in
                try await supabase.from("follows").select("following_id")
                    .eq("follower_id", value: userId.uuidString)
                    .order("following_id", ascending: true)
                    .range(from: from, to: to).execute().value
            }
            return Set(rows.map(\.following_id))
        } catch {
            Self.log.error("fetchFollowingIds failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func isFollowing(_ id: UUID) -> Bool { followingIds.contains(id) }

    /// Mirrors `loadFollowing`'s shape exactly, same guard, same reasoning, just the reverse edge
    /// of the same `follows` table.
    /// Returns whether the read landed; a failed one keeps the last known set.
    @discardableResult
    func loadFollowers(userId: UUID) async -> Bool {
        let epoch = AccountEpoch.current
        let followers = await fetchFollowerIds(userId: userId)
        guard AccountEpoch.isCurrent(epoch) else { return false }
        if graphOwner == nil { graphOwner = userId }
        return applyFollowersRead(followers)
    }

    /// The one writer of a followers READ into `followerIds`, the twin of `applyFollowingRead`.
    /// A failed read (`nil`) keeps the last known set: an empty one would drop every "Follows
    /// you" badge and "Follow back" label on screen.
    @discardableResult
    func applyFollowersRead(_ followers: Set<UUID>?) -> Bool {
        guard let followers else { return false }
        followerIds = followers
        followersReadPending = false
        if followSetsFromCache { followSetsFromCache = followingReadPending }
        persistGraph()
        return true
    }

    /// Ordered on the unique key for the same reason as `fetchFollowingIds`, and `nil` on any
    /// failed page for the same reason too.
    private func fetchFollowerIds(userId: UUID) async -> Set<UUID>? {
        struct Row: Decodable { let follower_id: UUID }
        do {
            let rows: [Row] = try await QueryBatch.allPages { from, to in
                try await supabase.from("follows").select("follower_id")
                    .eq("following_id", value: userId.uuidString)
                    .order("follower_id", ascending: true)
                    .range(from: from, to: to).execute().value
            }
            return Set(rows.map(\.follower_id))
        } catch {
            return nil
        }
    }

    func followsMe(_ id: UUID) -> Bool { followerIds.contains(id) }

    /// Re-reads the one edge "does `otherId` follow me?" and brings `followerIds` up to date.
    ///
    /// The followers set starts each launch from `SocialGraphCache` and a page only reloads it
    /// when it is empty, which for anyone with friends it never is. A request that arrived after
    /// the last full read was therefore missing, and that person's page offered Add friend
    /// instead of Add back (owner, 2026-12-16: a new account's sign-up request to the owner).
    /// One row, so every page can afford it. A failed read changes nothing.
    func refreshFollowsMe(_ otherId: UUID, me: UUID) async {
        struct Row: Decodable { let follower_id: UUID }
        let epoch = AccountEpoch.current
        let rows: [Row]
        do {
            rows = try await supabase.from("follows").select("follower_id")
                .eq("follower_id", value: otherId.uuidString)
                .eq("following_id", value: me.uuidString)
                .limit(1).execute().value
        } catch {
            return
        }
        guard AccountEpoch.isCurrent(epoch), graphOwner == nil || graphOwner == me else { return }
        applyFollowsMeRead(otherId, follows: !rows.isEmpty)
    }

    /// The local half of `refreshFollowsMe`: writes down only what changed.
    func applyFollowsMeRead(_ otherId: UUID, follows: Bool) {
        guard follows != followerIds.contains(otherId) else { return }
        if follows {
            followerIds.insert(otherId)
            persistGraph()
        } else {
            noteRequestDeclined(otherId)
        }
    }

    /// Batched, one query for every photo the user owns rather than `hasPosted` per photo. Same
    /// `AccountEpoch` guard as `loadFollowing`/`loadFollowers`: capture before the await, write
    /// only if nothing has switched accounts underneath it since. A dropped round trip (a
    /// `.refreshable` pull cancelled as the gesture settles, same as `DarkroomView.reload`'s
    /// own `monthSummaries`/`unsortedPhotos` fetches) keeps the last known set instead of wiping
    /// every "shared to your page" badge on screen; `fetchMyPostedPhotoIds` returning `nil` on
    /// failure is what makes that distinguishable from the real, resolved zero.
    func loadMyPostedPhotoIds(userId: UUID) async {
        let epoch = AccountEpoch.current
        let posted = await fetchMyPostedPhotoIds(userId: userId)
        guard AccountEpoch.isCurrent(epoch) else { return }
        if let posted { myPostedPhotoIds = posted }
    }

    /// Paged past PostgREST's 1000-row cap: an account with more posts than that used to
    /// silently lose the "shared to your page" badge on everything past the cap. Keyset on the
    /// post id, not `.range`: `posts` is inserted into constantly and has no uniqueness on
    /// `created_at`, so a page fetched by row position drifts under concurrent writes (the
    /// property comment on `feedCursor` above). Ordering by id is arbitrary but stable, which
    /// is all a whole-set read needs. Returning `nil` on ANY page failing (not just partial
    /// results) keeps the caller's "last known set" contract.
    private func fetchMyPostedPhotoIds(userId: UUID) async -> Set<UUID>? {
        struct Row: Decodable { let id: UUID; let photo_id: UUID }
        var out = Set<UUID>()
        var after: UUID?
        do {
            while true {
                var query = supabase.from("posts").select("id, photo_id")
                    .eq("user_id", value: userId.uuidString)
                if let after { query = query.gt("id", value: after.uuidString) }
                let rows: [Row] = try await query
                    .order("id", ascending: true)
                    .limit(QueryBatch.pageSize)
                    .execute().value
                out.formUnion(rows.map(\.photo_id))
                guard rows.count == QueryBatch.pageSize, let last = rows.last else { return out }
                after = last.id
            }
        } catch {
            return nil
        }
    }

    func hasSharedPhoto(_ id: UUID) -> Bool { myPostedPhotoIds.contains(id) }

    /// Server-side COUNT of the caller's own posts filed under TODAY's 4am-bounded day
    /// (`FeedUnit.dayKey`), never derived from `feed`'s already-loaded pages: those may not hold
    /// the caller's own posts at all, or may be missing today's earliest ones behind a keyset
    /// page boundary. Same `count: .exact` shape `PhotoService.personalPhotoCount` already uses
    /// for photos.
    ///
    /// `nil` means the fetch FAILED (offline, server error), distinct from a genuine `0`: backs
    /// `ShareToFeedSheet`'s destination line, and a flaky network must not read as the specific,
    /// false claim "nothing from today is on the feed yet" — that sentence is only earned by an
    /// actual resolved zero. See `ShareDestinationCount` for how the sheet keeps the two apart.
    func todayPostCount(userId: UUID, now: Date = .now) async -> Int? {
        let start = FeedUnit.dayKey(for: now).addingTimeInterval(FeedUnit.dayBoundaryHour)
        let end = start.addingTimeInterval(86400)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try? await supabase
            .from("posts")
            .select("id", head: true, count: .exact)
            .eq("user_id", value: userId.uuidString)
            .eq("hidden", value: false)
            .gte("created_at", value: formatter.string(from: start))
            .lt("created_at", value: formatter.string(from: end))
            .execute().count
    }

    /// Which of this account's posts `post` is (1 for the first), for the rating prompt's
    /// tenth-post moment, counted on the server from the posts made before it. `nil` when the read
    /// failed, so a flaky network can never pass for a count. Unlike the running total, this does not depend on when the read
    /// lands: three posts sent together all read a total of 12 once they have landed, and the
    /// tenth was never seen. Half a millisecond under its own timestamp, so the filter's
    /// millisecond rounding can't count the post itself.
    func ownPostOrdinal(of post: Post) async -> Int? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let before = try? await supabase
            .from("posts")
            .select("id", head: true, count: .exact)
            .eq("user_id", value: post.userId.uuidString)
            .lt("created_at", value: formatter.string(from: post.createdAt.addingTimeInterval(-0.0005)))
            .execute().count else { return nil }
        return before + 1
    }

    /// Server-side COUNT of reactions other people have left on this account's work: its posts
    /// and its roll photos, the two places a reaction can land. For the rating prompt's
    /// fifth-reaction moment. `nil` if either read failed: half a count would record a wrong
    /// baseline, and a missed crossing never comes back.
    func receivedReactionCount(userId: UUID) async -> Int? {
        guard let onPosts = try? await supabase.from("post_reactions")
            .select("created_at, posts!inner(user_id)", head: true, count: .exact)
            .eq("posts.user_id", value: userId.uuidString)
            .neq("user_id", value: userId.uuidString)
            .execute().count else { return nil }
        guard let onPhotos = try? await supabase.from("photo_reactions")
            .select("created_at, photos!inner(user_id)", head: true, count: .exact)
            .eq("photos.user_id", value: userId.uuidString)
            .neq("user_id", value: userId.uuidString)
            .execute().count else { return nil }
        return onPosts + onPhotos
    }

    /// Pure follow-button/badge copy, pulled out of the views so the four
    /// (following, followsMe) combinations are cheap to pin with a plain unit test.
    ///
    /// FLIM's feed is private and follow-gated, so "follows you" isn't a vanity badge, it's a
    /// transparency disclosure ("this person can see what you post"), and reciprocity is the
    /// cheapest retention prompt the app has. Both read from `followerIds`/`followingIds`, never
    /// a per-profile request.
    enum FollowRelationship {
        /// "Following" once you follow them; "Follow back" when they follow you and you don't
        /// yet (the reciprocity prompt); plain "Follow" otherwise.
        static func buttonLabel(following: Bool, followsMe: Bool) -> String {
            if following { return "Following" }
            return followsMe ? "Follow back" : "Follow"
        }

        /// 1.7 speaks friends (Blend 1, 4b and 4e): following each other is "Friends", following
        /// someone who hasn't followed back is a request you sent ("Requested", tap to cancel),
        /// and anyone else, including someone who asked you, gets "Add friend". The same rule
        /// the 1.7 update card promises: mutual follows became friends, one-way ones requests.
        enum DeskState: Equatable { case friends, requested, add }

        static func deskState(following: Bool, followsMe: Bool) -> DeskState {
            if following { return followsMe ? .friends : .requested }
            return .add
        }

        /// `followsMe` turns Add friend into Add back: they asked first, so tapping it accepts.
        static func deskLabel(_ state: DeskState, followsMe: Bool = false) -> String {
            switch state {
            case .friends: "Friends"
            case .requested: "Requested"
            case .add: followsMe ? "Add back" : "Add friend"
            }
        }

        /// The Activity row for a follow. In 1.7 a follow is a friend request: "asked to be
        /// friends" until you add them back, then "is your friend now". 1.6 said "started
        /// following you" (owner, 2026-11-24: read as if requests had been bypassed).
        static func activityFollowText(isFriend: Bool) -> String {
            guard AppInfo.is17 else { return "started following you" }
            return isFriend ? "is your friend now" : "asked to be friends"
        }

        /// Whether a profile header should show the "Follows you" disclosure pill.
        static func showsFollowsYouBadge(followsMe: Bool) -> Bool { followsMe }
    }

    /// Returns whether the follow actually holds server-side, so a caller keeping its own
    /// derived state (the profile header's follower count) can skip updating it on failure
    /// instead of drifting from the button, which reverts via `followingIds`.
    @discardableResult
    func follow(_ targetId: UUID, from userId: UUID) async -> Bool {
        struct F: Encodable { let follower_id: UUID; let following_id: UUID }
        // Captured before the await: an account switch during the insert must not write this
        // account's follow into the next account's sets.
        let epoch = AccountEpoch.current
        followingIds.insert(targetId)   // optimistic
        do {
            try await supabase.from("follows")
                .insert(F(follower_id: userId, following_id: targetId)).execute()
            if AccountEpoch.isCurrent(epoch) { confirmedFollowingIds.insert(targetId); persistGraph() }
            return true
        } catch let error as PostgrestError where error.code == "23505" {
            // follows' PK is (follower_id, following_id): a duplicate insert means the row
            // already exists server-side (e.g. a stale followingIds read racing this call), so
            // the desired end state already holds, leave the optimistic insert in place rather
            // than rolling back a follow that's actually there.
            if AccountEpoch.isCurrent(epoch) { confirmedFollowingIds.insert(targetId); persistGraph() }
            return true
        } catch {
            // The insert never landed (offline, RLS), without this the button was stuck
            // reading "Following" forever even though the server never recorded it.
            if AccountEpoch.isCurrent(epoch) { followingIds.remove(targetId) }
            return false
        }
    }

    /// A follow written outside this service (a notification's "Follow back" button, which runs
    /// with no views alive), folded in as if `follow` had made it. Only for the account it was
    /// made by; the caller checks.
    func noteFollowMadeElsewhere(_ targetId: UUID) {
        followingIds.insert(targetId)
        confirmedFollowingIds.insert(targetId)
        persistGraph()
    }

    /// A reaction written outside this service (a reaction button under a notification), shown as
    /// if `reactToPost` had made it, unless the cache already has it. A post never loaded has no
    /// cache entry to add to; its next read brings the reaction in. Only for the account it was
    /// made by; the caller checks.
    func noteReactionMadeElsewhere(postId: UUID, emoji: String, userId: UUID) {
        guard var current = reactionsByPost[postId],
              !current.contains(where: { $0.emoji == emoji && $0.userId == userId }) else { return }
        current.append(PostReaction(id: UUID(), postId: postId, userId: userId, emoji: emoji))
        reactionsByPost[postId] = current
        // A `refreshReactions` poll already in flight for this post started before this reaction
        // landed and would otherwise overwrite it with the pre-reaction snapshot it fetched.
        reactionWriteClock += 1
        reactionWrittenAt[postId] = reactionWriteClock
    }

    /// Same contract as `follow`: whether the unfollow holds server-side.
    @discardableResult
    func unfollow(_ targetId: UUID, from userId: UUID) async -> Bool {
        // Same epoch capture as `follow`.
        let epoch = AccountEpoch.current
        followingIds.remove(targetId)   // optimistic
        do {
            try await supabase.from("follows").delete()
                .eq("follower_id", value: userId.uuidString)
                .eq("following_id", value: targetId.uuidString)
                .execute()
            if AccountEpoch.isCurrent(epoch) {
                confirmedFollowingIds.remove(targetId)
                if var lists = friendsLists {
                    lists.following.removeAll { $0.id == targetId }
                    friendsLists = lists
                }
                persistGraph()
            }
            return true
        } catch {
            // Same as above, mirrored: the delete never landed, so put the follow back.
            if AccountEpoch.isCurrent(epoch) { followingIds.insert(targetId) }
            return false
        }
    }

    /// What a decline did. `.unchanged` is the server removing nothing: the request was already
    /// gone (declined on another phone, or taken back), or you are friends now because you added
    /// them back somewhere else, which the server refuses to undo. The caller reads the lists
    /// again rather than guess which.
    enum DeclineOutcome: Equatable { case declined, unchanged, failed }

    /// Declines someone's friend request (1.7.11): deletes THEIR follow of you, which RLS lets
    /// only `decline_friend_request` do. Quiet: no push, their button goes back to Add friend.
    /// The server removes only a pending request, never a friendship. Not optimistic: the row
    /// leaves the list when the server says it's gone, and the change is kept for the next
    /// launch and the next Friends visit (`friendsLists`), or the request came back as live.
    func declineRequest(from requesterId: UUID) async -> DeclineOutcome {
        struct Params: Encodable { let p_requester: UUID }
        let epoch = AccountEpoch.current
        let removed: Bool
        do {
            removed = try await supabase
                .rpc("decline_friend_request", params: Params(p_requester: requesterId))
                .execute().value
        } catch {
            return .failed
        }
        // Read as success, a refused decline took a friend off this phone's lists.
        guard removed else { return .unchanged }
        if AccountEpoch.isCurrent(epoch) { noteRequestDeclined(requesterId) }
        return .declined
    }

    /// The local half of a decline the server made: the follower leaves the set and the cached
    /// Friends lists, and both are written down.
    func noteRequestDeclined(_ requesterId: UUID) {
        followerIds.remove(requesterId)
        if var lists = friendsLists {
            lists.followers.removeAll { $0.id == requesterId }
            friendsLists = lists
        }
        persistGraph()
    }

    /// Follows tables stay fully readable server-side (so counts aren't affected by blocks), but
    /// the *rendered lists* filter blocked users out client-side, defense-in-depth over RLS.
    ///
    /// Both lists page by `.range`, so each page is ordered deterministically: oldest follow
    /// first, then the unique key within this filter as the tiebreaker, so pages past the
    /// first 1000 neither skip nor repeat anyone.
    func fetchFollowers(of userId: UUID) async -> [UserProfile] {
        await fetchFollowersIfRead(of: userId) ?? []
    }

    func fetchFollowingProfiles(of userId: UUID) async -> [UserProfile] {
        await fetchFollowingProfilesIfRead(of: userId) ?? []
    }

    /// `fetchFollowers`, with a failed read as `nil` rather than as nobody, for a screen that
    /// must tell the two apart (Friends: a genuine nobody clears a withdrawn request, a failed
    /// read keeps what is on screen). `nil` when any page fails, as a partial list is as wrong.
    func fetchFollowersIfRead(of userId: UUID) async -> [UserProfile]? {
        struct Row: Decodable { let follower_id: UUID }
        guard let rows: [Row] = try? await QueryBatch.allPages({ from, to in
            try await supabase.from("follows").select("follower_id")
                .eq("following_id", value: userId.uuidString)
                .order("created_at", ascending: true)
                .order("follower_id", ascending: true)
                .range(from: from, to: to).execute().value
        }) else { return nil }
        return await orderedProfiles(rows.map(\.follower_id).filter { !blockedIds.contains($0) })
    }

    /// `fetchFollowingProfiles`, with a failed read as `nil`; see `fetchFollowersIfRead`.
    func fetchFollowingProfilesIfRead(of userId: UUID) async -> [UserProfile]? {
        struct Row: Decodable { let following_id: UUID }
        guard let rows: [Row] = try? await QueryBatch.allPages({ from, to in
            try await supabase.from("follows").select("following_id")
                .eq("follower_id", value: userId.uuidString)
                .order("created_at", ascending: true)
                .order("following_id", ascending: true)
                .range(from: from, to: to).execute().value
        }) else { return nil }
        return await orderedProfiles(rows.map(\.following_id).filter { !blockedIds.contains($0) })
    }

    private func orderedProfiles(_ ids: [UUID]) async -> [UserProfile] {
        let map = await fetchProfiles(ids: ids)
        return ids.compactMap { map[$0] }
    }

    func followerCount(_ userId: UUID) async -> Int {
        await followerCountIfKnown(userId) ?? 0
    }

    /// nil when the count could not be read, so a sentence like "That's N people right now"
    /// is never said with a 0 that a flaky network produced.
    func followerCountIfKnown(_ userId: UUID) async -> Int? {
        try? await supabase.from("follows")
            .select("follower_id", head: true, count: .exact)
            .eq("following_id", value: userId.uuidString)
            .execute().count
    }

    func followingCount(_ userId: UUID) async -> Int {
        (try? await supabase.from("follows")
            .select("following_id", head: true, count: .exact)
            .eq("follower_id", value: userId.uuidString)
            .execute().count) ?? 0
    }

    // MARK: - Profiles

    /// The freshest profile this session already holds for `id`, if any: feed authors first
    /// (they arrive with every page), then tagged-people profiles. Lets a pushed profile
    /// page paint a real handle, name and avatar in its first frame instead of a "?" and
    /// placeholder text while its own fetch is still in flight.
    func knownProfile(id: UUID) -> UserProfile? {
        feed.first(where: { $0.author.id == id })?.author ?? tagProfiles[id]
    }

    func fetchProfile(id: UUID) async -> UserProfile? {
        (try? await lookUpProfile(id: id)) ?? nil
    }

    /// `fetchProfile(id:)` for a caller that has to tell "not there" from "couldn't ask": nil is
    /// the server answering with nothing this session can see, a throw is the request failing.
    /// See `PushLookupOutcome`.
    func lookUpProfile(id: UUID) async throws -> UserProfile? {
        #if DEBUG
        if let demo = SpotlightPreviewDemo.data?.profiles[id] { return demo }
        #endif
        let list: [UserProfile] = try await supabase
            .from("profiles").select().eq("id", value: id.uuidString).limit(1)
            .execute().value
        return list.first
    }

    /// Look up a profile by username (case-insensitive), used to resolve a tapped @mention.
    func fetchProfile(username: String) async -> UserProfile? {
        let list: [UserProfile] = (try? await supabase
            .from("profiles").select().ilike("username", pattern: username).limit(1)
            .execute().value) ?? []
        return list.first
    }

    func fetchProfiles(ids: [UUID]) async -> [UUID: UserProfile] {
        guard !ids.isEmpty else { return [:] }
        let list: [UserProfile] = await QueryBatch.inChunks(ids.map(\.uuidString)) { chunk in
            (try? await supabase.from("profiles").select()
                .in("id", values: chunk).execute().value) ?? []
        }
        return Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: - Profile identity (badges, film stats)

    /// The earned-only badge list for any profile (see `ProfileIdentity`). In 1.7 it keeps the
    /// server's order: someone else's resolved list leads with the seal on their page (their
    /// choice, else their rarest), so the first row IS the one to show. 1.6 sorts it oldest first,
    /// as it always did.
    ///
    /// `profile_badges` is `SECURITY DEFINER` and callable about anyone; a failure (offline, or
    /// the RPC not deployed yet) degrades to an empty list rather than surfacing an error, this
    /// strip is decoration on a profile, never something worth blocking the page on. Callers that
    /// must tell "none" from "couldn't tell" use `fetchProfileBadgesIfLoaded`.
    func fetchProfileBadges(_ id: UUID) async -> [ProfileBadge] {
        let badges = await fetchProfileBadgesIfLoaded(id) ?? []
        return AppInfo.is17 ? badges : badges.sorted { $0.earnedAt < $1.earnedAt }
    }

    /// The same list in the server's order, or nil when the read failed. 1.7.1's seals use this:
    /// offline must read as "couldn't load", never as "you have none".
    func fetchProfileBadgesIfLoaded(_ id: UUID) async -> [ProfileBadge]? {
        struct Params: Encodable { let p_profile_id: UUID }
        struct Row: Decodable { let badge_id: String; let earned_at: Date }
        guard let rows: [Row] = try? await supabase
            .rpc("profile_badges", params: Params(p_profile_id: id))
            .execute().value
        else { return nil }
        return rows.compactMap { row in
            ProfileBadgeKind(rawValue: row.badge_id).map { ProfileBadge(id: row.badge_id, kind: $0, earnedAt: row.earned_at) }
        }
    }

    /// The signed-in account's own resolved "what a stranger sees on my profile right now" badge
    /// ids, in display order, own profile only, zero params (see
    /// `2026-08-17_own_effective_displayed_badges.sql`). This mirrors the stranger's view
    /// precisely, including the covered-post gate, so callers must render it in the order given
    /// rather than re-sorting or re-filtering it.
    ///
    /// `nil` means "unknown" (offline, or the RPC not deployed yet), distinct from an empty array
    /// (a real, resolved "nothing currently shows" answer, e.g. a deliberate empty selection).
    /// Callers must fall back to the old vaguer copy on `nil`, never treat it as an empty result.
    func fetchOwnEffectiveDisplayedBadgeIds() async -> [String]? {
        struct Row: Decodable { let badge_id: String }
        guard let rows: [Row] = try? await supabase
            .rpc("own_effective_displayed_badges")
            .execute().value
        else { return nil }
        return rows.map(\.badge_id)
    }

    /// Frames shot, rolls developed, and the date of the first frame ever, for any profile. `nil`
    /// on any failure (offline, or the RPC not deployed yet), the caller then treats the profile
    /// as having no stats yet rather than showing an error.
    ///
    /// Not called anywhere right now: `UserPageView` stopped rendering the film stats line (it
    /// duplicated the social counts row below it), so it stopped fetching this too. Left in place
    /// for whatever surface wants frame/roll counts next, rather than deleted with the call site.
    func fetchProfileFilmStats(_ id: UUID) async -> ProfileFilmStats? {
        struct Params: Encodable { let p_profile_id: UUID }
        let rows: [ProfileFilmStats] = (try? await supabase
            .rpc("profile_film_stats", params: Params(p_profile_id: id))
            .execute().value) ?? []
        return rows.first
    }

    // MARK: - Badge reveal (own profile only)
    //
    // The whole payoff of a badge is the moment its owner sees the stamp actually land, so none
    // of this fetches or mutates anyone but the signed-in account: every RPC below takes zero
    // params by design, there is no "whose badges" argument to get wrong. See
    // `UserPageView.load()` for how the fetch and the reveal are sequenced, and
    // `markOwnBadgesSeen`'s own comment for why marking never happens at fetch time.

    /// How many earned badges the signed-in account hasn't seen yet. Backs the dot on the way to
    /// their own profile (see `FeedView`'s avatar button, the closest thing this app has to a
    /// profile tab). Zero on any failure (offline, or the RPC not deployed yet), which degrades
    /// to no dot rather than an error.
    var unseenBadgeCount = 0

    /// Refreshes `unseenBadgeCount` from the server. Called whenever the count could plausibly
    /// have changed, i.e. every time the Feed tab (re)appears, see `FeedView.reload()`. Pure read:
    /// this will NOT surface something newly true until something else (`refreshOwnBadges()`, or
    /// someone else opening this account's profile) has ratcheted it into `earned_badges` first.
    func refreshUnseenBadgeCount() async {
        guard !badgesLocallySeen else { unseenBadgeCount = 0; return }
        let epoch = AccountEpoch.current
        // While a seal opened a moment ago is inside its window, a bare count can't say whether it
        // still includes that seal; the ids can, so count those instead.
        let count: Int
        if anySealSeenLocally {
            count = await fetchOwnUnseenBadgeIds().count
        } else {
            count = (try? await supabase.rpc("unseen_badge_count").execute().value) ?? 0
        }
        guard AccountEpoch.isCurrent(epoch) else { return }
        unseenBadgeCount = count
    }

    /// Ratchets the signed-in account's own badge predicates server-side, then sets
    /// `unseenBadgeCount` from the same round trip, rather than following a write with a separate
    /// `unseen_badge_count()` read. This is the ONLY path that reliably lights the tab dot for a
    /// badge the signed-in account just earned: `profile_badges` (and therefore the ratchet) used
    /// to only ever fire when somebody opened A profile, so a badge could sit un-recorded forever
    /// if nobody happened to open this account's own page. Zero on any failure (offline, or the
    /// RPC not deployed yet), degrading to "no dot yet" rather than an error.
    ///
    /// Deliberately not called on every feed reload, unlike `refreshUnseenBadgeCount()` above:
    /// this evaluates twelve predicates over photos and rolls server-side, and badges are not
    /// time critical. See `MainTabView`'s once-per-launch call, next to `Usage.log(.appOpen)`.
    func refreshOwnBadges() async {
        let epoch = AccountEpoch.current
        var count: Int = (try? await supabase.rpc("refresh_own_badges").execute().value) ?? 0
        guard AccountEpoch.isCurrent(epoch) else { return }
        // Ratcheting still ran server-side (that is this function's real job); only the count
        // write defers to local knowledge inside the window. A seal opened a moment ago may still
        // be in that count, so inside its window the count comes from the ids instead.
        if !badgesLocallySeen, anySealSeenLocally {
            count = await fetchOwnUnseenBadgeIds().count
            guard AccountEpoch.isCurrent(epoch) else { return }
        }
        unseenBadgeCount = badgesLocallySeen ? 0 : count
    }

    /// Ids of badges earned but never shown to their owner, always the signed-in account's own.
    /// Empty on any failure, which degrades to "nothing to reveal" rather than an error, matching
    /// `fetchProfileBadges`.
    func fetchOwnUnseenBadgeIds() async -> Set<String> {
        // Inside the window these badges ARE seen, whatever a stale read says; without this, a
        // picker reopened seconds after closing could replay the reveal it just performed.
        guard !badgesLocallySeen else { return [] }
        struct Row: Decodable { let badge_id: String }
        let rows: [Row] = (try? await supabase.rpc("own_unseen_badges").execute().value) ?? []
        // Only badges this build can show: one earned on a newer server would otherwise light
        // "New badge to see" for a picker that has nothing to reveal. A seal whose card was just
        // opened stays seen whatever a stale read says (`markOwnBadgeSeen`).
        return Set(rows.map(\.badge_id).filter { ProfileBadgeKind(rawValue: $0) != nil && !sealSeenLocally($0) })
    }

    /// Marks every currently-unseen badge as seen for the signed-in account, and clears the tab
    /// dot immediately rather than waiting on another round trip. Idempotent server-side, so a
    /// second call (a retry, or a second profile visit before the first write lands) is harmless.
    ///
    /// Only ever called by `UserPageView` AFTER the reveal animation has actually rendered, never
    /// on fetch: marking at fetch time would let a load that gets backgrounded, or a view that
    /// never finishes appearing, silently burn the moment, the badge would just exist next time
    /// with no ceremony.
    /// Until this instant, every unseen-badge read in this service answers zero.
    ///
    /// The seen-marking write and the various refreshes are independent round trips, and any
    /// refresh whose read predates the mark's commit carries the old count. The profile pill
    /// grew its own clamp for this and the tab dot then had the SAME race through another door:
    /// FeedView refreshes the count every time the Feed tab appears, so dismissing the reveal
    /// and tabbing straight to Feed could write a stale count back here, and if that write
    /// landed after the mark's zero, the dot stuck lit until the next visit. One window in the
    /// service covers every consumer, present and future, instead of one clamp per surface.
    private var badgesSeenLocallyUntil: Date?

    private var badgesLocallySeen: Bool {
        if let until = badgesSeenLocallyUntil, Date() < until { return true }
        return false
    }

    func markOwnBadgesSeen() async {
        // Local truth FIRST, round trip second: the moment the app decides everything is seen,
        // the count is zero everywhere, regardless of how long the server takes to agree.
        unseenBadgeCount = 0
        badgesSeenLocallyUntil = Date().addingTimeInterval(15)
        let epoch = AccountEpoch.current
        _ = try? await supabase.rpc("mark_own_badges_seen").execute()
        guard AccountEpoch.isCurrent(epoch) else { return }
        unseenBadgeCount = 0
    }

    // MARK: - Seals, one at a time (1.7.1)

    /// Seals marked seen one by one, each held for a window so a read that predates the mark's
    /// commit can't relight its dot (the same race `badgesSeenLocallyUntil` answers for the
    /// whole set).
    private var sealsSeenLocallyUntil: [String: Date] = [:]

    private func sealSeenLocally(_ id: String) -> Bool {
        guard let until = sealsSeenLocallyUntil[id] else { return false }
        return Date() < until
    }

    private var anySealSeenLocally: Bool {
        let now = Date()
        return sealsSeenLocallyUntil.values.contains { now < $0 }
    }

    /// Marks one of your seals seen: 1.7.1's sheet keeps a new seal's red dot until its card is
    /// opened, so seen-marking is per seal (`mark_own_badge_seen`). The dots drop at once; the
    /// count is then re-read so it matches the server. A failed write (offline, or the RPC not
    /// deployed yet) leaves the seal unseen on the server, and its dot comes back once the local
    /// window ends, which is the honest answer.
    func markOwnBadgeSeen(_ id: String) async {
        sealsSeenLocallyUntil[id] = Date().addingTimeInterval(15)
        unseenBadgeCount = max(0, unseenBadgeCount - 1)
        let epoch = AccountEpoch.current
        struct Params: Encodable { let p_badge_id: String }
        let landed = (try? await supabase.rpc("mark_own_badge_seen", params: Params(p_badge_id: id)).execute()) != nil
        guard AccountEpoch.isCurrent(epoch), landed else { return }
        await refreshUnseenBadgeCount()
    }

    /// How far the signed-in account is on each seal it hasn't earned, keyed by badge id
    /// (`own_seal_progress()`, 1.7.1). Empty on any failure, including the RPC not existing on
    /// the server yet: the sheet and cards then show no progress at all rather than a wrong one.
    func fetchOwnSealProgress() async -> [String: SealProgress] {
        await fetchOwnSealProgressIfLoaded() ?? [:]
    }

    /// The same, or nil when the read failed: someone else's seal card shows nothing about you
    /// rather than guess.
    func fetchOwnSealProgressIfLoaded() async -> [String: SealProgress]? {
        guard let rows: [SealProgressRow] = try? await supabase.rpc("own_seal_progress").execute().value
        else { return nil }
        return SealProgress.index(rows)
    }

    /// Raw, newest-tagged-first ids of everyone the caller has tagged on their OWN posts, not yet
    /// deduped, self-filtered, or capped (`QuickTagChips.selectedIds` does that). Feeds
    /// `TagPhotoSheet`'s quick-tag row for a personal photo, where there's no roll to draw
    /// candidates from instead.
    func recentlyTaggedUserIds(by userId: UUID) async -> [UUID] {
        struct PostRow: Decodable { let id: UUID }
        let posts: [PostRow] = (try? await supabase.from("posts").select("id")
            .eq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false)
            .limit(200)
            .execute().value) ?? []
        guard !posts.isEmpty else { return [] }

        struct TagRow: Decodable { let tagged_user_id: UUID }
        let rows: [TagRow] = (try? await supabase.from("post_tags")
            .select("tagged_user_id")
            .in("post_id", values: posts.map(\.id.uuidString))
            .order("created_at", ascending: false)
            .limit(60)
            .execute().value) ?? []
        return rows.map(\.tagged_user_id)
    }

    /// The caller's own most-recent tag of each person they've ever tagged, across their own
    /// posts only: `AddPeopleSheet`'s ordering signal, most-recently-tagged first (see
    /// `orderPeopleByRecency`). `post_tags.created_at` is a real column (`schema.sql`, added
    /// alongside the table), so this reads an actual timestamp rather than inventing a proxy for
    /// one. One query, embedding `posts` to filter to the caller's own rows server-side
    /// (`posts!inner(user_id)`, same embed shape `WidgetSync.rollState` already uses) rather
    /// than fetching every post id first the way `recentlyTaggedUserIds` above does; ordered
    /// newest first, so only the FIRST row seen per tagged user is kept.
    ///
    /// Empty on any failure (offline, or before this ships), which degrades the picker to its
    /// fallback order (the follows list's own order) rather than an error.
    func tagRecency(taggedBy userId: UUID) async -> [UUID: Date] {
        struct Row: Decodable { let tagged_user_id: UUID; let created_at: Date }
        let rows: [Row] = (try? await supabase
            .from("post_tags")
            .select("tagged_user_id, created_at, posts!inner(user_id)")
            .eq("posts.user_id", value: userId.uuidString)
            .order("created_at", ascending: false)
            .limit(300)
            .execute().value) ?? []
        var map: [UUID: Date] = [:]
        for row in rows where map[row.tagged_user_id] == nil {
            map[row.tagged_user_id] = row.created_at
        }
        return map
    }

    /// A section of the Find friends list: a reason and the people it applies to.
    struct DiscoverSection: Identifiable, Equatable {
        let title: String
        let profiles: [UserProfile]
        var id: String { title }
    }

    /// "Suggested" people, in sections that say why (see `DiscoverRanking` for the order and the
    /// reasoning). Signals, all gathered here: people who follow you but you have not followed
    /// back; roll co-membership ranked by overlap; the invite tree (`invite_tree` RPC: who invited
    /// you, who they also invited, who you invited, who they follow); people followed by people
    /// you follow; and a capped, labelled handful of the newest accounts. No padding: a person
    /// with no signals sees a short list and the screen's invite and search prompts. Callers
    /// should `loadFollowing` AND `loadFollowers` first, or the follow-based tiers silently read
    /// as empty rather than failing.
    func discoverSections(excluding userId: UUID) async -> [DiscoverSection] {
        await discoverSectionsIfAnswered(excluding: userId).sections
    }

    /// `discoverSections`, and whether the reads that name people you know all came back, for a
    /// caller that keeps the result. "New on FLIM" is not one of them.
    func discoverSectionsIfAnswered(excluding userId: UUID) async -> (sections: [DiscoverSection], answered: Bool) {
        let excluded = blockedIds.union(followingIds).union([userId])

        async let rollMates = rankedRollMateIds(userId: userId, excluding: excluded)
        async let mutuals = rankedMutualFollowIds(excluding: excluded)
        async let tree = fetchInviteTree()
        async let newest = recentProfileIds(excluding: excluded, limit: DiscoverRanking.newOnFlimCap * 4)

        var signals = DiscoverRanking.Signals()
        signals.followsMe = rankedFollowsMeIds(excluding: excluded)
        let mates = await rollMates
        let answeredTree = await tree
        let mutualIds = await mutuals
        signals.rollMates = mates ?? []
        let relations = answeredTree ?? []
        signals.inviter = relations.first { $0.relation == "inviter" }?.userId
        signals.siblings = relations.filter { $0.relation == "sibling" }.map(\.userId)
        signals.invited = relations.filter { $0.relation == "invited" }.map(\.userId)
        signals.inviterFollows = relations.filter { $0.relation == "inviter_follows" }.map(\.userId)
        signals.mutuals = mutualIds ?? []
        signals.newest = await newest

        let sections = DiscoverRanking.sections(from: signals, excluding: excluded)
        let ids = sections.flatMap(\.ids)
        let profiles = await fetchProfiles(ids: ids)
        let shown = sections.compactMap { section -> DiscoverSection? in
            let kept = section.ids.compactMap { profiles[$0] }.filter(\.isSuggestable)
            return kept.isEmpty ? nil : DiscoverSection(title: section.title, profiles: kept)
        }
        return (shown, Self.suggestionsAnswered(rollMates: mates, mutuals: mutualIds, tree: answeredTree,
                                                wanted: ids.count, found: profiles.count))
    }

    /// Whether an empty set of suggestions means nobody, not a failed read. `wanted` is how many
    /// people the signals named and `found` how many profiles came back for them.
    nonisolated static func suggestionsAnswered(rollMates: [UUID]?, mutuals: [UUID]?, tree: [InviteRelation]?,
                                                wanted: Int, found: Int) -> Bool {
        rollMates != nil && mutuals != nil && tree != nil && (wanted == 0 || found > 0)
    }

    struct InviteRelation: Decodable, Equatable {
        let userId: UUID
        let relation: String
        enum CodingKeys: String, CodingKey { case userId = "user_id", relation }
    }

    /// The caller's place in the invite tree, ids only (see the `invite_tree` migration). nil means
    /// the read failed.
    func fetchInviteTree() async -> [InviteRelation]? {
        try? await supabase.rpc("invite_tree").execute().value
    }

    private func rankedFollowsMeIds(excluding: Set<UUID>) -> [UUID] {
        followerIds.filter { !excluding.contains($0) }.sorted { $0.uuidString < $1.uuidString }
    }

    /// People who share at least one roll with `userId`, ranked by shared-roll count. nil means a
    /// read failed.
    private func rankedRollMateIds(userId: UUID, excluding: Set<UUID>) async -> [UUID]? {
        struct MyRoll: Decodable { let roll_id: UUID }
        guard let myRolls: [MyRoll] = try? await supabase.from("roll_members").select("roll_id")
            .eq("user_id", value: userId.uuidString).execute().value else { return nil }
        guard !myRolls.isEmpty else { return [] }

        struct Mate: Decodable { let user_id: UUID }
        guard let rows: [Mate] = try? await supabase.from("roll_members").select("user_id")
            .in("roll_id", values: myRolls.map(\.roll_id.uuidString))
            .execute().value else { return nil }

        return Self.rankByFrequency(rows.map(\.user_id), excluding: excluding)
    }

    /// People followed by people `followingIds` (this user's own follows), ranked by how many
    /// of those follows also follow them. nil means a read failed.
    private func rankedMutualFollowIds(excluding: Set<UUID>) async -> [UUID]? {
        guard !followingIds.isEmpty else { return [] }
        struct Row: Decodable { let following_id: UUID }
        // Chunk by chunk, so one that fails costs its own people and not everyone's.
        var rows: [Row] = []
        var failed = false
        for chunk in followingIds.map(\.uuidString).chunked(into: QueryBatch.inListLimit) {
            let some: [Row]? = try? await supabase.from("follows").select("following_id")
                .in("follower_id", values: chunk).execute().value
            if let some { rows += some } else { failed = true }
        }
        if failed, rows.isEmpty { return nil }

        return Self.rankByFrequency(rows.map(\.following_id), excluding: excluding)
    }

    /// Counts occurrences of each id (excluding any already-decided one), then ranks
    /// most-frequent first. Ties break on the id itself, purely so the order stays stable
    /// across launches instead of shuffling with Dictionary's unordered iteration.
    private static func rankByFrequency(_ ids: [UUID], excluding: Set<UUID>) -> [UUID] {
        var counts: [UUID: Int] = [:]
        for id in ids where !excluding.contains(id) { counts[id, default: 0] += 1 }
        return counts.sorted {
            $0.value != $1.value ? $0.value > $1.value : $0.key.uuidString < $1.key.uuidString
        }.map(\.key)
    }

    /// Recency fallback for any suggestion slots the roll-mate/mutual tiers didn't fill.
    /// Over-fetches 3x `limit` since some rows are dropped by `excluding` client-side, 
    /// comfortably covers a typical exclusion set without a second round trip; if a user
    /// somehow excludes more than that, the list just comes back under `limit`, same as the
    /// tolerance this whole function already has (there may not even BE `limit` users yet).
    private func recentProfileIds(excluding: Set<UUID>, limit: Int) async -> [UUID] {
        guard limit > 0 else { return [] }
        struct Row: Decodable { let id: UUID }
        let rows: [Row] = (try? await supabase.from("profiles").select("id")
            .order("created_at", ascending: false)
            .limit(limit * 3)
            .execute().value) ?? []
        return Array(rows.map(\.id).filter { !excluding.contains($0) }.prefix(limit))
    }

    /// Server-side username search (scales past a scrollable list). Case-insensitive prefix/substring.
    /// nil means the request failed (network, server), which is not the same as no match.
    func searchProfiles(query: String, excluding userId: UUID) async -> [UserProfile]? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        // Username or display name. PostgREST's `or` filter is comma and paren delimited, so
        // those characters are dropped from the pattern rather than escaped.
        let pattern = "%" + q.filter { !",()".contains($0) } + "%"
        guard let list: [UserProfile] = try? await supabase
            .from("profiles").select()
            .or("username.ilike.\(pattern),display_name.ilike.\(pattern)")
            .neq("id", value: userId.uuidString)
            .limit(30)
            .execute().value else { return nil }
        return list.filter { !blockedIds.contains($0.id) }
    }

    // MARK: - Blocking & reports

    var blockedIds: Set<UUID> = []

    /// `epoch` defaults to the live generation, so a caller with nothing in flight before it gets
    /// the same protection without having to think about it, while a caller mid-sequence passes
    /// the generation it captured earlier.
    ///
    /// A failed read keeps the last known set. `?? []` here unblocked everyone locally on a
    /// flaky connection: every client-side block filter (the feed, comments, lists, the
    /// Spotlight strip) fell open until the next good read (audit A-1, 1.6.1).
    func loadBlocked(userId: UUID, epoch: Int? = nil) async {
        let epoch = epoch ?? AccountEpoch.current
        let blocked = await fetchBlockedIds(userId: userId)
        guard AccountEpoch.isCurrent(epoch), let blocked else { return }
        blockedIds = blocked
    }

    /// `nil` when the read failed, distinct from a real "blocks nobody".
    private func fetchBlockedIds(userId: UUID) async -> Set<UUID>? {
        struct Row: Decodable { let blocked_id: UUID }
        guard let rows: [Row] = try? await supabase.from("blocks").select("blocked_id")
            .eq("blocker_id", value: userId.uuidString).execute().value else { return nil }
        return Set(rows.map(\.blocked_id))
    }

    func isBlocked(_ id: UUID) -> Bool { blockedIds.contains(id) }

    /// Blocking is harassment prevention, so a block that only APPEARS to take is the worst
    /// direction for this to fail: the optimistic insert used to be left in place no matter what
    /// the server said, and `loadBlocked()`'s next refetch would silently drop it, un-blocking
    /// someone with nothing on screen ever having said so. Mirrors `follow`'s do/catch/rollback
    /// shape below, plus `reactToPost`'s `Haptics.error()` on a failed write, since there's no
    /// button here whose own state reverting would tell the story on its own.
    func block(_ targetId: UUID, from userId: UUID) async {
        // Captured before the first await so the writes after each await below can be guarded,
        // same shape as every other id-keyed mutation in this file.
        let epoch = AccountEpoch.current
        struct B: Encodable { let blocker_id: UUID; let blocked_id: UUID }
        blockedIds.insert(targetId)   // optimistic
        do {
            try await supabase.from("blocks").insert(B(blocker_id: userId, blocked_id: targetId)).execute()
        } catch let error as PostgrestError where error.code == "23505" {
            // blocks' PK is (blocker_id, blocked_id): a duplicate insert means the block already
            // exists server-side, so the desired end state already holds. Same reasoning as
            // `follow`'s 23505 case.
        } catch {
            // The insert never landed, put it back exactly where it started rather than let the
            // person believe someone is blocked who isn't.
            if AccountEpoch.isCurrent(epoch) { blockedIds.remove(targetId) }
            Haptics.error()
            return
        }
        // An account switch during the insert: the unfollow would write the new account's
        // following set, so stop here. Server-side the block already severed the follows.
        guard AccountEpoch.isCurrent(epoch) else { return }
        await unfollow(targetId, from: userId)          // blocking implies unfollow
        // And again across the unfollow's own await, for the local cache writes that follow.
        guard AccountEpoch.isCurrent(epoch) else { return }
        feed.removeAll { $0.author.id == targetId }      // drop their posts from the current feed
        purgeCachedContent(from: targetId)               // and their reactions/comments/tags on everyone else's
        pruneSpotlightFrames { $0.userId == targetId }   // and their frames from the strip, sheet and shelves
        // `block_severs_follows_trigger` deletes the target's follow of ME server-side too, so
        // drop it from the local set now rather than let it sit stale until the next
        // `loadFollowers` happens to run (it could otherwise keep showing a "Follows you" badge
        // and "Follow back" copy for someone who no longer can).
        followerIds.remove(targetId)
    }

    /// Mirrors `block`'s shape: optimistic, rolled back on a failed write so an "unblocked"
    /// person doesn't reappear only once the next `loadBlocked()` happens to notice they didn't.
    func unblock(_ targetId: UUID, from userId: UUID) async {
        // Same epoch capture as `block`.
        let epoch = AccountEpoch.current
        blockedIds.remove(targetId)   // optimistic
        do {
            try await supabase.from("blocks").delete()
                .eq("blocker_id", value: userId.uuidString)
                .eq("blocked_id", value: targetId.uuidString).execute()
        } catch {
            // The delete never landed, put the block back rather than claim an unblock that
            // didn't happen server-side.
            if AccountEpoch.isCurrent(epoch) { blockedIds.insert(targetId) }
            Haptics.error()
        }
    }

    /// Strips a just-blocked user's reactions/comments/tags out of the already-loaded feed cache,
    /// so their content vanishes from cards immediately instead of surviving until the next reload.
    func purgeCachedContent(from targetId: UUID) {
        for (postId, list) in reactionsByPost {
            reactionsByPost[postId] = list.filter { $0.userId != targetId }
        }
        for (postId, list) in commentsByPost {
            commentsByPost[postId] = list.filter { $0.comment.userId != targetId }
        }
        for (postId, list) in tagsByPost {
            tagsByPost[postId] = list.filter { $0.taggedUserId != targetId }
        }
        tagProfiles.removeValue(forKey: targetId)
    }

    /// Reports a post's photo for review (reuses the photo_reports table). Returns whether the
    /// write actually landed, mirrors `setRollMuted`/`addReaction`: without this a caller could
    /// only ever show "Reported, thanks", even to someone whose report never reached the server.
    @discardableResult
    func reportPost(_ post: Post, from userId: UUID) async -> Bool {
        struct R: Encodable { let photo_id: UUID; let reporter_id: UUID; let reason: String? }
        do {
            try await supabase.from("photo_reports")
                .insert(R(photo_id: post.photoId, reporter_id: userId, reason: "feed post")).execute()
            return true
        } catch {
            return false
        }
    }

    /// Returns whether the write actually landed, see `reportPost`.
    @discardableResult
    func reportUser(_ targetId: UUID, from userId: UUID, reason: String? = nil) async -> Bool {
        struct R: Encodable { let reporter_id: UUID; let reported_id: UUID; let reason: String? }
        do {
            try await supabase.from("user_reports")
                .insert(R(reporter_id: userId, reported_id: targetId, reason: reason)).execute()
            return true
        } catch {
            return false
        }
    }

    /// Drops everything cached for the previous account.
    ///
    /// Every one of these is keyed by post or user id, not by account, so none of it is
    /// self-invalidating when someone else signs in. Called on `flimAccountDidChange`.
    /// What a profile's header counted last time this session looked: shared, followers,
    /// following. Session-lifetime, no TTL, stale-while-revalidate: a profile page seeds its
    /// header from here so the numbers are on screen in the first frame instead of flashing
    /// zero, then the real fetch quietly corrects anything that moved.
    var profileStatsCache: [UUID: (shared: Int, followers: Int, following: Int)] = [:]

    /// The posts array a profile's grid rendered last time this session looked, same
    /// stale-while-revalidate contract as `profileStatsCache`: the grid paints from here in the
    /// first frame, and the visit's normal fetch (never an extra probe) reconciles behind it.
    /// Session-lifetime and in-memory only, NOT persisted: visibility can change server-side
    /// with no new post (blocks, unfollows, hides, deletions), so every visit must still
    /// revalidate, and a cache that outlived the session would stretch that staleness window
    /// across days. Metadata structs only, image bytes live in `DiskImageCache`.
    var profilePostsCache: [UUID: [Post]] = [:]

    // MARK: - Spotlight state
    //
    // Stored here because an extension cannot hold stored properties; every read and write
    // lives in FeedService+Spotlight.swift. None of it ever enters `feed`: the strip is its own
    // model, placed by `SpotlightPlacement`, rendered beside the units, never among them.

    /// Published weeks recent enough for the feed's strip (inside the seven-day window). Loaded
    /// only by an explicit reload, beside `loadFeed`; background refreshes never touch it, so
    /// the strip cannot change under a reader.
    var spotlightStripWeeks: [SpotlightWeek] = []
    /// This week's bounds and entry, from `own_spotlight_entry()`. nil while unknown, which
    /// hides the menu item rather than guessing.
    var ownSpotlightEntry: OwnSpotlightEntry? {
        didSet { ownSpotlightEntryEpoch = AccountEpoch.current }
    }
    /// The account epoch `ownSpotlightEntry` was last written under. The epoch moves the moment
    /// the session changes, before the reset and before the new account's first frame is
    /// drawn, so a reader that must not act on the previous account's entry (the 1.6.0
    /// announcement, which flashed on an account switch) compares this with
    /// `AccountEpoch.current` (`ownSpotlightEntryIsCurrent`).
    private(set) var ownSpotlightEntryEpoch = -1
    /// An entry is loaded, and it belongs to the account signed in now.
    var ownSpotlightEntryIsCurrent: Bool {
        ownSpotlightEntry != nil && ownSpotlightEntryEpoch == AccountEpoch.current
    }
    /// The signed-in account's own published frames, post id to week key: what turns the menu
    /// item into "Take it out of Spotlight".
    var ownSpotlightChosen: [UUID: String] = [:]
    /// The thumbnail of the frame up this week, for the sort session sheet's "Up now" row. The
    /// path is the cache key. nil while nothing is up, or before `refreshOwnSpotlightThumb` has
    /// read it.
    var ownSpotlightThumbPath: String?
    var ownSpotlightThumbURL: URL?
    /// The photo the thumbnail above belongs to. Read through `ownSpotlightThumb`, which shows
    /// it only while that photo is still the one up.
    var ownSpotlightThumbPhotoId: UUID?
    var spotlightThumbGeneration = 0
    /// Each page's SPOTLIGHT shelf, per profile id.
    var spotlightShelves: [UUID: [SpotlightWeek]] = [:]
    /// The sheet of past weeks, paged by `week_key`.
    var spotlightPastWeeks: [SpotlightWeek] = []
    var spotlightPastWeeksHasMore = true
    var spotlightPastWeeksLoading = false
    /// The next-page load in flight, so a second caller waits for it instead of counting a page
    /// that never came (see `loadSpotlightPastWeeks`).
    var spotlightPastWeeksInFlight: Task<Bool, Never>?
    /// Signed URLs for every Spotlight frame on screen, keyed by exactly the path signed (the
    /// frame's `cardPath`), which is also the image cache key.
    var spotlightURLs: [String: URL] = [:]
    /// Photo id to "the signed-in account shot it", for the menu's "Only frames you shot" rule.
    var spotlightPhotographer: [UUID: Bool] = [:]
    /// Photo id to when it develops, for the caller's own photos only, read beside
    /// `spotlightPhotographer`: a frame shot just before the week that developed inside it can
    /// still go up (see `OwnSpotlightEntry.admitsFrame`).
    var spotlightDevelopsAt: [UUID: Date] = [:]
    /// Frames with a take-out in flight: the menu item's in-flight guard.
    var spotlightTakeOutsInFlight: Set<UUID> = []
    /// A put-up, swap or take-down is on the wire: the menu's in-flight guard, one Spotlight
    /// write at a time for the account, and what keeps a menu refresh from landing over the
    /// optimistic state before the write has answered.
    var spotlightWriteInFlight = false
    /// Bumped by every put-up, swap and take-down as it starts, so a menu read that began
    /// before a write never lands after it with the older state.
    var spotlightWriteGeneration = 0
    // One generation per cache, bumped by each load, so an older load landing late never
    // overwrites a newer one (alongside the account epoch on every write).
    var spotlightStripGeneration = 0
    var spotlightEntryGeneration = 0
    var spotlightPastGeneration = 0
    var spotlightPhotographerGeneration = 0
    var spotlightShelfGenerations: [UUID: Int] = [:]

    func resetForAccountChange() {
        graphOwner = nil
        followSetsFromCache = false
        followingReadPending = true
        followersReadPending = true
        friendsLists = nil
        commentDrafts = [:]
        profileStatsCache = [:]
        profilePostsCache = [:]
        feed = []
        followingIds = []
        confirmedFollowingIds = []
        followerIds = []
        myPostedPhotoIds = []
        ownPostsByPhotoId = [:]
        ownPostsAsked = []
        ownPostsInFlight = []
        ownPostsGeneration += 1
        blockedIds = []
        reactionsByPost = [:]
        commentsByPost = [:]
        tagsByPost = [:]
        tagProfiles = [:]
        tagWrittenAt = [:]
        feedError = nil
        activityError = nil
        hasMoreFeed = true
        feedCursor = nil
        isLoadingMoreFeed = false
        isLoadingFeed = false
        unseenBadgeCount = 0
        // The seen windows belong to the account that opened them.
        badgesSeenLocallyUntil = nil
        sealsSeenLocallyUntil = [:]
        spotlightStripWeeks = []
        ownSpotlightEntry = nil
        ownSpotlightChosen = [:]
        spotlightShelves = [:]
        spotlightPastWeeks = []
        spotlightPastWeeksHasMore = true
        spotlightPastWeeksLoading = false
        spotlightPastWeeksInFlight = nil
        spotlightURLs = [:]
        spotlightPhotographer = [:]
        spotlightDevelopsAt = [:]
        ownSpotlightThumbPath = nil
        ownSpotlightThumbURL = nil
        ownSpotlightThumbPhotoId = nil
        spotlightThumbGeneration += 1
        spotlightTakeOutsInFlight = []
        spotlightWriteInFlight = false
        spotlightWriteGeneration += 1
        spotlightStripGeneration += 1
        spotlightEntryGeneration += 1
        spotlightPastGeneration += 1
        spotlightPhotographerGeneration += 1
        // Bumped, never cleared: a cleared map would hand the next load for the same profile a
        // generation an in-flight one already holds.
        for key in spotlightShelfGenerations.keys { spotlightShelfGenerations[key, default: 0] += 1 }
    }

    // MARK: - Feed pagination (pure)
    //
    // Pulled out of `loadMoreFeed` so the cursor-advance and tie-break rules are one decision,
    // tested once, rather than trusted inline in a function that also does network I/O.

    /// Where keyset pagination should resume after `page` (already ordered `created_at DESC, id
    /// DESC`, `loadMoreFeed`'s own query order): the last row's place in that order, so the next
    /// fetch can ask for "everything after this point" instead of a row count.
    ///
    /// `nil` for an empty page: there is no row to anchor to, so the caller should leave whatever
    /// cursor it already had alone rather than clobber it with nothing.
    static func nextFeedCursor(afterPage page: [Post]) -> FeedCursor? {
        guard let last = page.last else { return nil }
        return FeedCursor(createdAt: last.createdAt, id: last.id)
    }

    /// Raw PostgREST filter syntax for "strictly after `cursor` in `created_at DESC, id DESC`
    /// order": `created_at` strictly before the cursor's millisecond floor, OR `created_at`
    /// inside that floor's millisecond band and `id < cursor.id`.
    ///
    /// The tie branch is not defensive padding. `posts.created_at` has no uniqueness constraint, so
    /// two posts sharing the exact timestamp (the same insert transaction: a seed script, or two
    /// shares landing in the same request) are a real case, and a bare `created_at < cursor` would
    /// silently drop every post that shares the boundary timestamp with it. Comparing `id` too, in
    /// the same direction as the query's own secondary `.order`, turns the pair into a strict total
    /// order: a tie is resolved the same way on every page, so nothing at or before the cursor is
    /// ever re-fetched, and nothing strictly after it is ever skipped.
    ///
    /// The band (not an exact equality against `cursor.createdAt`) is what makes this immune to a
    /// database value finer than the millisecond precision every client write uses, see
    /// `KeysetPagination.bandFilter`'s own doc and `PhotoService.keysetFilter(after:)`, this
    /// function's twin on the photos table.
    static func keysetFilter(after cursor: FeedCursor) -> String {
        KeysetPagination.bandFilter(column: "created_at", sortDate: cursor.createdAt, id: cursor.id)
    }

    /// `page`, minus anything already in `existingIds`.
    ///
    /// A backstop, not the primary defense: `keysetFilter(after:)`'s own `id <` comparison should
    /// already make a re-fetch of an already-shown row impossible. This exists so that even if that
    /// guarantee were ever violated (a future query change, a server-side quirk at the exact tie
    /// boundary), a duplicate still can't reach `feed.append(contentsOf:)`, which is the append this
    /// pagination rewrite exists to make safe.
    static func dedupedItems(_ page: [FeedItem], excluding existingIds: Set<UUID>) -> [FeedItem] {
        page.filter { !existingIds.contains($0.post.id) }
    }

    // MARK: - Feed

    /// Bumped by every `loadFeed`. A page that started under an older generation is discarded
    /// when it lands, so pull-to-refresh can never be answered by a stale page, and a refresh no
    /// longer gives up because a page is still in flight.
    private var feedGeneration = 0

    /// - Parameter showingPageAfter: awaited after the first page's reads are back and before it
    ///   replaces `feed`, so a caller can hold the page for something it reads (FeedView: the
    ///   account's seen-marks) while that something and this load's own reads are out together.
    func loadFeed(currentUserId: UUID, showingPageAfter: (() async -> Void)? = nil) async {
        isLoadingFeed = true
        feedGeneration += 1
        // This refresh's own identity, held from the first await to the last write. An older
        // refresh that resumes after a newer one finished must not reset the cursor, replace the
        // author set, or clear the newer one's loading flag; only the owner of the current
        // generation touches state.
        let generation = feedGeneration
        // `isLoadingMoreFeed` too: a superseded page leaves it set for the generation that
        // replaced it (see `loadMoreFeed`'s defer), and this load normally clears it through its
        // own replacing page. A load that bails before that page (the follows read below) must
        // clear it here, or pagination would wait forever on a page nobody owns.
        defer {
            if generation == feedGeneration {
                isLoadingFeed = false
                isLoadingMoreFeed = false
            }
        }
        let epoch = AccountEpoch.current
        // Both at once: neither read needs the other, and one after the other was a whole extra
        // round trip before the first page could even be asked for. A return before `blocked` is
        // awaited cancels it, and a cancelled read writes nothing (`loadBlocked`).
        async let blocked: Void = loadBlocked(userId: currentUserId, epoch: epoch)
        let following = await fetchFollowingIds(userId: currentUserId)
        guard AccountEpoch.isCurrent(epoch), generation == feedGeneration else { return }
        // Without the follow graph there is no honest first page: the old empty set paged with
        // only your own id and replaced a full feed with your posts alone. Bail out like a
        // failed page does instead, so the feed on screen stays and the error says why; a
        // cancelled read (superseded, not failed) says nothing.
        guard applyFollowingRead(following) else {
            if !Task.isCancelled { feedError = UserFacingError.genericMessage }
            return
        }
        await blocked
        guard AccountEpoch.isCurrent(epoch), generation == feedGeneration else { return }
        // Reset pagination bookkeeping for a fresh first page, but deliberately leave `feed`
        // (and its reaction/comment/tag caches) alone until the new page actually lands, see
        // `loadMoreFeed`'s `replacingFeed`. Clearing `feed` here, before the network round trip
        // even starts, would empty it the instant this line runs. FeedView's `.refreshable`
        // pull-to-refresh is hosted on the ScrollView that only exists while `feed` is non-empty,
        // so that flash-to-empty tears the scroll view down mid-pull, cancelling this very load:
        // the reported "Couldn't load / CancellationError" was that reset, not a real failure.
        feedCursor = nil
        hasMoreFeed = true
        await loadMoreFeed(currentUserId: currentUserId, replacingFeed: true, showingPageAfter: showingPageAfter)
    }

    /// Loads the next page and batch-fetches its reactions + comments (2–3 queries for the whole
    /// page, instead of ~4 per card).
    ///
    /// - Parameter replacingFeed: `loadFeed`'s fresh-page case. `feed` (and its caches) are
    ///   replaced atomically once the new page is ready, rather than cleared up front and
    ///   appended into afterwards, so nothing on screen goes empty while the network round trip
    ///   is still in flight, see `loadFeed`'s comment.
    /// - Parameter showingPageAfter: see `loadFeed`. Awaited after the page's last read, before
    ///   the guard that covers every write, so a hold that outlives an account switch or a
    ///   newer refresh still drops this page.
    func loadMoreFeed(currentUserId: UUID, replacingFeed: Bool = false,
                      showingPageAfter: (() async -> Void)? = nil) async {
        // A refresh (replacingFeed) proceeds even while an older page is in flight; that older
        // page is dropped by the generation check when it lands. Pagination still waits.
        guard hasMoreFeed, replacingFeed || !isLoadingMoreFeed else { return }
        isLoadingMoreFeed = true
        let epoch = AccountEpoch.current
        let generation = feedGeneration
        // Cleared only by the generation that owns it. A page superseded by a refresh used to
        // clear the REFRESH's flag as it landed, while the refresh's own page was still in
        // flight, so a scroll to the end could start page two against a cursor the refresh was
        // about to reset, and have it dropped (audit A-7, 1.6.1). `loadFeed`'s defer covers a
        // refresh that bails before its page.
        defer { if generation == feedGeneration { isLoadingMoreFeed = false } }

        var authorIds = Array(followingIds)
        authorIds.append(currentUserId)

        // Ids already on screen, so a keyset page that re-returns a row exactly at the cursor
        // boundary (see `FeedCursor`'s tiebreaker) is caught client-side too, not just by the
        // query's own `id <` comparison. Snapshotted once, not re-read per loop iteration:
        // `replacingFeed`'s page is about to replace `feed` outright, so there is nothing to dedup
        // against, and showing the same top posts again on a pull-to-refresh is correct, not a bug.
        let existingIds: Set<UUID> = replacingFeed ? [] : Set(feed.map(\.post.id))

        // Keep pulling pages until we have visible items, so a page that's entirely blocked users
        // (or, at the boundary, entirely a duplicate of what's already shown) doesn't leave nothing
        // to trigger the next load, which would stall pagination.
        var items: [FeedItem] = []
        var pageRead: (reactions: [UUID: [PostReaction]]?, comments: [UUID: [CommentInfo]]?,
                       tags: TagRead?, tagReadStart: Int)?
        while hasMoreFeed, items.isEmpty {
            let posts: [Post]
            do {
                // Keyset, not offset: `.range(from:to:)` asks for a row POSITION, which drifts
                // under concurrent inserts/deletes into `posts` (see the property comment on
                // `feedCursor`). Anchoring to the last-loaded row and asking for everything after it
                // in the same `created_at DESC, id DESC` order is immune to both.
                // Retention: the feed reaches back 7 days and no further (the ephemeral
                // feed, decided 2026-08-23). Bounding the QUERY rather than filtering
                // client-side means old days cost nothing at all: smaller pages, fewer
                // straddle completions, and pagination ends at the window's edge instead of
                // crawling into history. Older unseen shots stay reachable on profiles.
                let horizonFormatter = ISO8601DateFormatter()
                horizonFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let horizon = horizonFormatter.string(
                    from: Date.now.addingTimeInterval(-FeedUnit.retentionWindow))
                let filtered = supabase
                    .from("posts").select()
                    .in("user_id", values: authorIds.map(\.uuidString))
                    .eq("hidden", value: false)
                    .gte("created_at", value: horizon)
                let cursored = feedCursor.map { filtered.or(FeedService.keysetFilter(after: $0)) } ?? filtered
                posts = try await cursored
                    .order("created_at", ascending: false)
                    .order("id", ascending: false)
                    .limit(feedPageSize)
                    .execute().value
            } catch {
                guard AccountEpoch.isCurrent(epoch) else { return }
                // A failed page must not look like the end of the feed: `?? []` here meant a
                // dropped connection set hasMoreFeed = false and left the view showing the
                // "It's quiet in here" empty state, as if nobody had posted.
                //
                // Cancellation is excluded: it means this load was superseded (an account switch,
                // a second reload racing this one), not that the request actually failed, so
                // there's nothing to tell anyone and whatever `feedError`/`feed` already held
                // stays exactly as it was.
                guard let message = UserFacingError.messageIfNotCancelled(for: error) else { return }
                Self.log.error("loadMoreFeed failed: \(String(describing: error), privacy: .public)")
                feedError = message
                return
            }
            // Guarded here, not only before the final append. This loop writes pagination state
            // the moment the page lands, so a stale response could advance the NEW account's
            // cursor and switch off its `hasMoreFeed` before anything visible was appended,
            // truncating a feed that had only just been reset.
            guard AccountEpoch.isCurrent(epoch), generation == feedGeneration else { return }
            feedError = nil

            // Advanced from the raw page, before blocked-user filtering or dedup, exactly like the
            // old offset advanced by the raw `posts.count`: the cursor must move past every row this
            // page looked at, even the ones that end up filtered out, or the next fetch would just
            // ask for the same page again.
            //
            // Guarded against a cursor that fails to move at all, same reasoning and same shape as
            // `PhotoService.fetchPage`'s twin guard: a non-empty page landing on the exact row the
            // cursor already pointed at should be unreachable, but if it ever happened this `while`
            // loop must stop rather than spin on one page forever.
            if let next = FeedService.nextFeedCursor(afterPage: posts) {
                if !KeysetPagination.cursorAdvanced(from: feedCursor, to: next) { hasMoreFeed = false }
                feedCursor = next
            }
            if posts.count < feedPageSize { hasMoreFeed = false }

            let visible = posts.filter { !blockedIds.contains($0.userId) }
            guard !visible.isEmpty else { continue }
            // Every read the page needs, at once. The reactions, comments and tags used to wait
            // for the authors' profiles, a whole round trip, only to learn which posts survived
            // (a post whose author has no profile row is dropped). They read every visible post
            // instead; only the surviving posts' answers are applied below, so the extra rows
            // are never written anywhere.
            let visibleIds = visible.map(\.id)
            let tagReadStart = tagWriteClock
            async let profiles = fetchProfiles(ids: Array(Set(visible.map(\.userId))))
            async let reactions = batchReactions(postIds: visibleIds)
            async let comments = batchComments(postIds: visibleIds, currentUserId: currentUserId)
            async let tags = batchTags(postIds: visibleIds)
            let authors = await profiles
            let candidates = visible.compactMap { post in
                authors[post.userId].map { FeedItem(post: post, author: $0) }
            }
            items = FeedService.dedupedItems(candidates, excluding: existingIds)
            // A page with nothing to show leaves its reads to be cancelled with this iteration.
            if !items.isEmpty {
                pageRead = (await reactions, await comments, await tags, tagReadStart)
            }
        }
        guard !items.isEmpty else {
            // A fresh load that genuinely has nothing to show (e.g. everyone followed was
            // unfollowed or blocked) still needs to clear whatever the previous page left behind;
            // `loadMoreFeed`'s ordinary "no more pages" return is the only other way here, and
            // that one has nothing stale to clear because it's always appending. The reaction,
            // comment and tag caches stay: other screens read them too (see `applyPageRead`).
            if replacingFeed, AccountEpoch.isCurrent(epoch), generation == feedGeneration {
                feed = []
            }
            return
        }

        // `items` is non-empty only on the iteration that also set `pageRead`.
        guard let pageRead else { return }
        let postIds = items.map(\.post.id)
        let fetchedReactions = pageRead.reactions
        let fetchedComments = pageRead.comments
        let tagRead = pageRead.tags
        let tagReadStart = pageRead.tagReadStart
        await showingPageAfter?()

        // One guard covering every write below, placed after the LAST await rather than before
        // the first merge, so nothing lands from a session that has since been replaced. The
        // generation too: a refresh that started while reactions and profiles were hydrating
        // bumps the generation but not the epoch, and this older request must not replace or
        // append to the feed it produced.
        guard AccountEpoch.isCurrent(epoch), generation == feedGeneration else { return }
        if replacingFeed {
            // Written per post on this page, never replaced wholesale: these caches are shared
            // with every screen showing a post, not only the feed. A post opened from a
            // notification is usually not on page one, and replacing the caches with page one's
            // answer emptied that open post's reactions and tags until its poll came round.
            applyPageRead(reactions: fetchedReactions, comments: fetchedComments, requested: postIds)
            applyTagRead(tagRead, requested: postIds, readStartedAt: tagReadStart)
            feed = items
        } else {
            applyPageRead(reactions: fetchedReactions, comments: fetchedComments, requested: postIds)
            applyTagRead(tagRead, requested: postIds, readStartedAt: tagReadStart)
            // Re-deduped against the live feed, not only `existingIds`: that snapshot
            // predates this function's awaits, and a straddle completion landing during them
            // holds rows this page can also contain (they sit below the old cursor, which is
            // where the next page begins). See completeStraddlingDays for the same rule.
            let currentIds = Set(feed.map(\.post.id))
            feed.append(contentsOf: items.filter { !currentIds.contains($0.post.id) })
        }
    }

    /// Completes any author-day group that straddles the bottom of the fetched window.
    ///
    /// The feed pages by post (`feedPageSize` = 15, keyset on `created_at`), but the feed now
    /// RENDERS author-days (`FeedUnit`), and a prolific day can straddle a page boundary: the
    /// page holds mira's 11 PM shots while her 8 AM shots sit below the cursor. Grouped
    /// naively, her unit would render incomplete and then GROW as later pages land, rewriting
    /// its count and strip under the reader. This fetches the below-the-cursor remainder of
    /// every group whose 04:00 day-window extends past the oldest fetched row, so a unit is
    /// complete the first time it renders.
    ///
    /// The extra posts sit BELOW the keyset cursor on purpose, and the cursor is not moved:
    /// the next ordinary page will re-return them and `dedupedItems` (which exists as exactly
    /// this backstop) drops them. One query per straddling author-day; on any given page that
    /// is the handful of authors active around the boundary, usually zero or one.
    /// Reentrancy guard, same as `isLoadingMoreFeed`'s. This function was the one mutating
    /// feed path WITHOUT one, and it races with itself: the last unit's `onAppear` fires a
    /// task per appearance and reload() calls this directly, so two overlapping runs each
    /// snapshotted `existingIds` before either had appended, fetched the same below-horizon
    /// posts, and appended them twice. On device that rendered a real day as 21 shots of
    /// ~12 photos, and the duplicate post ids scrambled the pager's identity mapping so
    /// strip taps showed the wrong photograph.
    ///
    /// Serialised, not skipped (audit A-5, 1.6.1). The old guard returned early when a run was
    /// already going, so a pull-to-refresh whose own completion arrived while a paging run
    /// from the old feed was still in flight simply never completed the NEW feed's bottom day.
    /// A caller now waits for the run ahead of it and then runs itself, against the feed as
    /// it is by then. The run owns `straddleRun` and clears it itself, before it finishes, so
    /// a waiter that wakes never finds a finished task still parked there.
    private var straddleRun: Task<Void, Never>?
    private var straddleRunId = 0

    func completeStraddlingDays(currentUserId: UUID) async {
        while let running = straddleRun { await running.value }
        straddleRunId += 1
        let runId = straddleRunId
        let run = Task { [weak self] in
            guard let self else { return }
            await self.runStraddleCompletion(currentUserId: currentUserId)
            if self.straddleRunId == runId { self.straddleRun = nil }
        }
        straddleRun = run
        await run.value
    }

    /// Whether a straddle run may still write: same account, same feed generation, and no
    /// refresh in flight. The generation alone isn't enough, because `loadFeed` bumps it before
    /// its page lands: a run that started in that gap captured the NEW generation while
    /// reading the OLD feed, and would append the old feed's bottom day into the new one.
    private func straddleRunIsCurrent(epoch: Int, generation: Int) -> Bool {
        AccountEpoch.isCurrent(epoch) && generation == feedGeneration && !isLoadingFeed
    }

    private func runStraddleCompletion(currentUserId: UUID) async {
        let epoch = AccountEpoch.current
        let generation = feedGeneration
        guard straddleRunIsCurrent(epoch: epoch, generation: generation) else { return }
        // No more pages means nothing sits below the window; every group is already whole.
        guard hasMoreFeed, let oldest = feed.map(\.post.createdAt).min() else { return }
        let calendar = Calendar.current
        let horizonDay = FeedUnit.dayKey(for: oldest, calendar: calendar)

        // Only groups filed under the horizon's own day can have members below it: any
        // earlier-day post in `feed` got there via a previous completion pass and its group
        // was completed then.
        let straddling = Set(
            feed.filter { FeedUnit.dayKey(for: $0.post.createdAt, calendar: calendar) == horizonDay }
                .map(\.post.userId))
        guard !straddling.isEmpty else { return }

        // Same explicit format `keysetFilter(after:)` uses, for the same ambiguity reason.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let dayStart = formatter.string(from: horizonDay.addingTimeInterval(FeedUnit.dayBoundaryHour))
        let horizon = formatter.string(from: oldest)

        let existingIds = Set(feed.map(\.post.id))
        var completions: [FeedItem] = []
        for authorId in straddling where !blockedIds.contains(authorId) {
            let extra: [Post]? = try? await supabase
                .from("posts").select()
                .eq("user_id", value: authorId.uuidString)
                .eq("hidden", value: false)
                .gte("created_at", value: dayStart)
                .lt("created_at", value: horizon)
                .order("created_at", ascending: false)
                // A day cannot meaningfully exceed this; the strip caps at 20 and the
                // contact sheet absorbs the rest, so a runaway day is bounded here too.
                .limit(60)
                .execute().value
            // After every await, not only the last: the profile lookup below reads `feed`,
            // which a refresh may have replaced while this query was out.
            guard straddleRunIsCurrent(epoch: epoch, generation: generation) else { return }
            guard let extra, !extra.isEmpty else { continue }
            // The author is already on this page, so the profile is already in hand.
            guard let profile = feed.first(where: { $0.author.id == authorId })?.author else { continue }
            completions.append(contentsOf: extra.compactMap { post in
                existingIds.contains(post.id) ? nil : FeedItem(post: post, author: profile)
            })
        }
        guard !completions.isEmpty, straddleRunIsCurrent(epoch: epoch, generation: generation) else { return }

        // Same batch pass a page gets, so a completed shot has its reactions the moment it
        // can be swiped to.
        let postIds = completions.map(\.post.id)
        let tagReadStart = tagWriteClock
        async let reactions = batchReactions(postIds: postIds)
        async let comments = batchComments(postIds: postIds, currentUserId: currentUserId)
        async let tags = batchTags(postIds: postIds)
        let fetchedReactions = await reactions
        let fetchedComments = await comments
        let tagRead = await tags
        guard straddleRunIsCurrent(epoch: epoch, generation: generation) else { return }

        applyPageRead(reactions: fetchedReactions, comments: fetchedComments, requested: postIds)
        applyTagRead(tagRead, requested: postIds, readStartedAt: tagReadStart)
        // Deduped against the feed AS IT IS NOW, not the snapshot from before this
        // function's awaits: anything else that appended while those were in flight would
        // otherwise be appended a second time here. The guard above should make this
        // unreachable; it stays because an unreachable duplicate is cheaper than a rendered
        // one.
        let currentIds = Set(feed.map(\.post.id))
        feed.append(contentsOf: completions.filter { !currentIds.contains($0.post.id) })
    }

    /// Loads tags for a few posts outside a feed page (the Spotlight item's inputs, see
    /// `loadSpotlightMenuInputs`). Applied per chunk through `applyTagRead`: a chunk that
    /// answered sets every one of its posts, a chunk that failed changes none of them.
    func loadTags(for postIds: [UUID]) async {
        guard !postIds.isEmpty else { return }
        let epoch = AccountEpoch.current
        let tagReadStart = tagWriteClock
        var reads: [(read: TagRead?, requested: [UUID])] = []
        for chunk in postIds.chunked(into: QueryBatch.inListLimit) {
            reads.append((await batchTags(postIds: chunk), chunk))
        }
        guard AccountEpoch.isCurrent(epoch) else { return }
        for (read, requested) in reads { applyTagRead(read, requested: requested, readStartedAt: tagReadStart) }
    }

    /// Loads tags for a single post (e.g. a detail view opened outside the feed) into the caches.
    /// This is the read `setTags` and `removeMyTag` finish with, so a post whose last tag was
    /// just removed must come back as `[]`, which `applyTagRead` makes it.
    func loadTags(for postId: UUID) async {
        // Reached by simply opening a post, not by a user action on it, so it is a passive read
        // path rather than one of the accepted id-keyed mutations.
        let epoch = AccountEpoch.current
        let tagReadStart = tagWriteClock
        let read = await batchTags(postIds: [postId])
        guard AccountEpoch.isCurrent(epoch) else { return }
        applyTagRead(read, requested: [postId], readStartedAt: tagReadStart)
    }

    /// Replaces a post's tags with `tags`, as a diff: only rows that actually changed are written.
    ///
    /// Tags could previously only be set at the moment a photo was shared, so a forgotten tag
    /// meant deleting the post and re-sharing it. RLS lets the post's owner both add and remove,
    /// so editing after the fact needed no policy change, only this.
    ///
    /// Diffed rather than delete-all-then-reinsert so that re-saving without changes is a no-op:
    /// a blanket rewrite would churn `created_at`, and re-inserting an unchanged tag would look
    /// like a brand new tag to anything watching the table (a re-notification for a tag the
    /// person already has).
    /// What a tag edit came to. Only the Spotlight refusal is surfaced; every other failed row
    /// is still dropped quietly, as before, and the reload at the end shows what the server kept.
    enum TagEditOutcome: Equatable {
        case saved
        /// A tag insert on a frame that is up for Spotlight or chosen: the server refuses it
        /// with `in_spotlight`, because a tagged friend never agreed to be shown to everyone.
        case refusedInSpotlight
    }

    @discardableResult
    func setTags(_ tags: [PendingTag], on postId: UUID) async -> TagEditOutcome {
        let epoch = AccountEpoch.current
        markTagWrite(postId)
        let existing = tagsByPost[postId] ?? []
        let existingIds = Set(existing.map(\.taggedUserId))
        let desiredIds = Set(tags.map(\.user.id))
        var outcome = TagEditOutcome.saved

        for tag in existing where !desiredIds.contains(tag.taggedUserId) {
            _ = try? await supabase.from("post_tags").delete().eq("id", value: tag.id.uuidString).execute()
        }
        struct NewTag: Encodable {
            let post_id: UUID; let tagged_user_id: UUID; let x: Double; let y: Double
        }
        for tag in tags where !existingIds.contains(tag.user.id) {
            do {
                try await supabase.from("post_tags")
                    .insert(NewTag(post_id: postId, tagged_user_id: tag.user.id, x: tag.x, y: tag.y))
                    .execute()
            } catch let error as PostgrestError where error.message == "in_spotlight" {
                outcome = .refusedInSpotlight
            } catch {
                // Unchanged: other failed inserts were never surfaced here.
            }
        }
        // A moved tag is a position change on a row that already exists. Inert as of the tag
        // editor becoming a plain picker: every tag is now written unplaced, at the centre, so
        // nothing ever differs. Kept because this function's contract is "make the server match
        // this list", and positions are still real columns.
        for tag in tags {
            guard let row = existing.first(where: { $0.taggedUserId == tag.user.id }),
                  abs(row.x - tag.x) > 0.001 || abs(row.y - tag.y) > 0.001 else { continue }
            struct Move: Encodable { let x: Double; let y: Double }
            _ = try? await supabase.from("post_tags").update(Move(x: tag.x, y: tag.y))
                .eq("id", value: row.id.uuidString).execute()
        }
        // Again once the rows have landed, so only a read that starts after them can apply.
        // Guarded: a departing account's trailing call must not advance the clock for whoever
        // is signed in now (2026-10-21 reopen of this row).
        if AccountEpoch.isCurrent(epoch) { markTagWrite(postId) }
        await loadTags(for: postId)
        return outcome
    }

    /// Withdraws the current user's own tag from someone else's photo.
    ///
    /// Relies on the `post_tags: tagged user removes self` policy (see
    /// supabase/migrations/2026-08-01_tag_self_removal.sql). Scoped by `tagged_user_id` as well as
    /// post so it can never take anyone else's tag down, even if called wrongly.
    func removeMyTag(from postId: UUID, userId: UUID) async {
        let epoch = AccountEpoch.current
        markTagWrite(postId)
        _ = try? await supabase.from("post_tags").delete()
            .eq("post_id", value: postId.uuidString)
            .eq("tagged_user_id", value: userId.uuidString)
            .execute()
        if AccountEpoch.isCurrent(epoch) { markTagWrite(postId) }
        await loadTags(for: postId)
    }

    /// Whether the current user is tagged in a post (drives the "remove me" affordance).
    func isTagged(_ userId: UUID, in postId: UUID) -> Bool {
        (tagsByPost[postId] ?? []).contains { $0.taggedUserId == userId }
    }

    /// Batch-loads photo tags + the tagged users' profiles for a page of posts.
    /// `nil` when the read failed. A post with no tags is simply absent from `tags`, which is
    /// why `applyTagRead` needs the ids that were asked about, not only the answer.
    private func batchTags(postIds: [UUID]) async -> TagRead? {
        guard !postIds.isEmpty else { return TagRead(tags: [:], profiles: [:]) }
        guard let rows: [PostTag] = try? await supabase.from("post_tags").select()
            .in("post_id", values: postIds.map(\.uuidString)).execute().value else { return nil }
        guard !rows.isEmpty else { return TagRead(tags: [:], profiles: [:]) }
        let profiles = await fetchProfiles(ids: Array(Set(rows.map(\.taggedUserId))))
        return TagRead(tags: Dictionary(grouping: rows, by: \.postId), profiles: profiles)
    }

    /// One tags read: the rows by post, and the tagged users' profiles for their labels.
    struct TagRead {
        var tags: [UUID: [PostTag]]
        var profiles: [UUID: UserProfile]
    }

    /// The one writer of a page's reactions and comments READ into the shared caches.
    ///
    /// Every requested id is ASSIGNED, `[]` when the answer has no rows for it, so a post whose
    /// last reaction was withdrawn reads as zero rather than keeping it. Ids not requested are
    /// left alone: PostDetailView, a profile and the Darkroom read these same caches for posts
    /// that are not on the feed's page, and a feed reload used to empty them. A failed read
    /// (`nil`) changes nothing. A post with a reaction write in flight keeps its optimistic
    /// state, the same rule `refreshReactions` follows.
    func applyPageRead(reactions: [UUID: [PostReaction]]?, comments: [UUID: [CommentInfo]]?,
                       requested postIds: [UUID]) {
        if let reactions {
            for id in postIds where !reactionWritesInFlight.contains(id) {
                reactionsByPost[id] = reactions[id] ?? []
            }
        }
        if let comments {
            for id in postIds { commentsByPost[id] = comments[id] ?? [] }
        }
    }

    /// The one writer of a tags READ into `tagsByPost` for posts already on screen.
    ///
    /// Every requested id is ASSIGNED, `[]` when the answer has no rows for it: a merge only
    /// ever adds, so removing a post's only tag left its chip up, and Spotlight's "Put it up"
    /// stayed disabled as tagged until the next full reload (audit A-3, 1.6.1). A failed read
    /// (`nil`) changes nothing, so a flaky connection can't strip every chip either.
    ///
    /// `readStartedAt` is `tagWriteClock` as the read was sent. A post whose tags were written
    /// after that keeps what it has: a batch read that left before a tag edit could otherwise
    /// land after it and erase the tag just added, until the next full reload.
    func applyTagRead(_ read: TagRead?, requested postIds: [UUID], readStartedAt: Int? = nil) {
        guard let read else { return }
        for id in postIds where !tagWrittenAfter(id, readStartedAt: readStartedAt) {
            tagsByPost[id] = read.tags[id] ?? []
        }
        tagProfiles.merge(read.profiles) { _, new in new }
    }

    /// Ticks as a tag write starts and again once its rows have landed (see `applyTagRead`).
    @ObservationIgnored private(set) var tagWriteClock = 0
    @ObservationIgnored private var tagWrittenAt: [UUID: Int] = [:]

    func markTagWrite(_ postId: UUID) {
        tagWriteClock += 1
        tagWrittenAt[postId] = tagWriteClock
    }

    private func tagWrittenAfter(_ postId: UUID, readStartedAt: Int?) -> Bool {
        guard let readStartedAt, let written = tagWrittenAt[postId] else { return false }
        return written > readStartedAt
    }

    /// `nil` when the read failed, so a poll that couldn't reach the server leaves the bars as
    /// they were rather than zeroing them (audit A-2, 1.6.1).
    private func batchReactions(postIds: [UUID]) async -> [UUID: [PostReaction]]? {
        guard !postIds.isEmpty else { return [:] }
        guard let rows: [PostReaction] = try? await supabase.from("post_reactions").select()
            .in("post_id", values: postIds.map(\.uuidString)).execute().value else { return nil }
        // Defense-in-depth over RLS: filters stale/offline-cached rows from blocked users too.
        return Dictionary(grouping: rows.filter { !blockedIds.contains($0.userId) }, by: \.postId)
    }

    /// nil when the comments or their likes could not be read, never an empty answer: a page
    /// whose read failed must not clear every card's comment preview (same rule as
    /// `batchReactions` and `batchTags`).
    private func batchComments(postIds: [UUID], currentUserId: UUID) async -> [UUID: [CommentInfo]]? {
        guard !postIds.isEmpty else { return [:] }
        guard let allComments: [PostComment] = try? await supabase.from("post_comments").select()
            .in("post_id", values: postIds.map(\.uuidString))
            .order("created_at", ascending: true).execute().value else { return nil }
        // Defense-in-depth over RLS: filters stale/offline-cached rows from blocked users too.
        let comments = allComments.filter { !blockedIds.contains($0.userId) }
        guard !comments.isEmpty else { return [:] }

        struct LikeRow: Decodable { let comment_id: UUID; let user_id: UUID }
        guard let likes: [LikeRow] = try? await supabase.from("comment_likes").select("comment_id,user_id")
            .in("comment_id", values: comments.map(\.id.uuidString)).execute().value else { return nil }
        let profiles = await fetchProfiles(ids: Array(Set(comments.map(\.userId))))

        // Group likes by comment once, rather than scanning the whole likes array per comment
        // (O(comments × likes) on the main actor). Negligible at a page of ~15 posts, but it
        // degrades quadratically if a post ever accrues many comments and likes.
        let likesByComment = Dictionary(grouping: likes, by: \.comment_id)

        var byPost: [UUID: [CommentInfo]] = [:]
        for comment in comments {
            let commentLikes = likesByComment[comment.id] ?? []
            let info = CommentInfo(comment: comment, author: profiles[comment.userId],
                                   likeCount: commentLikes.count,
                                   likedByMe: commentLikes.contains { $0.user_id == currentUserId })
            byPost[comment.postId, default: []].append(info)
        }
        for (postId, list) in byPost {
            byPost[postId] = Self.rank(list)
        }
        return byPost
    }

    /// The "most relevant" comment order used on both the feed and the detail view: most-liked
    /// conversation first, ties broken oldest-created-first, each comment followed by its replies
    /// oldest first. Ranked by thread, not by comment: a liked reply ranked on its own climbed
    /// above the comment it answered and read as an answer to nothing (2026-10-26).
    static func rank(_ comments: [CommentInfo]) -> [CommentInfo] {
        CommentThreads.flattened(CommentThreads.build(comments, rootsBefore: CommentThreads.byLikes))
    }

    /// Optimistic react/unreact that updates the shared cache (so cards stay in sync as they
    /// recycle) + the server.
    /// Toggles the current user's reaction, updating the shared cache immediately so every card
    /// showing this post reflects it, then rolling back if the write never landed.
    ///
    /// Without the rollback, a reaction made in a dead zone stayed on screen indefinitely: you'd
    /// see your own emoji highlighted and nobody else would ever see it, with nothing to indicate
    /// anything had gone wrong. `follow`/`unfollow` above have always restored on failure for
    /// exactly this reason; reactions never got the same treatment. The roll-photo equivalents
    /// happen to be safe already because they refetch afterwards, so only this path could strand.
    ///
    /// Returns false only when this tap was rolled back, the one case the screen has to say
    /// so ("Couldn't send that reaction."): the haptic alone read as nothing having happened.
    /// A write superseded by a later tap, or by an account change, is not a failure.
    ///
    /// `authorId` is the post's author, when the caller has it: an added reaction that lands on
    /// the inviter's post is the hello `NewAccountIntro.InviterNudge` waits for.
    @discardableResult
    func reactToPost(_ postId: UUID, emoji: String, userId: UUID, authorId: UUID? = nil) async -> Bool {
        // Decide and show the change now, on the current state, so the tap feels instant...
        var current = reactionsByPost[postId] ?? []
        let removing = current.contains { $0.emoji == emoji && $0.userId == userId }
        if removing {
            current.removeAll { $0.emoji == emoji && $0.userId == userId }
        } else {
            current.append(PostReaction(id: UUID(), postId: postId, userId: userId, emoji: emoji))
        }
        reactionsByPost[postId] = current
        let revisionKey = "\(postId)|\(emoji)|\(userId)"
        let revision = (reactionRevisions[revisionKey] ?? 0) + 1
        reactionRevisions[revisionKey] = revision
        let epoch = AccountEpoch.current

        let previous = reactionQueues[postId]
        let write = Task { [weak self] () -> Bool in
            _ = await previous?.value
            guard let self, AccountEpoch.isCurrent(epoch) else { return true }
            self.reactionWritesInFlight.insert(postId)
            defer { self.reactionWritesInFlight.remove(postId) }
            let landed = removing
                ? await self.removeReaction(postId: postId, emoji: emoji, userId: userId)
                : await self.addReaction(postId: postId, emoji: emoji, userId: userId)
            if landed, !removing, AccountEpoch.isCurrent(epoch) {
                NewAccountIntro.InviterNudge.noteInteraction(withAuthor: authorId, userId: userId)
            }
            guard !landed, AccountEpoch.isCurrent(epoch) else { return true }
            // Roll back only if no later tap on this emoji has taken over the screen. Tap, untap,
            // tap: if the first add fails after the third tap, the third tap's intent stands and
            // its own write (already queued) is what reconciles the server.
            guard self.reactionRevisions[revisionKey] == revision else { return true }
            var now = self.reactionsByPost[postId] ?? []
            if removing {
                if !now.contains(where: { $0.emoji == emoji && $0.userId == userId }) {
                    now.append(PostReaction(id: UUID(), postId: postId, userId: userId, emoji: emoji))
                }
            } else {
                now.removeAll { $0.emoji == emoji && $0.userId == userId }
            }
            self.reactionsByPost[postId] = now
            Haptics.error()
            ReviewPrompt.noteVisibleFailure()
            return false
        }
        reactionQueues[postId] = write
        let ok = await write.value
        if reactionQueues[postId] == write { reactionQueues[postId] = nil }
        return ok
    }

    /// Re-reads reactions for posts that are on screen, so someone else's reaction appears while
    /// you're holding the app instead of only after you navigate somewhere that refetches.
    ///
    /// The app was otherwise entirely act-to-update: three people could react to your photo while
    /// you were looking at it and nothing would move. The reaction bar already has the bounce and
    /// the rolling count built for this moment, they just never fired for anyone but you.
    ///
    /// Deliberately narrow. It refreshes only the posts a caller says are visible, only reactions
    /// (not comments or tags), and skips any post with a write in flight. Polling the whole feed
    /// would turn a quiet app into a steady stream of requests for the one row in ten that
    /// changed, and reactions are the only thing cheap and lively enough to be worth the traffic.
    func refreshReactions(postIds: [UUID]) async {
        let epoch = AccountEpoch.current
        let wanted = postIds.filter { !reactionWritesInFlight.contains($0) }
        guard !wanted.isEmpty else { return }
        let readStartedAt = reactionWriteClock
        let fresh = await batchReactions(postIds: wanted)
        // This is the poll LiveRefresh runs every 8 to 20 seconds, so it is the request most
        // likely to be in flight across an account switch. Keyed by post id, so a stale entry is
        // unlikely to surface under a card belonging to the new account, but writing another
        // account's reactions into shared state is exactly the thing this release is closing.
        // A failed poll (`nil`) writes nothing: assigning `[]` per post below zeroed every
        // visible bar until the next poll landed, 8 to 20 seconds later (audit A-2, 1.6.1).
        guard AccountEpoch.isCurrent(epoch) else { return }
        applyReactionsRead(fresh, requested: wanted, readStartedAt: readStartedAt)
    }

    /// The one writer of a reactions READ into `reactionsByPost` for posts already on screen.
    /// `nil` (a failed read) changes nothing. `readStartedAt` is `reactionWriteClock` as the
    /// read was sent: a post `noteReactionMadeElsewhere` wrote to after that keeps what it has,
    /// the same contract `applyTagRead` holds for tags.
    func applyReactionsRead(_ fresh: [UUID: [PostReaction]]?, requested postIds: [UUID], readStartedAt: Int) {
        guard let fresh else { return }
        for id in postIds where !reactionWritesInFlight.contains(id) && !reactionWrittenAfter(id, readStartedAt: readStartedAt) {
            // Assigned per post rather than merged, so a reaction someone REMOVED disappears.
            // `merge` would only ever add, leaving withdrawn reactions on screen forever.
            reactionsByPost[id] = fresh[id] ?? []
        }
    }

    /// Whether `noteReactionMadeElsewhere` landed a reaction for this post after this poll
    /// started, so a read sent before it must not overwrite what it added.
    private func reactionWrittenAfter(_ postId: UUID, readStartedAt: Int) -> Bool {
        guard let written = reactionWrittenAt[postId] else { return false }
        return written > readStartedAt
    }

    /// Posts a comment and refreshes just that post's cached comments.
    /// Returns false if the comment didn't reach the server (offline, RLS, …) so the
    /// composer can restore the draft instead of silently losing what was typed.
    /// `authorId` is the post's author, when the caller has it; see `reactToPost`.
    @discardableResult
    func commentOnPost(_ postId: UUID, body: String, userId: UUID, authorId: UUID? = nil,
                       commenter: AppUser? = nil, parentId: UUID? = nil) async -> Bool {
        // Captured before the first await: a comment sent just before an account switch must
        // not land the old account's comment list (with its likedByMe) in the new one's cache.
        let epoch = AccountEpoch.current
        let created = await addComment(postId: postId, body: body, userId: userId, parentId: parentId)
        if created != nil, AccountEpoch.isCurrent(epoch) {
            NewAccountIntro.InviterNudge.noteInteraction(withAuthor: authorId, userId: userId)
        }
        let fresh = await fetchComments(postId: postId, currentUserId: userId)
        guard AccountEpoch.isCurrent(epoch) else { return created != nil }
        // A failed re-read keeps the cache: `nil` is not "no comments", and writing it as one
        // emptied the thread and the card's preview (audit A-4, 1.6.1).
        if let fresh {
            commentsByPost[postId] = fresh
        } else if let created {
            // The comment landed but the thread could not be read back. Kept as it would have
            // read, or the person sees it vanish and types it again, posting it twice. The
            // author comes from any comment of theirs already on screen, then a profile this
            // session holds, then the signed-in account itself, so a first-ever comment still
            // carries its own handle rather than "@someone"; the next good read fills in the rest.
            let author = commentsByPost.values.lazy.flatMap { $0 }
                .first { $0.comment.userId == userId }?.author
                ?? knownProfile(id: userId)
                ?? commenter.flatMap { me in
                    me.id == userId ? UserProfile(id: me.id, username: me.username, avatarPath: me.avatarPath,
                                                  bio: me.bio, displayName: me.displayName,
                                                  coverPath: me.coverPath, createdAt: me.createdAt) : nil
                }
            var list = commentsByPost[postId] ?? []
            if !list.contains(where: { $0.id == created.id }) {
                list.append(CommentInfo(comment: created, author: author, likeCount: 0, likedByMe: false))
                commentsByPost[postId] = Self.rank(list)
            }
        }
        return created != nil
    }

    /// Fetches the newest `limit` posts without assigning them: the "New posts" check (five is
    /// plenty to compare the top), and the Feed tab's dot before the feed has loaded (a whole
    /// page, `pageSize`).
    func peekFeed(currentUserId: UUID, limit: Int = 5) async -> [FeedItem] {
        // The "new posts available" poll writes the follow graph too, so it needs the same guard
        // as the primary path. It returns early rather than returning stale items, because its
        // caller compares the result against the live feed to decide whether to show a banner.
        let epoch = AccountEpoch.current
        let following = await fetchFollowingIds(userId: currentUserId)
        guard AccountEpoch.isCurrent(epoch) else { return [] }
        // A failed follows read bails the same way: peeking with only your own id would find
        // your newest post, differ from the feed's top, and raise "New posts" for nothing.
        guard applyFollowingRead(following) else { return [] }
        await loadBlocked(userId: currentUserId, epoch: epoch)
        guard AccountEpoch.isCurrent(epoch) else { return [] }
        var authorIds = Array(followingIds)
        authorIds.append(currentUserId)   // your own posts show in your feed too

        let posts: [Post] = await QueryBatch.inChunks(authorIds.map(\.uuidString)) { chunk in
            (try? await supabase
            .from("posts").select()
            .in("user_id", values: chunk)
            .eq("hidden", value: false)
            .order("created_at", ascending: false)
            .limit(limit)
            .execute().value) ?? []
        }.sorted { $0.createdAt > $1.createdAt }.prefix(limit).map { $0 }

        let visible = posts.filter { !blockedIds.contains($0.userId) }
        let profiles = await fetchProfiles(ids: Array(Set(visible.map(\.userId))))
        return visible.compactMap { post in
            profiles[post.userId].map { FeedItem(post: post, author: $0) }
        }
    }

    // MARK: - Posts

    /// Creates the post, then attaches `tags` if any were given.
    ///
    /// Returns the post as the server wrote it and whether the tags saved. The post also goes
    /// into `ownPostsByPhotoId`, so the Darkroom's Spotlight item knows it without a lookup.
    ///
    /// `tagsSaved` is `true` once they're confirmed attached (or there were none to attach at
    /// all), `false` on a genuine tag-insert failure the caller should surface (with a retry via
    /// the post's own "Edit tags"), and `nil` when it was cancelled rather than failed
    /// (not the user's fault, so nothing to show). This never throws for the tag insert: by the
    /// time it runs the post already exists, and a failed tag insert must not make a publish that
    /// genuinely succeeded look like it failed, which is what throwing here would do to every
    /// caller. Only the post write itself can still throw.
    ///
    /// This used to swallow the tag insert behind a bare `try?`: the post published, the tags
    /// silently never stuck, and nobody who was meant to be tagged was ever notified, with no
    /// error surfaced to the person who tagged them either. Mirrors `updatePostCaption` and
    /// `deletePost`'s tri-state treatment of their own writes.
    @discardableResult
    func createPost(photo: Photo, caption: String?, userId: UUID, tags: [PendingTag] = []) async throws -> CreatedPost {
        let epoch = AccountEpoch.current
        struct Insert: Encodable {
            let user_id: UUID
            let photo_id: UUID
            let storage_path: String
            let thumb_path: String?
            let feed_path: String?
            let taken_at: Date
            let caption: String?
        }
        let trimmed = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
        let created: Post = try await supabase.from("posts").insert(Insert(
            user_id: userId,
            photo_id: photo.id,
            storage_path: photo.storagePath,
            thumb_path: photo.thumbPath,
            feed_path: photo.feedPath,
            taken_at: photo.takenAt,
            caption: (trimmed?.isEmpty ?? true) ? nil : trimmed
        )).select().single().execute().value
        if AccountEpoch.isCurrent(epoch) {
            ownPostsByPhotoId[photo.id] = created
            ownPostsAsked.insert(photo.id)
        }
        // The Spotlight item reads the post's tags, known only once they are attached below.
        // Fire-and-forget at the exit, like the badges.
        defer { Task { await loadSpotlightMenuInputs(for: [created], userId: userId) } }
        // Deliberately NOT marked seen at creation. It was, briefly (2026-08-24): "born seen"
        // paired with the ledger's own-author exclusion. But a seen mark is what retention
        // clears on, so a post made before 4am vanished from its AUTHOR's own feed at the
        // boundary without ever being consciously seen there, while staying visible to
        // everyone else, which reads as "my post is gone". The own-author exclusion keeps it
        // off your own tab dot; the post stays honestly unseen in your own feed until you
        // actually meet it there.
        Activation.log(.postShared)
        Usage.log(.postShared)
        // The tile's headline state is "your last frame and what happened to it", and this is the
        // moment a frame becomes one that can have things happen to it.
        WidgetSync.refresh()
        // Sharing is the other moment a badge most plausibly just became true (`shared` itself,
        // first time; `well_met` can only start accruing once something exists to react to).
        // Fire-and-forget: this must never gate the post the user just watched succeed.
        Task { await refreshOwnBadges() }
        // The tenth post is one of the rating prompt's moments. Counted on the server, never
        // from loaded pages; the ask itself waits in `ReviewPromptCenter` until whatever posted
        // this (the sort deck, the share sheet, the pager) has gone.
        if !ReviewPrompt.askedThisVersion(userId: userId) {
            Task { [weak self] in
                guard let self, let ordinal = await self.ownPostOrdinal(of: created),
                      AccountEpoch.isCurrent(epoch) else { return }
                ReviewPromptCenter.shared.checkPostMilestone(ordinal: ordinal, userId: userId)
            }
        }

        guard !tags.isEmpty else { return CreatedPost(post: created, tagsSaved: true) }
        struct TagInsert: Encodable { let post_id: UUID; let tagged_user_id: UUID; let x: Double; let y: Double }
        let rows = tags.map { TagInsert(post_id: created.id, tagged_user_id: $0.user.id, x: $0.x, y: $0.y) }
        do {
            try await supabase.from("post_tags").insert(rows).execute()
        } catch {
            guard !UserFacingError.isCancellation(error) else { return CreatedPost(post: created, tagsSaved: nil) }
            Self.log.error("createPost tag insert failed: \(String(describing: error), privacy: .public)")
            return CreatedPost(post: created, tagsSaved: false)
        }
        return CreatedPost(post: created, tagsSaved: true)
    }

    /// Reinserts items an undo-first action removed optimistically (an undone post delete or
    /// block; see `UndoCenter`), restoring the feed's own `created_at DESC, id DESC` order so
    /// the units regroup exactly as before. Deduped against the live feed: a refresh landing
    /// inside the undo window may already have brought a row back.
    func restore(_ items: [FeedItem]) {
        let existing = Set(feed.map(\.post.id))
        feed.append(contentsOf: items.filter { !existing.contains($0.post.id) })
        feed.sort {
            ($0.post.createdAt, $0.post.id.uuidString) > ($1.post.createdAt, $1.post.id.uuidString)
        }
    }

    /// Deletes a post (owner only, enforced by the "posts: delete own" policy).
    ///
    /// Returns `true` once the delete has actually landed, `false` on a genuine failure the
    /// caller should tell the user about, and `nil` when it was cancelled rather than failed
    /// (not the user's fault, so nothing to show). Mirrors `updatePostCaption`, and the same
    /// decision `PhotoService.deletePhoto`/`deletePhotos` already made for photos: the local
    /// `feed` removal is gated on the write actually succeeding.
    ///
    /// This used to swallow the error and remove the card from `feed` regardless of whether the
    /// delete ever reached the server. That is worse than a caption silently not saving: it told
    /// someone their photo was taken down while it stayed live and visible to everyone else,
    /// with nothing left on screen to prompt a retry.
    @discardableResult
    func deletePost(id: UUID) async -> Bool? {
        // Captured for the Spotlight writes below, which must not land in another account.
        let epoch = AccountEpoch.current
        struct DeletedRow: Decodable { let id: UUID }
        let deleted: [DeletedRow]
        do {
            // Read back: a DELETE that RLS filtered to zero rows (sent under another account
            // after a switch) does not throw, and used to report a post taken down that was not.
            deleted = try await supabase.from("posts").delete().eq("id", value: id.uuidString)
                .select("id").execute().value
        } catch {
            guard !UserFacingError.isCancellation(error) else { return nil }
            Self.log.error("deletePost failed: \(String(describing: error), privacy: .public)")
            return false
        }
        guard !deleted.isEmpty else {
            // Superseded by an account switch, not the person's failure: nothing to show.
            guard AccountEpoch.isCurrent(epoch) else { return nil }
            Self.log.error("deletePost removed zero rows")
            return false
        }
        guard AccountEpoch.isCurrent(epoch) else { return true }
        feed.removeAll { $0.post.id == id }
        ownPostsByPhotoId = ownPostsByPhotoId.filter { $0.value.id != id }
        // Same per-post caches `dropPosts(forDeletedPhotoIds:)` clears, so nothing stays keyed
        // to a post id no card displays anymore.
        reactionsByPost.removeValue(forKey: id)
        commentsByPost.removeValue(forKey: id)
        tagsByPost.removeValue(forKey: id)
        // The row cascades server-side; the strip, the sheet, the shelves and the menu's entry
        // must not keep a frame that is gone.
        pruneSpotlightFrames { $0.postId == id }
        if ownSpotlightEntry?.holds(postId: id) == true { Task { await refreshOwnSpotlightEntry() } }
        return true
    }

    /// Drops the posts for photos that `PhotoService.deletePhoto`/`deletePhotos` has just
    /// CONFIRMED are gone (call only on a `true` return, never speculatively): `posts.photo_id`
    /// is `ON DELETE CASCADE`, so the row really is gone server-side for everyone the instant the
    /// photo is. Nobody else's feed goes stale (they reload from the server), but this device's
    /// already-loaded `feed` doesn't know that on its own, so without this a deleted-and-posted
    /// photo keeps showing its own now-imageless card here until the next pull-to-refresh, and
    /// the person who deleted it reasonably reads a card that's still sitting there as "the
    /// delete didn't work" rather than as a stale cache.
    ///
    /// Also clears `reactionsByPost`/`commentsByPost`/`tagsByPost` for the removed post(s) (they
    /// would otherwise hold entries keyed to a post id nothing displays anymore) and drops the
    /// photo id(s) out of `myPostedPhotoIds`, so the "already shared" badge doesn't keep reading
    /// true for a photo that no longer has a post at all.
    func dropPosts(forDeletedPhotoIds photoIds: some Sequence<UUID>) {
        let ids = Set(photoIds)
        guard !ids.isEmpty else { return }
        // Before the feed early-return below: a deleted photo's post may be up for Spotlight or
        // on a shelf without being in the loaded feed pages at all. Matched by photo id, the
        // only id a Darkroom delete has.
        pruneSpotlightFrames { ids.contains($0.photoId) }
        for id in ids { ownPostsByPhotoId.removeValue(forKey: id) }
        if ownSpotlightEntry?.holds(photoIdIn: ids) == true {
            Task { await refreshOwnSpotlightEntry() }
        }
        let removedPostIds = feed.filter { ids.contains($0.post.photoId) }.map(\.post.id)
        guard !removedPostIds.isEmpty else {
            myPostedPhotoIds.subtract(ids)
            return
        }
        feed.removeAll { ids.contains($0.post.photoId) }
        for postId in removedPostIds {
            reactionsByPost.removeValue(forKey: postId)
            commentsByPost.removeValue(forKey: postId)
            tagsByPost.removeValue(forKey: postId)
        }
        myPostedPhotoIds.subtract(ids)
    }

    /// Single-photo convenience over `dropPosts(forDeletedPhotoIds:)`, for `deletePhoto`'s callers.
    func dropPost(forDeletedPhotoId photoId: UUID) {
        dropPosts(forDeletedPhotoIds: [photoId])
    }

    /// Edit a post's caption (owner only, enforced by the "posts: update own" policy).
    ///
    /// Returns `true` once the write has actually landed, `false` on a genuine failure the
    /// caller should tell the user about (with an invitation to retry), and `nil` when the save
    /// was cancelled rather than failed (the view it was fired from went away, or a second edit
    /// superseded this one), which is not the user's fault, so nothing to show.
    ///
    /// This used to run the update, swallow whatever `try?` handed back, and apply the new
    /// caption to `feed` regardless of whether the server ever agreed: a caption that failed to
    /// save still showed the new text on screen, with the server quietly holding the old one,
    /// until the next reload (if ever) revealed the mismatch. The local update is now gated on
    /// the write actually succeeding, so a failed save cannot look like one that worked.
    ///
    /// Since Spotlight, a frame up this week or chosen refuses a caption change by name
    /// (`in_spotlight`), reported as `.refusedInSpotlight` so the screen can say why.
    @discardableResult
    func updatePostCaption(postId: UUID, caption: String?, userId: UUID) async -> CaptionSaveOutcome {
        struct U: Encodable { let caption: String? }
        do {
            try await supabase.from("posts").update(U(caption: caption))
                .eq("id", value: postId.uuidString).eq("user_id", value: userId.uuidString).execute()
        } catch {
            guard !UserFacingError.isCancellation(error) else { return .cancelled }
            if Self.spotlightRefusal(error) == "in_spotlight" { return .refusedInSpotlight }
            Self.log.error("updatePostCaption failed: \(String(describing: error), privacy: .public)")
            return .failed
        }
        if let i = feed.firstIndex(where: { $0.post.id == postId }) {
            var p = feed[i].post
            p.caption = caption
            feed[i] = FeedItem(post: p, author: feed[i].author)
        }
        return .saved
    }

    /// Whether the user has already shared this photo (to toggle the share affordance).
    func hasPosted(photoId: UUID, userId: UUID) async -> Bool {
        struct Row: Decodable { let id: UUID }
        let rows: [Row] = (try? await supabase
            .from("posts").select("id")
            .eq("user_id", value: userId.uuidString)
            .eq("photo_id", value: photoId.uuidString)
            .limit(1).execute().value) ?? []
        return !rows.isEmpty
    }

    /// The id of the user's own post of this photo, if it has one. Tags live on the POST, not
    /// the photo, so the Darkroom viewer's "Tag" action (only offered once `myPostedPhotoIds`
    /// says the shot is already shared) needs this to reach the same `setTags`/`loadTags` path
    /// `PostDetailView` and `FeedUnitCard` already use for editing an existing post's tags.
    func postId(forPhotoId photoId: UUID, userId: UUID) async -> UUID? {
        struct Row: Decodable { let id: UUID }
        let rows: [Row] = (try? await supabase
            .from("posts").select("id")
            .eq("user_id", value: userId.uuidString)
            .eq("photo_id", value: photoId.uuidString)
            .limit(1).execute().value) ?? []
        return rows.first?.id
    }

    /// Asks which of these photos have a post on the signed-in user's page, for
    /// `ownPostsByPhotoId`: one query per 200 photos, own rows only, hidden posts left out since
    /// they are not on the page. Only photos not asked about yet, unless `refresh` (a surface's
    /// own reload, which is how a post made or deleted on another phone shows up). A failed
    /// read changes nothing and leaves the photos unasked for the next caller. Then loads what
    /// the Spotlight item reads for the posts found.
    func loadOwnPosts(forPhotoIds photoIds: [UUID], userId: UUID, refresh: Bool = false) async {
        let ask = OwnPostLookup.toAsk(photoIds, asked: refresh ? [] : ownPostsAsked, inFlight: ownPostsInFlight)
        guard !ask.isEmpty else { return }
        let generation = ownPostsGeneration
        let epoch = AccountEpoch.current
        ownPostsInFlight.formUnion(ask)
        let rows: [Post]? = try? await QueryBatch.inChunks(ask.map(\.uuidString)) { chunk in
            try await supabase.from("posts").select()
                .eq("user_id", value: userId.uuidString)
                .eq("hidden", value: false)
                .in("photo_id", values: chunk)
                .execute().value
        }
        guard AccountEpoch.isCurrent(epoch), generation == ownPostsGeneration else { return }
        ownPostsInFlight.subtract(ask)
        guard let rows else { return }
        // The Spotlight item's inputs (tags above all) load BEFORE the posts are published: a
        // post the menus can see with its tags not yet known would read as untagged, and offer
        // "Put it up" on a frame the server then refuses as tagged.
        let answered = OwnPostLookup.merged([:], answer: rows, asked: ask, userId: userId)
        await loadSpotlightMenuInputs(for: ask.compactMap { answered[$0] }, userId: userId)
        guard AccountEpoch.isCurrent(epoch), generation == ownPostsGeneration else { return }
        let merged = OwnPostLookup.merged(ownPostsByPhotoId, answer: rows, asked: ask, userId: userId)
        // Only a real change is written: every mounted Darkroom frame reads this dictionary for
        // its menu, and an identical answer on each appear would redraw all of them.
        if merged != ownPostsByPhotoId { ownPostsByPhotoId = merged }
        ownPostsAsked.formUnion(ask)
    }

    /// Which of these photos have been shared to ANYONE's page, not just the caller's own, so a
    /// roll's "shared to their page" indicator works regardless of who took the shot or who shared
    /// it. One query for the whole roll rather than a round trip per photo.
    func postedPhotoIds(_ ids: [UUID]) async -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        struct Row: Decodable { let photo_id: UUID }
        let rows: [Row] = await QueryBatch.inChunks(ids.map(\.uuidString)) { chunk in
            (try? await supabase.from("posts").select("photo_id")
                .in("photo_id", values: chunk).execute().value) ?? []
        }
        return Set(rows.map(\.photo_id))
    }

    /// `nil` means the fetch FAILED (offline, server error); `[]` means it succeeded and the
    /// user genuinely has no visible posts. The two must stay distinguishable: the profile grid
    /// seeds from `profilePostsCache`, and folding failure into an empty array would let one
    /// dropped request wipe a cached grid into the "no posts yet" state.
    func fetchUserPosts(userId: UUID) async -> [Post]? {
        try? await QueryBatch.allPages { from, to in
            try await supabase
                .from("posts").select()
                .eq("user_id", value: userId.uuidString)
                .eq("hidden", value: false)
                .order("taken_at", ascending: false)
                // taken_at is not unique; the id tiebreaker keeps `.range` pages from
                // skipping or repeating rows that share it.
                .order("id", ascending: false)
                .range(from: from, to: to)
                .execute().value
        }
    }

    /// Which of `postIds` tag `userId`. A page you do not follow shows only these in its grid
    /// (see `UserPageView.gridPosts`). Empty on failure, which shows the follow prompt rather
    /// than someone's photographs.
    func postIdsTagging(_ userId: UUID, in postIds: [UUID]) async -> Set<UUID> {
        guard !postIds.isEmpty else { return [] }
        struct Row: Decodable { let post_id: UUID }
        let rows: [Row] = await QueryBatch.inChunks(postIds.map(\.uuidString)) { chunk in
            (try? await supabase.from("post_tags").select("post_id")
                .eq("tagged_user_id", value: userId.uuidString)
                .in("post_id", values: chunk).execute().value) ?? []
        }
        return Set(rows.map(\.post_id))
    }

    /// Batch-fetches posts by id, mirrors `fetchProfiles(ids:)`. Used to attach a post (for a
    /// thumbnail + navigation) to activity rows without a query per row.
    func fetchPosts(ids: [UUID]) async -> [UUID: Post] {
        guard !ids.isEmpty else { return [:] }
        let list: [Post] = await QueryBatch.inChunks(ids.map(\.uuidString)) { chunk in
            (try? await supabase.from("posts").select()
                .in("id", values: chunk).execute().value) ?? []
        }
        return Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// One post by id, for a notification tap. Unlike `fetchPosts(ids:)`, which folds a failed
    /// request into an empty result, this throws it: nil is the server answering with nothing this
    /// session can see, a throw is the request failing. See `PushLookupOutcome`.
    func lookUpPost(id: UUID) async throws -> Post? {
        let list: [Post] = try await supabase.from("posts").select()
            .eq("id", value: id.uuidString).limit(1).execute().value
        return list.first
    }

    // MARK: - Reactions

    func fetchReactions(postId: UUID) async -> [PostReaction] {
        let rows: [PostReaction] = (try? await supabase.from("post_reactions").select()
            .eq("post_id", value: postId.uuidString).execute().value) ?? []
        // Defense-in-depth over RLS: filters stale/offline-cached rows from blocked users too.
        return rows.filter { !blockedIds.contains($0.userId) }
    }

    /// Returns whether the write actually landed, so an optimistic UI can undo itself.
    @discardableResult
    func addReaction(postId: UUID, emoji: String, userId: UUID) async -> Bool {
        struct R: Encodable { let post_id: UUID; let user_id: UUID; let emoji: String }
        do {
            try await supabase.from("post_reactions")
                .insert(R(post_id: postId, user_id: userId, emoji: emoji)).execute()
            return true
        } catch let error as PostgrestError where error.code == "23505" {
            // Duplicate key: the reaction is already on the server, so the end state the caller
            // wanted already holds. Same reasoning as `follow`, a race is not a failure.
            return true
        } catch {
            return false
        }
    }

    /// Returns whether the delete actually landed, so an optimistic UI can undo itself.
    @discardableResult
    func removeReaction(postId: UUID, emoji: String, userId: UUID) async -> Bool {
        do {
            try await supabase.from("post_reactions").delete()
                .eq("post_id", value: postId.uuidString)
                .eq("user_id", value: userId.uuidString)
                .eq("emoji", value: emoji).execute()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Comments

    /// Comments for a post, each with author + like count + whether the current user liked it,
    /// ranked most-liked first (the "most relevant" order used on the feed + in the detail).
    ///
    /// `nil` when either read failed, distinct from a real `[]`: offline, the old `?? []` put
    /// "No comments yet" over a thread that has comments and emptied the card's preview
    /// (audit A-4, 1.6.1). Every writer keeps its cache on `nil`. The likes read counts too,
    /// since answering with every heart reset to zero is its own wrong answer.
    func fetchComments(postId: UUID, currentUserId: UUID) async -> [CommentInfo]? {
        guard let allComments: [PostComment] = try? await supabase.from("post_comments").select()
            .eq("post_id", value: postId.uuidString)
            .order("created_at", ascending: true)
            .execute().value else { return nil }
        // Defense-in-depth over RLS: filters stale/offline-cached rows from blocked users too.
        let comments = allComments.filter { !blockedIds.contains($0.userId) }
        guard !comments.isEmpty else { return [] }

        struct LikeRow: Decodable { let comment_id: UUID; let user_id: UUID }
        guard let likes: [LikeRow] = try? await supabase.from("comment_likes").select("comment_id,user_id")
            .in("comment_id", values: comments.map(\.id.uuidString))
            .execute().value else { return nil }
        let profiles = await fetchProfiles(ids: Array(Set(comments.map(\.userId))))

        // Group likes by comment once (see batchComments for the same reasoning) instead of
        // rescanning all likes per comment.
        let likesByComment = Dictionary(grouping: likes, by: \.comment_id)
        let items = comments.map { comment -> CommentInfo in
            let commentLikes = likesByComment[comment.id] ?? []
            return CommentInfo(comment: comment,
                               author: profiles[comment.userId],
                               likeCount: commentLikes.count,
                               likedByMe: commentLikes.contains { $0.user_id == currentUserId })
        }
        return Self.rank(items)
    }

    /// `parentId` makes it a reply in that comment's thread. Against a database without threads
    /// yet (PostgREST's PGRST204, unknown column) the reply is sent again without it, as the
    /// "@name" comment every build sent before, rather than lost.
    func addComment(postId: UUID, body: String, userId: UUID, parentId: UUID? = nil) async -> PostComment? {
        struct C: Encodable { let post_id: UUID; let user_id: UUID; let body: String; let parent_id: UUID? }
        do {
            return try await supabase.from("post_comments")
                .insert(C(post_id: postId, user_id: userId, body: body, parent_id: parentId))
                .select().single().execute().value
        } catch let error as PostgrestError where parentId != nil && error.code == "PGRST204" {
            return await addComment(postId: postId, body: body, userId: userId)
        } catch {
            return nil
        }
    }

    func deleteComment(id: UUID) async {
        _ = try? await supabase.from("post_comments").delete().eq("id", value: id.uuidString).execute()
    }

    @discardableResult
    func likeComment(id: UUID, userId: UUID) async -> Bool {
        struct L: Encodable { let comment_id: UUID; let user_id: UUID }
        do {
            try await supabase.from("comment_likes").insert(L(comment_id: id, user_id: userId)).execute()
            return true
        } catch let error as PostgrestError where error.code == "23505" {
            return true
        } catch { return false }
    }

    @discardableResult
    func unlikeComment(id: UUID, userId: UUID) async -> Bool {
        do {
            try await supabase.from("comment_likes").delete()
                .eq("comment_id", value: id.uuidString).eq("user_id", value: userId.uuidString).execute()
            return true
        } catch { return false }
    }

    /// Toggle a comment's like from the feed, updating the shared cache so every card stays in
    /// sync. Optimistic, serialized and rolled back through `OptimisticToggle`, like every other
    /// on/off write; before 2026-09-19 a refused like stayed lit forever.
    func toggleCommentLike(_ info: CommentInfo, postId: UUID, userId: UUID) async {
        func flip() {
            if var list = commentsByPost[postId], let i = list.firstIndex(where: { $0.id == info.id }) {
                list[i].likedByMe.toggle()
                list[i].likeCount += list[i].likedByMe ? 1 : -1
                commentsByPost[postId] = list
            }
        }
        flip()
        let wasLiked = info.likedByMe
        OptimisticToggle.shared.perform(key: "commentlike|\(info.comment.id)|\(userId)", write: { [weak self] in
            guard let self else { return true }
            return wasLiked ? await self.unlikeComment(id: info.comment.id, userId: userId)
                            : await self.likeComment(id: info.comment.id, userId: userId)
        }) { flip() }
    }

    // MARK: - Storage

    /// Long-lived signed URLs, persisted + reused across launches (see SignedURLStore) so the CDN
    /// caches them and cold starts skip re-signing.
    func signedURL(for path: String) async -> URL? {
        if let cached = await SignedURLStore.shared.cached(path) { return cached }
        let url = try? await supabase.storage.from("photos")
            .createSignedURL(path: path, expiresIn: Int(SignedURLStore.ttl))
        if let url { await SignedURLStore.shared.store(url, for: path) }
        return url
    }

    /// Signs many paths at once, reusing persisted URLs and minting only the misses in ONE
    /// request, mirrors `PhotoService.signedURLs(for:)` (see its comment for why this is a
    /// single `createSignedURLs` call rather than one `createSignedURL` per miss). Used for
    /// Activity row thumbnails, where the caller has already deduped to one path per distinct
    /// post.
    func signedURLs(for paths: [String]) async -> [String: URL] {
        guard !paths.isEmpty else { return [:] }
        var map: [String: URL] = [:]
        var misses: [String] = []
        for path in paths {
            if let cached = await SignedURLStore.shared.cached(path) { map[path] = cached }
            else { misses.append(path) }
        }
        guard !misses.isEmpty else { return map }

        // One result per path, success or failure, so a bad path among the misses can't take
        // the rest of the batch down; a failed path is simply absent from `map`, same as the
        // old per-path `try?`.
        guard let results = try? await supabase.storage
            .from("photos").createSignedURLs(paths: misses, expiresIn: Int(SignedURLStore.ttl))
        else { return map }

        for result in results {
            guard case .success(let path, let url) = result else { continue }
            await SignedURLStore.shared.store(url, for: path)
            map[path] = url
        }
        return map
    }

    // MARK: - Activity

    /// Recent things others did involving you: reactions + comments on your posts, and new
    /// followers. Merged and sorted newest-first.
    /// A lightweight unread count for the Activity bell, fetches only `created_at` of activity
    /// since `since` (no bodies, no profile lookups), unlike the full `fetchActivity`.
    ///
    /// Single-flighted per (user, since): `TabSignals.refresh` and `FeedView.reload` both call
    /// this on cold launch and on every foreground, and the underlying query is roughly ten
    /// round trips. Without this, that pair paid for it twice, back to back, every single time.
    func unreadActivityCount(userId: UUID, since: Date) async -> Int {
        let key = "\(userId.uuidString)|\(since.timeIntervalSince1970)"
        if let inFlight = unreadActivityCountTasks[key] {
            return await inFlight.value
        }
        let task = Task { [weak self] () -> Int in
            guard let self else { return 0 }
            return await self.computeUnreadActivityCount(userId: userId, since: since)
        }
        unreadActivityCountTasks[key] = task
        let result = await task.value
        unreadActivityCountTasks[key] = nil
        return result
    }

    private func computeUnreadActivityCount(userId: UUID, since: Date) async -> Int {
        let sinceStr = since.ISO8601Format()
        var total = 0

        let postIds = (await fetchUserPosts(userId: userId) ?? []).map(\.id.uuidString)
        if !postIds.isEmpty {
            // Counts only, nothing downstream reads a row, so these are `head: true` counts
            // rather than fetching (and discarding) every reaction/comment body.
            for chunk in postIds.chunked(into: QueryBatch.inListLimit) {
                total += (try? await supabase.from("post_reactions")
                    .select("created_at", head: true, count: .exact)
                    .in("post_id", values: chunk).neq("user_id", value: userId.uuidString)
                    .gt("created_at", value: sinceStr).execute().count) ?? 0
                total += (try? await supabase.from("post_comments")
                    .select("created_at", head: true, count: .exact)
                    .in("post_id", values: chunk).neq("user_id", value: userId.uuidString)
                    .gt("created_at", value: sinceStr).execute().count) ?? 0
            }
        }
        total += (try? await supabase.from("follows")
            .select("created_at", head: true, count: .exact)
            .eq("following_id", value: userId.uuidString)
            .gt("created_at", value: sinceStr).execute().count) ?? 0

        // Being tagged, and reactions to a photo you are IN, both appear on the Activity screen but
        // were never counted here, so the bell stayed dark while the list had something new in it.
        // A notification that leads to a screen whose badge disagrees with its contents reads as
        // the app losing track, which is the same complaint that surfaced the tagged-reaction row
        // in the first place. Rows are needed here (not just a count): `post_id` feeds the
        // tagged-reactions scan just below, matching `activityReactionsOnTaggedPosts`'s own
        // exclusions.
        struct TagRow: Decodable { let post_id: UUID; let created_at: Date }
        let tags: [TagRow] = (try? await supabase.from("post_tags").select("post_id,created_at")
            .eq("tagged_user_id", value: userId.uuidString)
            .gt("created_at", value: sinceStr).execute().value) ?? []
        total += tags.count

        // Reactions on those posts, minus the ones already counted above (a post you own) and your
        // own reactions, matching `activityReactionsOnTaggedPosts`'s exclusions exactly so the
        // badge can never disagree with the list it is counting.
        let ownedIds = Set(postIds)
        let taggedNotOwned = tags.map(\.post_id.uuidString).filter { !ownedIds.contains($0) }
        if !taggedNotOwned.isEmpty {
            for chunk in taggedNotOwned.chunked(into: QueryBatch.inListLimit) {
                total += (try? await supabase.from("post_reactions")
                    .select("created_at", head: true, count: .exact)
                    .in("post_id", values: chunk).neq("user_id", value: userId.uuidString)
                    .gt("created_at", value: sinceStr).execute().count) ?? 0
            }
        }

        // Likes on your own comments, same "the badge can never disagree with the list" reasoning
        // as the tagged-reaction count above; `activityCommentLikes` is the matching Activity-list
        // source. Rows are needed here: `id` feeds the comment-likes scan just below.
        struct OwnComment: Decodable { let id: UUID }
        let ownComments: [OwnComment] = await QueryBatch.allPages { from, to in
            (try? await supabase.from("post_comments").select("id")
                .eq("user_id", value: userId.uuidString)
                .order("id", ascending: true)
                .range(from: from, to: to).execute().value) ?? []
        }
        let ownCommentIds = ownComments.map(\.id.uuidString)
        if !ownCommentIds.isEmpty {
            for chunk in ownCommentIds.chunked(into: QueryBatch.inListLimit) {
                total += (try? await supabase.from("comment_likes")
                    .select("created_at", head: true, count: .exact)
                    .in("comment_id", values: chunk).neq("user_id", value: userId.uuidString)
                    .gt("created_at", value: sinceStr).execute().count) ?? 0
            }
        }

        // Comments and reactions on a roll photo you own, same "badge can't disagree with the
        // list" reasoning as everything else in this function; `activityRollPhotoComments` /
        // `activityRollPhotoReactions` below are the matching Activity-list sources. Embeds
        // `photos!inner(user_id)` the same way `activityRollPhotoComments` does, so the filter
        // runs server-side; counts only, nothing downstream reads a row, so `head: true`.
        total += (try? await supabase.from("photo_comments")
            .select("created_at, photos!inner(user_id)", head: true, count: .exact)
            .eq("photos.user_id", value: userId.uuidString)
            .neq("user_id", value: userId.uuidString)
            .gt("created_at", value: sinceStr).execute().count) ?? 0

        total += (try? await supabase.from("photo_reactions")
            .select("created_at, photos!inner(user_id)", head: true, count: .exact)
            .eq("photos.user_id", value: userId.uuidString)
            .neq("user_id", value: userId.uuidString)
            .gt("created_at", value: sinceStr).execute().count) ?? 0

        // @mentions of you, on a post or a roll photo, yours or not; `activityMentions` below is
        // the matching Activity-list source. Prefiltered server-side with `.ilike` (cheap, but can
        // over-match, "@bob" also matches "@bobby"), then re-checked with the exact same
        // word-boundary parser the composer and comment rendering use, so the count can never be
        // higher than what the list itself would show.
        // Comment ids already counted above as a mention, so the thread-comment counts below can
        // apply the same "the mention row wins" dedup as `shouldIncludeThreadComment` / the list
        // itself, and the badge can never be higher than what Activity would actually show.
        var mentionedCommentIds: Set<UUID> = []
        if let username = await fetchProfile(id: userId)?.username, !username.isEmpty {
            let pattern = "%@\(username)%"
            let me = username.lowercased()

            struct PostMentionRow: Decodable { let id: UUID; let body: String; let posts: Owner?
                struct Owner: Decodable { let user_id: UUID }
            }
            let postMentions: [PostMentionRow] = (try? await supabase.from("post_comments")
                .select("id, body, posts(user_id)")
                .ilike("body", value: pattern)
                .neq("user_id", value: userId.uuidString)
                .gt("created_at", value: sinceStr).execute().value) ?? []
            let matchedPostMentions = postMentions.filter {
                $0.posts?.user_id != userId && mentionedUsernames(in: $0.body).contains(me)
            }
            total += matchedPostMentions.count
            mentionedCommentIds.formUnion(matchedPostMentions.map(\.id))

            struct PhotoMentionRow: Decodable { let id: UUID; let body: String; let photos: Owner?
                struct Owner: Decodable { let user_id: UUID }
            }
            let photoMentions: [PhotoMentionRow] = (try? await supabase.from("photo_comments")
                .select("id, body, photos(user_id)")
                .ilike("body", value: pattern)
                .neq("user_id", value: userId.uuidString)
                .gt("created_at", value: sinceStr).execute().value) ?? []
            let matchedPhotoMentions = photoMentions.filter {
                $0.photos?.user_id != userId && mentionedUsernames(in: $0.body).contains(me)
            }
            total += matchedPhotoMentions.count
            mentionedCommentIds.formUnion(matchedPhotoMentions.map(\.id))
        }

        // Comments on a post/roll photo you commented on but do not own, after your own first
        // comment there, from someone else; `activityPostThreadComments` /
        // `activityRollPhotoThreadComments` are the matching Activity-list sources, same "badge
        // can't disagree with the list" reasoning as everything above, including the same
        // mention dedup (`mentionedCommentIds`, populated just above) and the same `.limit(40)`
        // bound on the caller's own comments deciding which posts/photos are in scope at all.
        struct OwnPostComment: Decodable { let post_id: UUID; let created_at: Date; let posts: Owner?
            struct Owner: Decodable { let user_id: UUID }
        }
        let ownPostComments: [OwnPostComment] = (try? await supabase.from("post_comments")
            .select("post_id, created_at, posts(user_id)")
            .eq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value) ?? []
        var postFirstCommentDate: [UUID: Date] = [:]
        for row in ownPostComments {
            guard let author = row.posts?.user_id, author != userId else { continue }
            postFirstCommentDate[row.post_id] = min(postFirstCommentDate[row.post_id] ?? row.created_at, row.created_at)
        }
        if !postFirstCommentDate.isEmpty {
            struct ThreadRow: Decodable { let id: UUID; let user_id: UUID; let created_at: Date; let post_id: UUID }
            let rows: [ThreadRow] = (try? await supabase.from("post_comments")
                .select("id, user_id, created_at, post_id")
                .in("post_id", values: postFirstCommentDate.keys.map(\.uuidString))
                .neq("user_id", value: userId.uuidString)
                .gt("created_at", value: sinceStr).execute().value) ?? []
            total += rows.filter { r in
                guard let firstDate = postFirstCommentDate[r.post_id], r.created_at > firstDate else { return false }
                return Self.shouldIncludeThreadComment(
                    authorId: r.user_id, viewerId: userId, commentId: r.id, mentionedCommentIds: mentionedCommentIds)
            }.count
        }

        struct OwnPhotoComment: Decodable { let photo_id: UUID; let created_at: Date; let photos: Owner?
            struct Owner: Decodable { let user_id: UUID }
        }
        let ownPhotoComments: [OwnPhotoComment] = (try? await supabase.from("photo_comments")
            .select("photo_id, created_at, photos(user_id)")
            .eq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value) ?? []
        var photoFirstCommentDate: [UUID: Date] = [:]
        for row in ownPhotoComments {
            guard let owner = row.photos?.user_id, owner != userId else { continue }
            photoFirstCommentDate[row.photo_id] = min(photoFirstCommentDate[row.photo_id] ?? row.created_at, row.created_at)
        }
        if !photoFirstCommentDate.isEmpty {
            struct ThreadRow: Decodable { let id: UUID; let user_id: UUID; let created_at: Date; let photo_id: UUID }
            let rows: [ThreadRow] = (try? await supabase.from("photo_comments")
                .select("id, user_id, created_at, photo_id")
                .in("photo_id", values: photoFirstCommentDate.keys.map(\.uuidString))
                .neq("user_id", value: userId.uuidString)
                .gt("created_at", value: sinceStr).execute().value) ?? []
            total += rows.filter { r in
                guard let firstDate = photoFirstCommentDate[r.photo_id], r.created_at > firstDate else { return false }
                return Self.shouldIncludeThreadComment(
                    authorId: r.user_id, viewerId: userId, commentId: r.id, mentionedCommentIds: mentionedCommentIds)
            }.count
        }

        // Your frames in Spotlight, the actor-less rows `activitySpotlight` lists, counted by the
        // same rule so the bell and the tab dot agree with what Activity shows.
        if let weeks = await fetchSpotlightWeeks(userId: userId, before: nil, limit: 12) {
            total += SpotlightActivity.unreadCount(weeks: weeks, ownId: userId, since: since)
        }

        return total
    }

    private struct ActivityRaw {
        let kind: ActivityItem.Kind
        /// nil only for an actor-less kind (`.spotlight`): the team chose the frame, and no
        /// person is named for it.
        let actorId: UUID?
        let date: Date
        let postId: UUID?
        /// Set only for a roll-photo-based raw (`.mentioned` from a photo_comments row,
        /// `.rollPhotoComment`, `.rollPhotoReaction`): the roll to open and the photo's thumbnail
        /// path, carried straight off the same embedded join `send-social-push` reads server-side.
        var rollId: UUID? = nil
        /// The roll photo itself, `photo_comments`/`photo_reactions`' own `photo_id` column
        /// (never joined, it's a plain field on the row being scanned). Matches the `photo` rider
        /// `send-social-push` puts on the equivalent push, so `activityDestination(for:)` can open
        /// the same photo the push would have, not just the roll.
        var rollPhotoId: UUID? = nil
        var rollPhotoDisplayPath: String? = nil
        /// Set on every comment-based raw: the underlying comment row's own id, so the same
        /// comment reached through two sources shows once. A thread-comment raw already
        /// represented as a mention is dropped (`shouldIncludeThreadComment`), and any raw whose
        /// comment is a reply to you gives way to its `.replied` row (`shouldGiveWayToReply`).
        var commentId: UUID? = nil
    }

    func fetchActivity(userId: UUID) async -> [ActivityItem] {
        let epoch = AccountEpoch.current
        // The source branches (activity on your posts, new followers, tags of you, reactions on
        // posts you're tagged in, comments/reactions on roll photos you own, and @mentions of you
        // anywhere) are independent round-trip sets, run them concurrently instead of one after
        // another. The block refresh is independent too; it just has to finish before the filter
        // below. The rows are already RLS-clean of blocked-either-way activity, but this view can
        // be reached without the Feed tab ever loading, and re-checking protects anything cached
        // pre-block.
        async let blockedDone: Void = loadBlocked(userId: userId)
        async let ownPostRaws = activityOnOwnPosts(userId: userId)
        async let followRaws = activityFollows(userId: userId)
        async let taggedRaws = activityTagged(userId: userId)
        async let taggedReactionRaws = activityReactionsOnTaggedPosts(userId: userId)
        async let commentLikeRaws = activityCommentLikes(userId: userId)
        async let rollCommentRaws = activityRollPhotoComments(userId: userId)
        async let rollReactionRaws = activityRollPhotoReactions(userId: userId)
        async let mentionRaws = activityMentions(userId: userId)
        async let postThreadRaws = activityPostThreadComments(userId: userId)
        async let rollThreadRaws = activityRollPhotoThreadComments(userId: userId)
        async let spotlightRaws = activitySpotlight(userId: userId)
        async let replyRaws = activityReplies(userId: userId)

        await blockedDone
        var raws: [ActivityRaw]
        do {
            // These used to swallow their errors, so an unreachable server produced an
            // empty array indistinguishable from a genuinely quiet account, and the view said
            // "No activity yet". Surfaced instead, so the view can offer a retry.
            raws = try await ownPostRaws
            raws += try await followRaws
            raws += try await taggedRaws
            raws += try await taggedReactionRaws
            raws += try await commentLikeRaws
            raws += try await rollCommentRaws
            raws += try await rollReactionRaws
            raws += try await mentionRaws
            raws += try await postThreadRaws
            raws += try await rollThreadRaws
            // Not a throwing source: a Spotlight read that fails leaves the rest of Activity
            // standing rather than turning the whole screen into an error.
            raws += await spotlightRaws
            // Not throwing either: a database without threads yet answers this with an error,
            // and that must not take the rest of Activity down with it.
            raws += await replyRaws
            guard AccountEpoch.isCurrent(epoch) else { return [] }
            activityError = nil
        } catch {
            guard AccountEpoch.isCurrent(epoch) else { return [] }
            // Same cancellation carve-out as `loadMoreFeed`: a superseded load is not a failure,
            // say nothing rather than show whoever's looking a Swift error description.
            guard let message = UserFacingError.messageIfNotCancelled(for: error) else { return [] }
            Self.log.error("fetchActivity failed: \(String(describing: error), privacy: .public)")
            activityError = message
            return []
        }

        // A thread-comment raw whose comment is already represented as a `.mentioned` row is
        // dropped, the mention row wins; see `shouldIncludeThreadComment`.
        let mentionedCommentIds = Set(raws.compactMap { raw -> UUID? in
            guard case .mentioned = raw.kind else { return nil }
            return raw.commentId
        })
        raws.removeAll { raw in
            switch raw.kind {
            case .threadComment, .rollPhotoThreadComment:
                guard let commentId = raw.commentId, let actorId = raw.actorId else { return false }
                return !Self.shouldIncludeThreadComment(
                    authorId: actorId, viewerId: userId, commentId: commentId,
                    mentionedCommentIds: mentionedCommentIds)
            default:
                return false
            }
        }

        let repliedCommentIds = Set(raws.compactMap { raw -> UUID? in
            guard case .replied = raw.kind else { return nil }
            return raw.commentId
        })
        raws.removeAll { raw in Self.shouldGiveWayToReply(raw.kind, commentId: raw.commentId, repliedCommentIds: repliedCommentIds) }

        raws.removeAll { raw in raw.actorId.map { blockedIds.contains($0) } ?? false }
        let profiles = await fetchProfiles(ids: Array(Set(raws.compactMap(\.actorId))))

        // Batch-fetch the post each row is about (nil for .follow and for any roll-photo raw) and
        // its author, so a row can show a thumbnail and navigate straight to the post with no
        // per-row query.
        let posts = await fetchPosts(ids: Array(Set(raws.compactMap(\.postId))))
        let postAuthors = await fetchProfiles(ids: Array(Set(posts.values.map(\.userId))))

        return raws
            .compactMap { raw -> ActivityItem? in
                // A row with an actor needs that actor's profile; an actor-less row stands alone.
                let actor: UserProfile?
                if let actorId = raw.actorId {
                    guard let found = profiles[actorId] else { return nil }
                    actor = found
                } else {
                    actor = nil
                }
                let post = raw.postId.flatMap { posts[$0] }
                return ActivityItem(kind: raw.kind, actor: actor, date: raw.date, postId: raw.postId,
                                     post: post, postAuthor: post.flatMap { postAuthors[$0.userId] },
                                     rollId: raw.rollId, rollPhotoId: raw.rollPhotoId,
                                     rollPhotoDisplayPath: raw.rollPhotoDisplayPath)
            }
            .sorted { $0.date > $1.date }
    }

    /// Your frames chosen for Spotlight: one actor-less row per published week, dated at the
    /// publish instant. Sourced from `spotlight_frames(own id)`, the same read as your shelf, so
    /// a frame you took out (or deleted) leaves Activity with it.
    private func activitySpotlight(userId: UUID) async -> [ActivityRaw] {
        guard let weeks = await fetchSpotlightWeeks(userId: userId, before: nil, limit: 12) else { return [] }
        return SpotlightActivity.ownFrames(in: weeks, ownId: userId).map { row in
            ActivityRaw(kind: .spotlight(weekKey: row.week.weekKey), actorId: nil,
                        date: row.week.publishedAt, postId: row.frame.postId)
        }
    }

    /// Reactions + comments on the caller's own posts. The two pulls both key off the same post
    /// id set, so they run concurrently once that set is known.
    private func activityOnOwnPosts(userId: UUID) async throws -> [ActivityRaw] {
        let postIds = (await fetchUserPosts(userId: userId) ?? []).map(\.id.uuidString)
        guard !postIds.isEmpty else { return [] }

        async let reactions: [ActivityRaw] = {
            struct R: Decodable { let user_id: UUID; let emoji: String; let created_at: Date; let post_id: UUID }
            let rs: [R] = try await QueryBatch.inChunks(postIds) { chunk in
                try await supabase.from("post_reactions")
                    .select("user_id,emoji,created_at,post_id")
                    .in("post_id", values: chunk)
                    .neq("user_id", value: userId.uuidString)
                    .order("created_at", ascending: false).limit(40).execute().value
            }
            // Each CHUNK's own `.limit(40)` only bounds that chunk: with more than one chunk of
            // post ids, the merge above can hold up to 40 per chunk, not 40 overall. Re-sort and
            // re-trim after the merge, same as the posts-pill call site (`peekFeed`) does.
            let newest = rs.sorted { $0.created_at > $1.created_at }.prefix(40)
            return newest.map { ActivityRaw(kind: .like($0.emoji), actorId: $0.user_id, date: $0.created_at, postId: $0.post_id) }
        }()

        async let comments: [ActivityRaw] = {
            struct C: Decodable { let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let post_id: UUID }
            let cs: [C] = try await QueryBatch.inChunks(postIds) { chunk in
                try await supabase.from("post_comments")
                    .select("id,user_id,body,created_at,post_id")
                    .in("post_id", values: chunk)
                    .neq("user_id", value: userId.uuidString)
                    .order("created_at", ascending: false).limit(40).execute().value
            }
            let newest = cs.sorted { $0.created_at > $1.created_at }.prefix(40)
            return newest.map { ActivityRaw(kind: .comment($0.body), actorId: $0.user_id, date: $0.created_at, postId: $0.post_id,
                                            commentId: $0.id) }
        }()

        return try await reactions + comments
    }

    private func activityFollows(userId: UUID) async throws -> [ActivityRaw] {
        struct F: Decodable { let follower_id: UUID; let created_at: Date }
        let fs: [F] = try await supabase.from("follows")
            .select("follower_id,created_at")
            .eq("following_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        return fs.map { ActivityRaw(kind: .follow, actorId: $0.follower_id, date: $0.created_at, postId: nil) }
    }

    /// Photos you were tagged in, the actor is the post's author.
    private func activityTagged(userId: UUID) async throws -> [ActivityRaw] {
        struct T: Decodable {
            let post_id: UUID; let created_at: Date; let posts: P?
            struct P: Decodable { let user_id: UUID }
        }
        let ts: [T] = try await supabase.from("post_tags")
            .select("post_id,created_at,posts(user_id)")
            .eq("tagged_user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        return ts.compactMap { t in
            guard let author = t.posts?.user_id, author != userId else { return nil }
            return ActivityRaw(kind: .tagged, actorId: author, date: t.created_at, postId: t.post_id)
        }
    }

    /// Reactions on posts you're TAGGED in, distinct from `activityOnOwnPosts` (reactions on
    /// posts you OWN). Added because `send-social-push` sends "N people reacted to a photo
    /// you're in" for exactly this event, and until this existed the app had nothing to show
    /// for that push: `activityOnOwnPosts` only looks at your own `postIds`, `activityTagged`
    /// only reports the tag itself, never a later reaction on it. Opening Activity from that
    /// push showed nothing, which reads as more broken than showing nothing at all.
    ///
    /// One query for every reaction on every post you're tagged in (regardless of who owns
    /// it), then `shouldIncludeTaggedPostReaction` throws out the two cases that don't belong
    /// here: the post is one you own (`activityOnOwnPosts` already has that row, a second one
    /// here would double it) and the reaction is your own (reacting to a photo you're in isn't
    /// activity about you). `.neq` on the query does the same for your own reactions already,
    /// this is the same rule kept as a plain, testable function rather than only living inside
    /// a query filter no test can exercise.
    private func activityReactionsOnTaggedPosts(userId: UUID) async throws -> [ActivityRaw] {
        struct T: Decodable {
            let post_id: UUID; let posts: P?
            struct P: Decodable { let user_id: UUID }
        }
        let tags: [T] = try await supabase.from("post_tags")
            .select("post_id,posts(user_id)")
            .eq("tagged_user_id", value: userId.uuidString)
            .execute().value
        let owners = Dictionary(uniqueKeysWithValues: tags.compactMap { t -> (UUID, UUID)? in
            guard let owner = t.posts?.user_id else { return nil }
            return (t.post_id, owner)
        })
        let postIds = owners.keys.map(\.uuidString)
        guard !postIds.isEmpty else { return [] }

        struct R: Decodable { let user_id: UUID; let emoji: String; let created_at: Date; let post_id: UUID }
        let rs: [R] = try await QueryBatch.inChunks(postIds) { chunk in
            try await supabase.from("post_reactions")
                .select("user_id,emoji,created_at,post_id")
                .in("post_id", values: chunk)
                .neq("user_id", value: userId.uuidString)
                .order("created_at", ascending: false).limit(40).execute().value
        }
        // Same re-trim as `activityOnOwnPosts`: a chunk's own `.limit(40)` only bounds that
        // chunk, not the merged whole.
        let newest = rs.sorted { $0.created_at > $1.created_at }.prefix(40)

        return newest.compactMap { r in
            guard let owner = owners[r.post_id],
                  Self.shouldIncludeTaggedPostReaction(
                      postOwnerId: owner, reactorId: r.user_id, viewerId: userId)
            else { return nil }
            return ActivityRaw(kind: .likeTagged(r.emoji), actorId: r.user_id, date: r.created_at,
                                postId: r.post_id)
        }
    }

    /// The pure exclusion rule behind `activityReactionsOnTaggedPosts`. `nonisolated static`,
    /// same reasoning as `PhotoService.shouldAttemptEmojiBackfill`: the network round trips stay
    /// inline above, this is only the gate in front of them, kept pure so it's testable without a
    /// live account.
    nonisolated static func shouldIncludeTaggedPostReaction(
        postOwnerId: UUID, reactorId: UUID, viewerId: UUID
    ) -> Bool {
        guard postOwnerId != viewerId else { return false }   // covered by activityOnOwnPosts
        return reactorId != viewerId                          // not your own reaction
    }

    /// Likes on comments YOU wrote. First the caller's own comment ids, then any `comment_likes`
    /// row against that set from someone else, matching `send-social-push`'s "your comment got
    /// liked" event so opening Activity from that push has a row to show, same reasoning as
    /// `activityReactionsOnTaggedPosts` above.
    ///
    /// `comment_likes.id` and `.push_sent` exist only for the service-role push function and are
    /// never selected here.
    private func activityCommentLikes(userId: UUID) async throws -> [ActivityRaw] {
        struct Own: Decodable { let id: UUID }
        let owned: [Own] = try await QueryBatch.allPages { from, to in
            try await supabase.from("post_comments")
                .select("id")
                .eq("user_id", value: userId.uuidString)
                .order("id", ascending: true)
                .range(from: from, to: to)
                .execute().value
        }
        let commentIds = owned.map(\.id.uuidString)
        guard !commentIds.isEmpty else { return [] }

        struct L: Decodable {
            let user_id: UUID
            // Nullable: defaults to NOW() but historical rows can carry a genuine NULL.
            let created_at: Date?
            let post_comments: C?
            struct C: Decodable { let user_id: UUID; let body: String; let post_id: UUID }
        }
        let ls: [L] = try await QueryBatch.inChunks(commentIds) { chunk in
            try await supabase.from("comment_likes")
                .select("user_id,created_at,post_comments(user_id,body,post_id)")
                .in("comment_id", values: chunk)
                .neq("user_id", value: userId.uuidString)
                .order("created_at", ascending: false).limit(40).execute().value
        }
        // Same re-trim as `activityOnOwnPosts`/`activityReactionsOnTaggedPosts`. A missing
        // `created_at` sorts as though it were the oldest possible row, matching the "no
        // fabricated date" rule the `guard` below already applies when it drops such a row.
        let newest = ls.sorted { ($0.created_at ?? .distantPast) > ($1.created_at ?? .distantPast) }.prefix(40)

        return newest.compactMap { like in
            // No embedded comment (deleted between the two queries) or no created_at (can't be
            // placed in the feed's newest-first order, and no fabricated date is more honest than
            // a wrong one) drops the row rather than guessing.
            guard let comment = like.post_comments, let date = like.created_at,
                  Self.shouldIncludeCommentLike(likerId: like.user_id, viewerId: userId)
            else { return nil }
            return ActivityRaw(kind: .commentLiked(comment.body), actorId: like.user_id, date: date,
                                postId: comment.post_id)
        }
    }

    /// The pure exclusion rule behind `activityCommentLikes`: a like on your own comment, by
    /// yourself, isn't activity about you. `.neq` on the query already enforces this same rule
    /// server-side; kept here too as a plain, testable function, same reasoning as
    /// `shouldIncludeTaggedPostReaction` above.
    nonisolated static func shouldIncludeCommentLike(likerId: UUID, viewerId: UUID) -> Bool {
        likerId != viewerId
    }

    /// The pure exclusion rule behind both `activityMentionsInPostComments` and
    /// `activityMentionsInPhotoComments`: a mention inside a comment on something YOU own is
    /// dropped, because that comment already has its own row (`.comment` or `.rollPhotoComment`)
    /// and showing it a second time as `.mentioned` would double the same event rather than
    /// report a second one. `ownerId` is nil when the embedded post/photo failed to resolve
    /// (deleted between the two queries, or a select that came back empty), which is treated the
    /// same as "not yours": there's nothing to be a duplicate of, so the mention still stands.
    nonisolated static func shouldIncludeMention(ownerId: UUID?, viewerId: UUID) -> Bool {
        ownerId != viewerId
    }

    /// Comments on a roll photo YOU OWN, from someone else. The roll-photo analog of
    /// `activityOnOwnPosts`'s comment half: `send-social-push`'s roll-photo-comment block notifies
    /// the photo's owner the same way a post's owner is notified, but until this existed, opening
    /// Activity from that push showed nothing (the owner report that this whole gap was found
    /// from: a friend @mentioned in a roll-photo comment got the push and nothing in Activity;
    /// this is the sibling gap the same comparison turned up, the plain "you got commented on"
    /// case with no mention involved at all).
    ///
    /// `photos!inner(user_id, roll_id, thumb_path, storage_path)` filters server-side to photos
    /// you own the same way `tagRecency`'s `posts!inner(user_id)` does; see its comment for the
    /// precedent. Bounded the same way every other Activity source here is, `.limit(40)` on the
    /// newest rows, not a full scan.
    private func activityRollPhotoComments(userId: UUID) async throws -> [ActivityRaw] {
        struct RC: Decodable {
            let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let photo_id: UUID
            let photos: Meta?
            struct Meta: Decodable { let roll_id: UUID?; let thumb_path: String?; let storage_path: String }
        }
        let rows: [RC] = try await supabase.from("photo_comments")
            .select("id, user_id, body, created_at, photo_id, photos!inner(user_id, roll_id, thumb_path, storage_path)")
            .eq("photos.user_id", value: userId.uuidString)
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        return rows.compactMap { r in
            guard let meta = r.photos else { return nil }
            return ActivityRaw(kind: .rollPhotoComment(r.body), actorId: r.user_id, date: r.created_at,
                                postId: nil, rollId: meta.roll_id, rollPhotoId: r.photo_id,
                                rollPhotoDisplayPath: meta.thumb_path ?? meta.storage_path, commentId: r.id)
        }
    }

    /// Reactions on a roll photo YOU OWN, from someone else. The roll-photo analog of
    /// `activityOnOwnPosts`'s reaction half, matching `send-social-push`'s roll-photo-reactions
    /// push (the reveal's pull-back loop), which had no Activity row at all before this.
    private func activityRollPhotoReactions(userId: UUID) async throws -> [ActivityRaw] {
        struct RR: Decodable {
            let user_id: UUID; let emoji: String; let created_at: Date; let photo_id: UUID
            let photos: Meta?
            struct Meta: Decodable { let roll_id: UUID?; let thumb_path: String?; let storage_path: String }
        }
        let rows: [RR] = try await supabase.from("photo_reactions")
            .select("user_id, emoji, created_at, photo_id, photos!inner(user_id, roll_id, thumb_path, storage_path)")
            .eq("photos.user_id", value: userId.uuidString)
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        return rows.compactMap { r in
            guard let meta = r.photos else { return nil }
            return ActivityRaw(kind: .rollPhotoReaction(r.emoji), actorId: r.user_id, date: r.created_at,
                                postId: nil, rollId: meta.roll_id, rollPhotoId: r.photo_id,
                                rollPhotoDisplayPath: meta.thumb_path ?? meta.storage_path)
        }
    }

    /// @mentions of you, in a comment on a post OR a roll photo, yours or not. This is the fix for
    /// the reported gap: a friend @mentioned in a comment on a shared roll's photo got the push
    /// (`send-social-push`'s photo_comments mention scan) but nothing appeared in their own
    /// Activity, because nothing here ever looked at `photo_comments` for a mention, only
    /// `post_comments` was ever scanned, and even there, only via `activityOnOwnPosts`'s "comments
    /// on posts you own" query, which never checked the comment's TEXT at all. A mention in a
    /// comment on a post that isn't yours had exactly the same gap and is fixed here too, for the
    /// same underlying reason and with the same shape.
    ///
    /// Prefiltered server-side with `.ilike` (needs an index-free substring scan, so this is
    /// bounded the same way every other query here is, `.limit(40)` on the newest matches, never
    /// the whole table), then re-checked with `mentionedUsernames(in:)`, the exact same
    /// word-boundary parser the composer and comment rendering use, before a candidate is trusted:
    /// `.ilike("%@bob%")` also matches "@bobby", a parser check is the only way to know for sure.
    ///
    /// Comments on something you OWN are excluded (`shouldIncludeMention` above): that comment
    /// already has its own row (`.comment` from `activityOnOwnPosts`, `.rollPhotoComment` above),
    /// and showing the SAME comment twice, once generic and once as a mention, would read as two
    /// events instead of one.
    private func activityMentions(userId: UUID) async throws -> [ActivityRaw] {
        guard let username = await fetchProfile(id: userId)?.username, !username.isEmpty else { return [] }
        async let inPosts = activityMentionsInPostComments(userId: userId, username: username)
        async let inPhotos = activityMentionsInPhotoComments(userId: userId, username: username)
        return try await inPosts + (try await inPhotos)
    }

    private func activityMentionsInPostComments(userId: UUID, username: String) async throws -> [ActivityRaw] {
        struct C: Decodable {
            let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let post_id: UUID
            let posts: Meta?
            struct Meta: Decodable { let user_id: UUID }
        }
        let rows: [C] = try await supabase.from("post_comments")
            .select("id, user_id, body, created_at, post_id, posts(user_id)")
            .ilike("body", value: "%@\(username)%")
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        let me = username.lowercased()
        return rows.compactMap { r in
            guard mentionedUsernames(in: r.body).contains(me),
                  Self.shouldIncludeMention(ownerId: r.posts?.user_id, viewerId: userId)
            else { return nil }
            return ActivityRaw(kind: .mentioned(r.body), actorId: r.user_id, date: r.created_at, postId: r.post_id,
                                commentId: r.id)
        }
    }

    private func activityMentionsInPhotoComments(userId: UUID, username: String) async throws -> [ActivityRaw] {
        struct PC: Decodable {
            let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let photo_id: UUID
            let photos: Meta?
            struct Meta: Decodable { let user_id: UUID; let roll_id: UUID?; let thumb_path: String?; let storage_path: String }
        }
        let rows: [PC] = try await supabase.from("photo_comments")
            .select("id, user_id, body, created_at, photo_id, photos(user_id, roll_id, thumb_path, storage_path)")
            .ilike("body", value: "%@\(username)%")
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        let me = username.lowercased()
        return rows.compactMap { r in
            guard let meta = r.photos, mentionedUsernames(in: r.body).contains(me),
                  Self.shouldIncludeMention(ownerId: meta.user_id, viewerId: userId)
            else { return nil }
            return ActivityRaw(kind: .mentioned(r.body), actorId: r.user_id, date: r.created_at, postId: nil,
                                rollId: meta.roll_id, rollPhotoId: r.photo_id,
                                rollPhotoDisplayPath: meta.thumb_path ?? meta.storage_path, commentId: r.id)
        }
    }

    /// The pure dedup rule for replies: any other row about a comment that is also a reply to
    /// you (`.comment`, `.mentioned`, `.threadComment` and the roll analogs) is dropped, and the
    /// `.replied` row stands for it. Same "don't double the same event" reasoning as
    /// `shouldIncludeMention`.
    nonisolated static func shouldGiveWayToReply(
        _ kind: ActivityItem.Kind, commentId: UUID?, repliedCommentIds: Set<UUID>
    ) -> Bool {
        if case .replied = kind { return false }
        guard let commentId else { return false }
        return repliedCommentIds.contains(commentId)
    }

    /// Replies to your comments, on a post or a roll photo, from someone else: the Activity side
    /// of `send-social-push`'s "{name} replied to your comment". Bounded like every other source,
    /// by your 40 most recent comments and the 40 newest replies to them. A reply's `parent_id`
    /// is always a top-level comment, so only your top-level comments can be answered this way;
    /// an answer to one of your replies reaches you as a mention, the way its push does.
    ///
    /// Never throws: before the threads migration there is no `parent_id` to filter on, and the
    /// read errors. That costs this row kind, not the screen.
    private func activityReplies(userId: UUID) async -> [ActivityRaw] {
        async let onPosts = try? activityRepliesOnPosts(userId: userId)
        async let onPhotos = try? activityRepliesOnPhotos(userId: userId)
        return (await onPosts ?? []) + (await onPhotos ?? [])
    }

    private func activityRepliesOnPosts(userId: UUID) async throws -> [ActivityRaw] {
        struct Mine: Decodable { let id: UUID }
        let mine: [Mine] = try await supabase.from("post_comments").select("id")
            .eq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        guard !mine.isEmpty else { return [] }
        struct R: Decodable { let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let post_id: UUID }
        let rows: [R] = try await supabase.from("post_comments")
            .select("id, user_id, body, created_at, post_id")
            .in("parent_id", values: mine.map(\.id.uuidString))
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        return rows.map {
            ActivityRaw(kind: .replied($0.body), actorId: $0.user_id, date: $0.created_at, postId: $0.post_id,
                        commentId: $0.id)
        }
    }

    private func activityRepliesOnPhotos(userId: UUID) async throws -> [ActivityRaw] {
        struct Mine: Decodable { let id: UUID }
        let mine: [Mine] = try await supabase.from("photo_comments").select("id")
            .eq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        guard !mine.isEmpty else { return [] }
        struct R: Decodable {
            let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let photo_id: UUID
            let photos: Meta?
            struct Meta: Decodable { let roll_id: UUID?; let thumb_path: String?; let storage_path: String }
        }
        let rows: [R] = try await supabase.from("photo_comments")
            .select("id, user_id, body, created_at, photo_id, photos(roll_id, thumb_path, storage_path)")
            .in("parent_id", values: mine.map(\.id.uuidString))
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value
        return rows.compactMap { r in
            guard let meta = r.photos else { return nil }
            return ActivityRaw(kind: .replied(r.body), actorId: r.user_id, date: r.created_at, postId: nil,
                               rollId: meta.roll_id, rollPhotoId: r.photo_id,
                               rollPhotoDisplayPath: meta.thumb_path ?? meta.storage_path, commentId: r.id)
        }
    }

    /// The pure dedup rule behind `activityPostThreadComments` / `activityRollPhotoThreadComments`.
    /// Two checks in one, both already answered elsewhere but kept together here so they're one
    /// tested decision rather than a filter no test can exercise:
    ///   - the comment's author is never the viewer (their own comment is not activity about them,
    ///     also already enforced server-side by `.neq` on the query);
    ///   - the comment isn't already represented as a `.mentioned` row. `send-social-push` can
    ///     reach the exact same comment through both "you have a thread here" and "you were
    ///     mentioned in it"; the mention row already exists and wins, so the same comment must not
    ///     also grow a thread row, the same "don't double the same event" reasoning as
    ///     `shouldIncludeMention` above.
    nonisolated static func shouldIncludeThreadComment(
        authorId: UUID, viewerId: UUID, commentId: UUID, mentionedCommentIds: Set<UUID>
    ) -> Bool {
        guard authorId != viewerId else { return false }
        return !mentionedCommentIds.contains(commentId)
    }

    /// Comments on a POST you commented on but do not own, from someone else, newer than your own
    /// first comment there. The last push-only gap on posts: `send-social-push`'s thread
    /// participant push ("{name} also commented") notifies everyone already in a post's comment
    /// thread when someone new comments, but until this existed the only Activity row for a
    /// comment was `.comment`, and that only reaches the POST'S OWNER (`activityOnOwnPosts` only
    /// looks at posts you own). A fellow commenter who isn't the owner got the push and nothing
    /// here to show for it.
    ///
    /// Bounded the same way every other source here is: the caller's own comments, `.limit(40)`
    /// newest, decide which posts are in scope at all (never a scan of every post you've ever
    /// touched), and the "newer than your first comment" boundary comes from that same bounded
    /// set, so it can only be as complete as the 40 most recent posts you've commented on, exactly
    /// the same trade every other Activity source here already makes.
    private func activityPostThreadComments(userId: UUID) async throws -> [ActivityRaw] {
        struct Own: Decodable {
            let post_id: UUID; let created_at: Date; let posts: P?
            struct P: Decodable { let user_id: UUID }
        }
        let owned: [Own] = try await supabase.from("post_comments")
            .select("post_id, created_at, posts(user_id)")
            .eq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value

        // Posts commented on but not owned, each mapped to the EARLIEST of your own comments on
        // it (within the bounded set above): only a comment after that boundary is "also
        // commented", one that landed before you ever joined the thread is not.
        var firstCommentDate: [UUID: Date] = [:]
        for row in owned {
            guard let author = row.posts?.user_id, author != userId else { continue }
            firstCommentDate[row.post_id] = min(firstCommentDate[row.post_id] ?? row.created_at, row.created_at)
        }
        guard !firstCommentDate.isEmpty else { return [] }
        let postIds = firstCommentDate.keys.map(\.uuidString)

        struct C: Decodable { let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let post_id: UUID }
        let rows: [C] = try await supabase.from("post_comments")
            .select("id, user_id, body, created_at, post_id")
            .in("post_id", values: postIds)
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value

        return rows.compactMap { r in
            guard let firstDate = firstCommentDate[r.post_id], r.created_at > firstDate else { return nil }
            return ActivityRaw(kind: .threadComment(r.body), actorId: r.user_id, date: r.created_at,
                                postId: r.post_id, commentId: r.id)
        }
    }

    /// The roll-photo analog of `activityPostThreadComments`: comments on a roll PHOTO you
    /// commented on but do not own, from someone else, newer than your own first comment on that
    /// photo. Matches `send-social-push`'s roll-photo thread push ("{name} commented" when one
    /// other person commented, "N new comments" when several), the same gap on the roll side that
    /// `activityPostThreadComments` closes on posts.
    private func activityRollPhotoThreadComments(userId: UUID) async throws -> [ActivityRaw] {
        struct Own: Decodable {
            let photo_id: UUID; let created_at: Date; let photos: P?
            struct P: Decodable { let user_id: UUID }
        }
        let owned: [Own] = try await supabase.from("photo_comments")
            .select("photo_id, created_at, photos(user_id)")
            .eq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value

        var firstCommentDate: [UUID: Date] = [:]
        for row in owned {
            guard let owner = row.photos?.user_id, owner != userId else { continue }
            firstCommentDate[row.photo_id] = min(firstCommentDate[row.photo_id] ?? row.created_at, row.created_at)
        }
        guard !firstCommentDate.isEmpty else { return [] }
        let photoIds = firstCommentDate.keys.map(\.uuidString)

        struct C: Decodable {
            let id: UUID; let user_id: UUID; let body: String; let created_at: Date; let photo_id: UUID
            let photos: Meta?
            struct Meta: Decodable { let roll_id: UUID?; let thumb_path: String?; let storage_path: String }
        }
        let rows: [C] = try await supabase.from("photo_comments")
            .select("id, user_id, body, created_at, photo_id, photos(roll_id, thumb_path, storage_path)")
            .in("photo_id", values: photoIds)
            .neq("user_id", value: userId.uuidString)
            .order("created_at", ascending: false).limit(40).execute().value

        return rows.compactMap { r in
            guard let firstDate = firstCommentDate[r.photo_id], r.created_at > firstDate, let meta = r.photos
            else { return nil }
            return ActivityRaw(kind: .rollPhotoThreadComment(r.body), actorId: r.user_id, date: r.created_at,
                                postId: nil, rollId: meta.roll_id, rollPhotoId: r.photo_id,
                                rollPhotoDisplayPath: meta.thumb_path ?? meta.storage_path, commentId: r.id)
        }
    }

    #if DEBUG
    /// DEBUG-only: publishes several of the signed-in user's photos to their page and adds
    /// reactions + a comment, so the whole feed / post-detail / reaction / comment pipeline
    /// can be eyeballed in the simulator on real data. (Cross-user *follows* still require a
    /// second real account, public.users FKs auth.users, so fake followable users can't be
    /// created client-side.)
    var isSeeding = false

    func seedFeedDemo(userId: UUID, photoService: PhotoService) async {
        isSeeding = true
        defer { isSeeding = false }

        // Make sure there are some photos to publish.
        try? await photoService.fetchPersonalPhotos(userId: userId)
        if photoService.loadedPhotos.isEmpty {
            await photoService.seedDemoPhotos(userId: userId)
        }

        let captions = [
            "golden hour on the roof 🌅", "downtown, 35mm", "she said cheese",
            "sunday morning", "keepers only", "roll #3"
        ]
        for (i, photo) in photoService.loadedPhotos.prefix(6).enumerated() {
            if await hasPosted(photoId: photo.id, userId: userId) { continue }
            try? await createPost(photo: photo, caption: captions[i % captions.count], userId: userId)
        }

        // Populate reactions + a comment on the newest post so those UIs show data.
        let mine = await fetchUserPosts(userId: userId) ?? []
        if let newest = mine.first {
            for emoji in ["❤️", "🔥", "😍"] {
                await addReaction(postId: newest.id, emoji: emoji, userId: userId)
            }
            _ = await addComment(postId: newest.id, body: "this one's my favorite 🔥", userId: userId)
        }

        await loadFeed(currentUserId: userId)
    }
    #endif
}

/// What `updatePostCaption` came to. `saved` maps onto the tri-state the pure rules below take:
/// a refusal is a failure as far as the caption on screen goes (the server kept the old one).
enum CaptionSaveOutcome: Equatable {
    case saved
    case failed
    /// Cancelled rather than failed: nothing to tell anyone.
    case cancelled
    /// The frame is up for Spotlight this week, or chosen: the server refused the change.
    case refusedInSpotlight

    var saved: Bool? {
        switch self {
        case .saved: return true
        case .failed, .refusedInSpotlight: return false
        case .cancelled: return nil
        }
    }
}

/// What a post's caption should read after an edit attempt, given `updatePostCaption`'s
/// tri-state result: `true` on success, `false` on a genuine failure, `nil` on cancellation.
///
/// Pulled out as a free, pure function rather than inlined in each screen that presents
/// `EditCaptionSheet`, so "a failed save keeps showing what the server still holds, never the
/// attempted text" is one decision, tested once, instead of trusted twice.
func resolvedCaption(afterSaving saved: Bool?, attempted: String?, previous: String?) -> String? {
    saved == true ? attempted : previous
}

/// Whether a post should now be treated as gone, given `deletePost`'s tri-state result: `true`
/// on success, `false` on a genuine failure, `nil` on cancellation.
///
/// Mirrors `resolvedCaption`: only a confirmed success may change what's on screen. A screen
/// showing a single post uses this to decide whether to dismiss; a screen showing the post
/// inside a list already leaves it in place either way, since only a `true` result ever removes
/// it from `FeedService.feed`, so this is the same call in the same shape either way.
func shouldTreatAsDeleted(afterDeleting saved: Bool?) -> Bool { saved == true }

/// Whether a "tags didn't save" warning should show, given `createPost`'s tri-state tag-save
/// result: `true` once the tags are confirmed saved (or there were none to attach), `false` on a
/// genuine tag-insert failure, `nil` when it was cancelled rather than failed. Only a genuine
/// failure is something to fix; a success (with or without tags) or a cancellation both mean
/// there's nothing wrong to tell anyone about.
func shouldWarnThatTagsDidNotSave(_ tagsSaved: Bool?) -> Bool { tagsSaved == false }

/// What `FeedService.createPost` hands back: the row as written, and whether the tags saved
/// (see `createPost` for the three values).
struct CreatedPost {
    let post: Post
    let tagsSaved: Bool?
}

/// The pure half of `FeedService.loadOwnPosts`: which photos to ask about, and what the
/// answer does to `ownPostsByPhotoId`.
enum OwnPostLookup {
    /// The photos still to ask about, in order and without repeats: none already asked, none
    /// with a lookup on the wire.
    static func toAsk(_ photoIds: [UUID], asked: Set<UUID>, inFlight: Set<UUID>) -> [UUID] {
        var seen = asked.union(inFlight)
        return photoIds.filter { seen.insert($0).inserted }
    }

    /// Every photo asked about takes the viewer's own post the answer holds for it, or loses
    /// the one it had (deleted on another phone). Photos not asked about keep theirs, and a
    /// row that is not the viewer's changes nothing. Two posts of one photo keep the newest.
    static func merged(_ cache: [UUID: Post], answer: [Post], asked: [UUID], userId: UUID) -> [UUID: Post] {
        let askedIds = Set(asked)
        var out = cache
        for id in askedIds { out.removeValue(forKey: id) }
        for post in answer where post.userId == userId && askedIds.contains(post.photoId) {
            if let held = out[post.photoId], held.createdAt >= post.createdAt { continue }
            out[post.photoId] = post
        }
        return out
    }
}

/// The Activity "New" watermark, per account. It lived under one global key, so a second
/// account on the same phone inherited the first account's cutoff (audit 2026-09-24, finding 8).
/// Every read and write goes through here so the three call sites cannot drift.
///
/// Migration: the first read for an account with no per-account value adopts the old global
/// value and stores it under the account's own key, so an existing install does not see every
/// past activity flagged "new" after updating. The global key is then removed, so only the
/// first account read on this install inherits it; any other account starts at 0.
enum ActivitySeenMark {
    static var store: UserDefaults = .standard
    static let legacyKey = "lastActivitySeen"

    static func key(userId: UUID) -> String { "\(legacyKey).\(userId.uuidString)" }

    /// Seconds since 1970, or 0 when this account has never opened Activity.
    static func value(userId: UUID?) -> Double {
        guard let userId else { return 0 }
        let perAccount = key(userId: userId)
        if store.object(forKey: perAccount) != nil { return store.double(forKey: perAccount) }
        let legacy = store.double(forKey: legacyKey)
        store.set(legacy, forKey: perAccount)
        store.removeObject(forKey: legacyKey)
        return legacy
    }

    static func set(_ seconds: Double, userId: UUID?) {
        guard let userId else { return }
        store.set(seconds, forKey: key(userId: userId))
    }
}

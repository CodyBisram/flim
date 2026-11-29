import Foundation
import Observation

/// The two quiet dots on the tab bar (2026-09-19): Feed when there is something unread in the
/// feed or in Activity, Rolls when a roll you are in has developed and its reveal has not been
/// watched. A dot, never a number: the count lives on the screen itself, and a number on a tab
/// is a score. Refreshed once per launch, on every foreground, and by the screens as they
/// consume the state (the last new card in the feed seen, a reveal completing).
///
/// Why it exists: before this, no surface outside the Feed tab said anything had happened, and
/// 34 of 75 accounts have no push token. The dot is the only "come back" signal those people
/// get (engineering audit, 2026-09-19).
@MainActor
@Observable
final class TabSignals {
    var feedHasUnread = false
    var rollsHaveUnwatched = false

    /// The account generation whose feed has loaded and now keeps the Feed dot itself. Until
    /// then the server's count decides it; after, it no longer may (see `feedDotAfterRefresh`).
    @ObservationIgnored private var feedKeepsDotEpoch: Int?

    /// Whether this account's feed has loaded and keeps the Feed dot itself.
    var feedKeepsDot: Bool { feedKeepsDotEpoch.map(AccountEpoch.isCurrent) ?? false }

    /// Called by the feed each time it sets the dot from what it has loaded.
    func feedTookOverDot() { feedKeepsDotEpoch = AccountEpoch.current }

    /// Pure, so the rule is testable: an unseen post or unread activity lights the feed.
    nonisolated static func feedDot(unseen: Bool, unreadActivity: Int) -> Bool {
        unseen || unreadActivity > 0
    }

    /// Pure: the dot after a refresh whose page-one read may have failed (`nil`). A failure
    /// leaves the dot as it was, lit only further by activity: reading `nil` as zero cleared
    /// the dot every time the app came to the foreground offline, while the unseen posts were
    /// still there (audit A-10, 1.6.1).
    ///
    /// Once the feed has loaded (`feedKeepsDot`), this no longer decides: the feed judges what
    /// it has loaded, checks for new posts and activity on every foreground itself, and two
    /// writers racing on every foreground let the later answer win (2026-11-29).
    nonisolated static func feedDotAfterRefresh(unseenShots: Int?, unreadActivity: Int, current: Bool,
                                                feedKeepsDot: Bool = false) -> Bool {
        if feedKeepsDot { return current }
        guard let unseenShots else { return current || unreadActivity > 0 }
        return feedDot(unseen: unseenShots > 0, unreadActivity: unreadActivity)
    }

    /// Pure: how many of the feed's first page (as `FeedService.peekFeed` reads it) are someone
    /// else's shots this phone has not marked, inside the feed's seven days: the same posts and
    /// the same marks the feed's own dot reads once it opens (`FeedUnit.hasUnseen`). `nil` for
    /// an empty page, which is also what a failed read returns, so it never clears a lit dot.
    nonisolated static func unseenOnFirstPage(_ page: [FeedItem], currentUserId: UUID,
                                              isSeen: (UUID) -> Bool, now: Date = .now) -> Int? {
        guard !page.isEmpty else { return nil }
        let horizon = now.addingTimeInterval(-FeedUnit.retentionWindow)
        return page.filter {
            $0.post.userId != currentUserId && $0.post.createdAt >= horizon && !isSeen($0.post.id)
        }.count
    }

    /// Pure: any developed roll whose reveal has not been watched on this device.
    nonisolated static func rollsDot(rolls: [Roll], revealSeen: (UUID) -> Bool, now: Date = .now) -> Bool {
        rolls.contains { $0.isDeveloped(now: now) && !revealSeen($0.id) }
    }

    /// Drops the departing account's dots. Called on every account change: without it, one
    /// account's dots stayed lit under the next until that account's first refresh landed.
    func resetForAccountChange() {
        feedHasUnread = false
        rollsHaveUnwatched = false
        feedKeepsDotEpoch = nil
    }

    func refresh(feed: FeedService, rolls: RollService, userId: UUID, lastActivitySeen: Double) async {
        // Two round trips sit between the read and the write below; a sign-out or an
        // account switch mid-flight must not let a stale answer light the NEW account's dots.
        let epoch = AccountEpoch.current
        async let unread = feed.unreadActivityCount(userId: userId, since: Date(timeIntervalSince1970: lastActivitySeen))
        // Before the feed has loaded (on 1.7 the Feed tab is not built until it is first
        // opened, and FLIM opens on the camera), judge what the feed WILL show: its first page,
        // against this phone's marks. This used to be the server's count of every unseen
        // post in seven days, so one old shot never scrolled to lit the dot on every launch,
        // and the feed, which judges its first page, cleared it a moment after it opened
        // (2026-11-29). The account's marks from other phones land first.
        var shots: Int?
        if !feedKeepsDot {
            await FeedSeenStore.shared.awaitPull()
            let page = await feed.peekFeed(currentUserId: userId, limit: FeedService.pageSize)
            shots = Self.unseenOnFirstPage(page, currentUserId: userId,
                                           isSeen: { FeedSeenStore.shared.isSeen($0) })
        }
        let activity = await unread
        guard AccountEpoch.isCurrent(epoch) else { return }
        feedHasUnread = Self.feedDotAfterRefresh(unseenShots: shots, unreadActivity: activity,
                                                 current: feedHasUnread, feedKeepsDot: feedKeepsDot)
        rollsHaveUnwatched = Self.rollsDot(rolls: rolls.rolls, revealSeen: {
            UserDefaults.standard.bool(forKey: "rollRevealSeen.\($0.uuidString)")
        })
    }
}

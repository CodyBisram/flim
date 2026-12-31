import SwiftUI

/// Three people you know but do not follow, with the reason and a Follow button, for a feed
/// that is thin because you follow almost nobody.
///
/// Fourteen of the fifty people who opened FLIM in the week of 2026-09-10 followed fewer than
/// three accounts, and posts have been readable by followers since the 13th, so their feed is
/// one or two people's days. This is not a strangers rail: it draws from the same signals as
/// Find friends (follows you, in your rolls, invited you, invited by the same person, friends of
/// friends), never from "newest accounts", and it disappears once you follow six people. The
/// rule that decides whether it shows is `shouldShow`, pure and tested.
///
/// Six, not the original three (2026-12-27): of accounts over a month old that had taken a photo,
/// 37 of the 42 with six or more friends had opened FLIM in the last two weeks, against 8 of the
/// 24 with fewer, and everyone who joined that month had one to three. It left just as it was needed.
struct PeopleYouKnowRow: View {
    @Environment(\.flimAccent) private var accent
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed
    /// Opens Find friends, for "See all".
    let onSeeAll: () -> Void

    @State private var people: [(profile: UserProfile, reason: String)] = []
    @State private var loaded = false

    /// The last pick, per account, for this launch. The row sits in the feed's LazyVStack, which
    /// drops its state when it scrolls off and back, and every return reran both reads and
    /// faded the row in again.
    @MainActor private static var picked: [UUID: [(profile: UserProfile, reason: String)]] = [:]

    static let followThreshold = 6
    static let shownCount = 3
    /// How many are fetched for the launch, so following one brings the next person up without
    /// another read: enough to keep three on screen all the way to the threshold.
    static let poolCount = followThreshold - 1 + shownCount

    /// Show only for a thin feed, and only with people who carry a reason.
    static func shouldShow(followingCount: Int, candidates: Int) -> Bool {
        followingCount < followThreshold && candidates > 0
    }

    /// The first `limit` people across the sections that say why, skipping "New on FLIM":
    /// a newcomer with no signal is not someone you know.
    static func pick(_ sections: [FeedService.DiscoverSection], limit: Int = poolCount) -> [(profile: UserProfile, reason: String)] {
        var out: [(profile: UserProfile, reason: String)] = []
        for section in sections where section.title != DiscoverRanking.newOnFlimTitle {
            for profile in section.profiles where !out.contains(where: { $0.profile.id == profile.id }) {
                out.append((profile, section.title))
                if out.count == limit { return out }
            }
        }
        return out
    }

    /// The next `shownCount` of the pool, minus anyone the viewer has since followed, including
    /// from this row's own Follow button: the per-launch `picked` cache is not invalidated by a
    /// follow, so without this a just-followed person stayed listed until the next cold launch.
    /// Anyone blocked since goes the same way: a block does not empty the cache either.
    static func shown(_ pool: [(profile: UserProfile, reason: String)], blocked: Set<UUID> = [],
                      isFollowing: (UUID) -> Bool) -> [(profile: UserProfile, reason: String)] {
        Array(pool.filter { !isFollowing($0.profile.id) && !blocked.contains($0.profile.id) }.prefix(shownCount))
    }

    /// Whether a load is kept for the rest of the launch. An empty one counts only when the
    /// server answered: kept after a failed read, it hid the row until the app was relaunched.
    static func shouldKeep(candidates: Int, serverAnswered: Bool) -> Bool {
        candidates > 0 || serverAnswered
    }

    private var visiblePeople: [(profile: UserProfile, reason: String)] {
        Self.shown(people, blocked: feed.blockedIds) { feed.isFollowing($0) }
    }

    private var visible: Bool {
        Self.shouldShow(followingCount: feed.followingIds.count, candidates: visiblePeople.count)
    }

    var body: some View {
        Group {
            if loaded, visible {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("People you know")
                            .flimFont(13, weight: .semibold, relativeTo: .footnote)
                            .foregroundStyle(FlimTheme.textSecondary)
                        Spacer()
                        Button("See all", action: onSeeAll)
                            .flimFont(13, relativeTo: .footnote)
                            .foregroundStyle(FlimTheme.ink(accent))
                            .frame(minHeight: 44)
                    }
                    ForEach(visiblePeople, id: \.profile.id) { entry in
                        HStack(spacing: 12) {
                            // The person opens their page, the same as every other row of this
                            // shape in the app; only the pill follows (flow audit, 2026-09-18).
                            NavigationLink(value: ProfileRoute(id: entry.profile.id)) {
                                HStack(spacing: 12) {
                                    AvatarView(path: entry.profile.avatarPath, name: entry.profile.username, size: 36)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.profile.displayName?.isEmpty == false ? entry.profile.displayName! : entry.profile.handle)
                                            .flimFont(14, weight: .medium, relativeTo: .subheadline)
                                            .foregroundStyle(FlimTheme.textPrimary)
                                            .lineLimit(1)
                                        Text(entry.reason)
                                            .flimFont(12, relativeTo: .caption)
                                            .foregroundStyle(FlimTheme.textTertiary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            Spacer(minLength: 8)
                            // This row has no toast of its own; `FeedView` (its only host)
                            // already listens for `.feedNotice` and shows it in the same top
                            // slot a failed pull-to-refresh uses, so a failed follow reuses that
                            // rather than growing new chrome just for this row.
                            FollowButton(userId: entry.profile.id, onFailure: { text in
                                NotificationCenter.default.post(name: .feedNotice, object: text)
                            })
                        }
                        .frame(minHeight: 44)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .transition(.opacity)
            }
        }
        .task {
            guard let uid = auth.currentUser?.id, feed.followingIds.count < Self.followThreshold else { loaded = true; return }
            if let cached = Self.picked[uid] {
                people = cached
                loaded = true
                return
            }
            let followersAnswered = await feed.loadFollowers(userId: uid)
            let (sections, sectionsAnswered) = await feed.discoverSectionsIfAnswered(excluding: uid)
            // Scrolled away mid-load: the reads were cut short, so the next appearance loads again.
            guard !Task.isCancelled else { return }
            people = Self.pick(sections)
            if Self.shouldKeep(candidates: people.count, serverAnswered: followersAnswered && sectionsAnswered) { Self.picked[uid] = people }
            loaded = true
        }
        .animation(.easeOut(duration: 0.3), value: visible)
    }
}

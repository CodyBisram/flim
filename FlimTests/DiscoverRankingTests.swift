import Testing
import Foundation
@testable import Flim

struct DiscoverRankingTests {
    private func ids(_ n: Int) -> [UUID] { (0..<n).map { _ in UUID() } }

    @Test func aPersonAppearsOnceInTheirFirstSection() {
        let a = UUID(), b = UUID(), c = UUID()
        var s = DiscoverRanking.Signals()
        s.followsMe = [a]
        s.rollMates = [a, b]
        s.mutuals = [b, c]
        let sections = DiscoverRanking.sections(from: s, excluding: [])
        #expect(sections.map(\.title) == ["Follows you", "In your rolls", "Friends of friends"])
        #expect(sections[0].ids == [a])
        #expect(sections[1].ids == [b])
        #expect(sections[2].ids == [c])
    }

    @Test func theInviteTreeRanksRightAfterRolls() {
        let inviter = UUID(), sibling = UUID(), invitee = UUID(), inviterFriend = UUID()
        var s = DiscoverRanking.Signals()
        s.inviter = inviter; s.siblings = [sibling]; s.invited = [invitee]; s.inviterFollows = [inviterFriend]
        let sections = DiscoverRanking.sections(from: s, excluding: [])
        #expect(sections.map(\.title) == ["Invited you", "Invited by the same person", "You invited", "Friends of friends"])
        #expect(sections[3].ids == [inviterFriend])
    }

    @Test func friendsOfFriendsRankByHowManyVouch() {
        let x = UUID(), y = UUID()
        var s = DiscoverRanking.Signals()
        s.mutuals = [x, y]            // x first by the caller's ranking
        s.inviterFollows = [y]        // but y is vouched for twice
        let sections = DiscoverRanking.sections(from: s, excluding: [])
        #expect(sections.first?.ids == [y, x])
    }

    @Test func newOnFlimIsCappedAndNeverPadsTheList() {
        var s = DiscoverRanking.Signals()
        s.newest = ids(12)
        let sections = DiscoverRanking.sections(from: s, excluding: [])
        #expect(sections.count == 1)
        #expect(sections[0].title == DiscoverRanking.newOnFlimTitle)
        #expect(sections[0].ids.count == DiscoverRanking.newOnFlimCap)
        #expect(Array(s.newest.prefix(3)) == sections[0].ids)
    }

    @Test func excludedPeopleNeverAppearAndEmptyIsAllowed() {
        let me = UUID(), followed = UUID(), blocked = UUID()
        var s = DiscoverRanking.Signals()
        s.followsMe = [followed]; s.rollMates = [me, blocked]; s.newest = [followed, blocked]
        #expect(DiscoverRanking.sections(from: s, excluding: [me, followed, blocked]).isEmpty)
    }
}

// MARK: - The thin-feed row (2026-09-17)

@Suite struct PeopleYouKnowRowTests {
    private func profile(_ name: String) -> UserProfile {
        UserProfile(id: UUID(), username: name, avatarPath: nil, bio: nil, displayName: nil, coverPath: nil, createdAt: .now, hiddenFromDiscovery: false, signupOrdinal: nil)
    }

    @Test("shows only under six follows, and only with someone to show")
    func rule() {
        #expect(PeopleYouKnowRow.shouldShow(followingCount: 0, candidates: 1))
        #expect(PeopleYouKnowRow.shouldShow(followingCount: 5, candidates: 3))
        #expect(!PeopleYouKnowRow.shouldShow(followingCount: 6, candidates: 3))
        #expect(!PeopleYouKnowRow.shouldShow(followingCount: 1, candidates: 0))
    }

    @Test("picks across the sections that carry a reason, never New on FLIM")
    func picks() {
        let a = profile("a"), b = profile("b"), c = profile("c"), d = profile("d"), n = profile("n")
        let sections = [
            FeedService.DiscoverSection(title: DiscoverRanking.newOnFlimTitle, profiles: [n]),
            FeedService.DiscoverSection(title: "Follows you", profiles: [a, b]),
            FeedService.DiscoverSection(title: "In your rolls", profiles: [b, c, d]),
        ]
        let picked = PeopleYouKnowRow.pick(sections)
        #expect(picked.map(\.profile.id) == [a.id, b.id, c.id, d.id])
        #expect(picked.map(\.reason) == ["Follows you", "Follows you", "In your rolls", "In your rolls"])
        #expect(!picked.contains { $0.profile.id == n.id })
    }

    @Test("following someone brings the next person up, three at a time")
    func refills() {
        let all = (0..<12).map { profile("p\($0)") }
        let pool = PeopleYouKnowRow.pick([FeedService.DiscoverSection(title: "Follows you", profiles: all)])
        var followed: Set<UUID> = []
        #expect(PeopleYouKnowRow.shown(pool) { followed.contains($0) }.map(\.profile.id) == all.prefix(3).map(\.id))
        followed.insert(all[1].id)
        #expect(PeopleYouKnowRow.shown(pool) { followed.contains($0) }.map(\.profile.id) == [all[0].id, all[2].id, all[3].id])
        // Still three on screen for someone one short of the threshold who started from nobody.
        followed = Set(all.prefix(PeopleYouKnowRow.followThreshold - 1).map(\.id))
        #expect(PeopleYouKnowRow.shown(pool) { followed.contains($0) }.count == 3)
    }

    @Test("someone blocked since the load leaves the row, and the next person comes up")
    func blocked() {
        let all = (0..<5).map { profile("p\($0)") }
        let pool = PeopleYouKnowRow.pick([FeedService.DiscoverSection(title: "Follows you", profiles: all)])
        let shown = PeopleYouKnowRow.shown(pool, blocked: [all[0].id]) { _ in false }
        #expect(shown.map(\.profile.id) == [all[1].id, all[2].id, all[3].id])
    }

    @Test("suggestions count as answered only when every read behind them came back")
    func answered() {
        typealias F = FeedService
        #expect(F.suggestionsAnswered(rollMates: [], mutuals: [], tree: [], wanted: 0, found: 0), "nobody to suggest is an answer")
        #expect(F.suggestionsAnswered(rollMates: [], mutuals: [], tree: [], wanted: 4, found: 3), "a deleted account is not a failure")
        #expect(!F.suggestionsAnswered(rollMates: nil, mutuals: [], tree: [], wanted: 0, found: 0))
        #expect(!F.suggestionsAnswered(rollMates: [], mutuals: nil, tree: [], wanted: 0, found: 0))
        #expect(!F.suggestionsAnswered(rollMates: [], mutuals: [], tree: nil, wanted: 0, found: 0))
        #expect(!F.suggestionsAnswered(rollMates: [], mutuals: [], tree: [], wanted: 4, found: 0), "the names never loaded")
    }

    @Test("an empty load is kept for the launch only when the server answered")
    func keeps() {
        #expect(!PeopleYouKnowRow.shouldKeep(candidates: 0, serverAnswered: false))
        #expect(PeopleYouKnowRow.shouldKeep(candidates: 0, serverAnswered: true))
        #expect(PeopleYouKnowRow.shouldKeep(candidates: 2, serverAnswered: false))
    }
}

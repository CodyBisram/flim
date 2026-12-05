import XCTest
@testable import Flim

/// `RevealHighlights`, the rule that trims a big roll's reveal to a highlights reel. A 295-shot
/// roll (Epcot, 2026-12-04) played 193 frames after burst collapsing; nobody reached the end,
/// so nobody's Rolls dot ever cleared. Pure, so the picks are pinned without a live reveal.
final class RevealHighlightsTests: XCTestCase {

    private func photo(userId: UUID, sharpness: Double? = nil, at seconds: Double) -> Photo {
        let id = UUID()
        let takenAt = Date(timeIntervalSince1970: seconds)
        var p = Photo(id: id, userId: userId, rollId: nil, storagePath: "p/\(id).jpg",
                      takenAt: takenAt, developsAt: takenAt, isDeveloped: true)
        p.sharpness = sharpness
        return p
    }

    private func roll(_ count: Int, user: UUID = UUID()) -> [Photo] {
        (0..<count).map { photo(userId: user, at: Double($0)) }
    }

    func testARollAtOrUnderTheCapPlaysEveryFrame() {
        let photos = roll(RevealHighlights.cap)
        XCTAssertEqual(RevealHighlights.pick(photos).map(\.id), photos.map(\.id))
        XCTAssertEqual(RevealHighlights.pick([]).count, 0)
    }

    func testABigRollPlaysExactlyTheCapInRollOrder() {
        let photos = roll(193)
        let picked = RevealHighlights.pick(photos)
        XCTAssertEqual(picked.count, RevealHighlights.cap)
        let positions = picked.map { p in photos.firstIndex { $0.id == p.id }! }
        XCTAssertEqual(positions, positions.sorted(), "highlights keep the roll's own order")
        XCTAssertEqual(Set(picked.map(\.id)).count, picked.count, "no frame twice")
    }

    func testPicksSpreadAcrossTheWholeRoll() {
        let photos = roll(300)
        let picked = RevealHighlights.pick(photos)
        let positions = picked.map { p in photos.firstIndex { $0.id == p.id }! }
        // One pick per tenth-of-a-thirtieth: the opening and the end of the day both make it.
        XCTAssertLessThan(positions.first!, 10)
        XCTAssertGreaterThanOrEqual(positions.last!, 290)
        for (i, pos) in positions.enumerated() {
            XCTAssertTrue((i * 10..<(i + 1) * 10).contains(pos), "pick \(i) at \(pos) left its stretch")
        }
    }

    func testEachStretchKeepsItsSharpestFrame() {
        let user = UUID()
        // 60 frames, cap 30: each stretch is two frames, and the second is always sharper.
        let photos = (0..<60).map { photo(userId: user, sharpness: $0 % 2 == 0 ? 0.1 : 0.9, at: Double($0)) }
        let picked = RevealHighlights.pick(photos)
        XCTAssertTrue(picked.allSatisfy { $0.sharpness == 0.9 })
    }

    func testEveryShooterMakesTheReel() {
        let busy = UUID(), quiet = UUID()
        var photos = roll(250, user: busy)
        // One frame, mid-roll, softer than everything around it: no stretch would pick it alone.
        let lone = photo(userId: quiet, sharpness: 0, at: 125.5)
        photos.insert(lone, at: 126)
        for i in photos.indices where photos[i].userId == busy { photos[i].sharpness = 0.5 }

        let picked = RevealHighlights.pick(photos)
        XCTAssertEqual(picked.count, RevealHighlights.cap)
        XCTAssertTrue(picked.contains { $0.id == lone.id })
        let positions = picked.map { p in photos.firstIndex { $0.id == p.id }! }
        XCTAssertEqual(positions, positions.sorted())
    }

    func testMoreShootersThanTheCapStillPlaysTheCap() {
        let photos = (0..<40).flatMap { i in [photo(userId: UUID(), at: Double(i * 2)), photo(userId: UUID(), at: Double(i * 2 + 1))] }
        let picked = RevealHighlights.pick(photos)
        XCTAssertEqual(picked.count, RevealHighlights.cap)
        XCTAssertEqual(Set(picked.map(\.id)).count, picked.count)
    }

    func testThePickIsStable() {
        let users = [UUID(), UUID(), UUID()]
        let photos = (0..<120).map { photo(userId: users[$0 % 3], sharpness: Double($0 % 7) / 7, at: Double($0)) }
        XCTAssertEqual(RevealHighlights.pick(photos).map(\.id), RevealHighlights.pick(photos).map(\.id))
    }

    func testSummaryOnlyExistsWhenTheReelIsTrimmed() {
        XCTAssertNil(RevealHighlights.Summary(shown: 30, total: 30, playable: 30))
        let s = RevealHighlights.Summary(shown: 30, total: 295, playable: 193)
        XCTAssertEqual(s?.shown, 30)
        XCTAssertEqual(s?.total, 295)
    }
}

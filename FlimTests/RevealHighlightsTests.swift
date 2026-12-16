import XCTest
@testable import Flim

/// `RevealHighlights`, the rule that trims a big roll's reveal to a highlights reel. A 295-shot
/// roll (Epcot, 2026-12-04) played 193 frames after burst collapsing; nobody reached the end,
/// so nobody's Rolls dot ever cleared. Pure, so the picks are pinned without a live reveal.
final class RevealHighlightsTests: XCTestCase {

    private func photo(userId: UUID, quality: Double? = nil, sharpness: Double? = nil,
                       phash: Int64? = nil, at seconds: Double) -> Photo {
        let id = UUID()
        let takenAt = Date(timeIntervalSince1970: seconds)
        var p = Photo(id: id, userId: userId, rollId: nil, storagePath: "p/\(id).jpg",
                      takenAt: takenAt, developsAt: takenAt, isDeveloped: true)
        p.quality = quality
        p.sharpness = sharpness
        p.phash = phash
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

    func testEachStretchKeepsItsBestQualityFrame() {
        let user = UUID()
        // 60 frames, cap 30: each stretch is two frames. The first scores higher on quality, the
        // second is sharper. Quality wins: a crisp sign must not beat a soft group shot.
        let photos = (0..<60).map { i in
            photo(userId: user, quality: i % 2 == 0 ? 0.8 : 0.3, sharpness: i % 2 == 0 ? 0.1 : 0.9, at: Double(i))
        }
        let picked = RevealHighlights.pick(photos)
        XCTAssertTrue(picked.allSatisfy { $0.quality == 0.8 })
    }

    func testSharpnessBreaksAQualityTie() {
        let user = UUID()
        let photos = (0..<60).map { i in
            photo(userId: user, quality: 0.6, sharpness: i % 2 == 0 ? 0.1 : 0.9, at: Double(i))
        }
        XCTAssertTrue(RevealHighlights.pick(photos).allSatisfy { $0.sharpness == 0.9 })
    }

    func testAnUnmeasuredFrameCompetesAsAverage() {
        let user = UUID()
        // Stretch k is frames 2k and 2k+1. Even stretches: no quality vs 0.4, the unmeasured
        // frame (neutral 0.5) wins. Odd stretches: no quality vs 0.6, the measured frame wins.
        let photos = (0..<60).map { i -> Photo in
            let stretch = i / 2
            let measured: Double = stretch % 2 == 0 ? 0.4 : 0.6
            return photo(userId: user, quality: i % 2 == 0 ? nil : measured, at: Double(i))
        }
        let picked = RevealHighlights.pick(photos)
        for (k, p) in picked.enumerated() {
            if k % 2 == 0 { XCTAssertNil(p.quality, "stretch \(k)") } else { XCTAssertEqual(p.quality, 0.6, "stretch \(k)") }
        }
    }

    func testNeighbouringPicksAreNeverTheSameShot() {
        let user = UUID()
        let scene: Int64 = 0              // the same scene, shot twice a stretch apart
        let sceneAgain: Int64 = 0b111     // 3 bits off: a near-copy, not an identical hash
        let elsewhere: Int64 = -1         // all 64 bits off: a different photograph
        // Stretch 0 = frames 0, 1. Stretch 1 = frames 2, 3. Everything after has no hash.
        var photos = (0..<60).map { photo(userId: user, quality: 0.5, at: Double($0)) }
        photos[0] = photo(userId: user, quality: 0.9, phash: scene, at: 0)
        photos[1] = photo(userId: user, quality: 0.1, at: 1)
        photos[2] = photo(userId: user, quality: 0.8, phash: sceneAgain, at: 2)
        photos[3] = photo(userId: user, quality: 0.6, phash: elsewhere, at: 3)

        let picked = RevealHighlights.pick(photos)
        XCTAssertEqual(picked.count, RevealHighlights.cap)
        XCTAssertEqual(picked[0].id, photos[0].id, "the better of the two copies stays")
        XCTAssertEqual(picked[1].id, photos[3].id, "its stretch gives its best frame unlike the neighbour")
    }

    func testAStretchThatIsAllOneSceneKeepsItsPick() {
        let user = UUID()
        var photos = (0..<60).map { photo(userId: user, quality: 0.5, at: Double($0)) }
        // Stretches 0 and 1 are all one scene: nothing to swap in, so both picks stay.
        for i in 0..<4 { photos[i] = photo(userId: user, quality: 0.9 - Double(i) * 0.1, phash: Int64(i), at: Double(i)) }
        let picked = RevealHighlights.pick(photos)
        XCTAssertEqual(picked.count, RevealHighlights.cap)
        XCTAssertEqual(picked[0].id, photos[0].id)
        XCTAssertEqual(picked[1].id, photos[2].id)
    }

    func testAShooterWithNoPickGetsTheirBestQualityFrame() {
        let busy = UUID(), quiet = UUID()
        var photos = (0..<250).map { photo(userId: busy, quality: 0.9, at: Double($0)) }
        // Two quiet frames, both below every busy frame: one sharp but dull, one soft but good.
        let dull = photo(userId: quiet, quality: 0.2, sharpness: 0.9, at: 100.5)
        let good = photo(userId: quiet, quality: 0.7, sharpness: 0.1, at: 200.5)
        photos.insert(dull, at: 101)
        photos.insert(good, at: 202)

        let picked = RevealHighlights.pick(photos)
        XCTAssertTrue(picked.contains { $0.id == good.id })
        XCTAssertFalse(picked.contains { $0.id == dull.id })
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

    func testStepFourNeverInsertsANeighbouringDuplicate() {
        let a = UUID(), b = UUID()
        let sceneX: Int64 = 0
        let sceneXNear: Int64 = 0b111          // 3 bits off scene X: a near-copy
        let sceneW: Int64 = 0x5555555555555555 // far from every other scene below
        let sceneY: Int64 = 0x3333333333333333
        let sceneZ: Int64 = 0x0F0F0F0F0F0F0F0F
        // Stretch 1 (frames 2, 3): A's frame of scene W beats B's lone frame, a near-copy of
        // stretch 0's scene X, on quality. B has no pick after step 2. The nearest donor slot by
        // raw index distance is stretch 1 itself, whose other neighbour is stretch 0's scene X.
        let photos = [
            photo(userId: a, quality: 0.9, phash: sceneX, at: 0),
            photo(userId: a, quality: 0.1, at: 1),
            photo(userId: a, quality: 0.9, phash: sceneW, at: 2),
            photo(userId: b, quality: 0.1, phash: sceneXNear, at: 3),
            photo(userId: a, quality: 0.9, phash: sceneY, at: 4),
            photo(userId: a, quality: 0.1, at: 5),
            photo(userId: a, quality: 0.9, phash: sceneZ, at: 6),
            photo(userId: a, quality: 0.1, at: 7),
        ]
        let picked = RevealHighlights.pick(photos, cap: 4)
        XCTAssertTrue(picked.contains { $0.userId == b }, "the lone shooter still makes the reel")
        for i in 1..<picked.count {
            guard let ha = picked[i - 1].phash, let hb = picked[i].phash else { continue }
            let bits = CaptureAnalysis.hamming(CaptureAnalysis.hash(fromStored: ha), CaptureAnalysis.hash(fromStored: hb))
            XCTAssertGreaterThan(bits, RevealHighlights.nearCopyBits, "picks \(i - 1) and \(i) are the same shot")
        }
    }

    func testStepFourJudgesTheReelInTheOrderItPlays() {
        let a = UUID(), b = UUID(), c = UUID()
        let sceneW: Int64 = 0x5555555555555555
        let sceneY: Int64 = 0x3333333333333333
        let sceneZ: Int64 = 0x0F0F0F0F0F0F0F0F
        let sceneX: Int64 = 0
        let sceneXNear: Int64 = 0b111
        // cap 4, stretches of three. Picks after steps 2-3: A1 (W), C3 (Y, C's only frame), A8 (X),
        // A9 (Z). B's lone frame B4 is a near-copy of A8 and loses stretch 1 to C3. The nearest
        // donor is A1, whose own neighbour (C3) is unlike B4; but B4 PLAYS between C3 and A8,
        // so swapping A1 out puts B4 right before its copy. Swapping out A8 itself does not.
        let photos = [
            photo(userId: a, quality: 0.1, at: 0),
            photo(userId: a, quality: 0.9, phash: sceneW, at: 1),
            photo(userId: a, quality: 0.1, at: 2),
            photo(userId: c, quality: 0.9, phash: sceneY, at: 3),
            photo(userId: b, quality: 0.5, phash: sceneXNear, at: 4),
            photo(userId: a, quality: 0.1, at: 5),
            photo(userId: a, quality: 0.1, at: 6),
            photo(userId: a, quality: 0.1, at: 7),
            photo(userId: a, quality: 0.9, phash: sceneX, at: 8),
            photo(userId: a, quality: 0.9, phash: sceneZ, at: 9),
            photo(userId: a, quality: 0.1, at: 10),
            photo(userId: a, quality: 0.1, at: 11),
        ]
        let picked = RevealHighlights.pick(photos, cap: 4)
        XCTAssertEqual(picked.map(\.id), [photos[1], photos[3], photos[4], photos[9]].map(\.id))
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

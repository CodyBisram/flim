import Foundation

/// The reveal's highlights reel: what a big roll plays instead of every frame.
///
/// A reveal is swiped by hand, and on 1.7 its Done only appears on the last frame, so finishing
/// one meant reaching the end. A 295-shot roll (2026-12-04) still played 193 frames after
/// `BurstGrouping.playback` collapsed its bursts, nobody got to the end, and since the Rolls dot
/// and the auto-play both wait for a finished reveal, the dot never went out for anyone.
///
/// Up to `cap` frames play exactly as before. Past it, the reveal plays `cap` frames picked
/// across the whole day, and the rest are one tap away in the roll ("See all").
///
/// Pure and deterministic, so the picks are tested and every member's reel is the same.
enum RevealHighlights {
    /// A couple of minutes of swiping, develop beats included. A roll this size or smaller plays in full.
    static let cap = 30

    /// What a frame with no capture-time `quality` scores: the neutral `ChapterCuration` gives a
    /// frame its aesthetics request failed on, so a frame whose analysis failed competes as an
    /// average one instead of never being picked.
    static let unmeasuredQuality = 0.5

    /// Two picks whose difference hashes differ by this many bits or fewer are the same shot
    /// (`CaptureAnalysis.similarity`: ten bits or fewer is a near-duplicate on a 64-bit dHash).
    static let nearCopyBits = 10

    /// What the reveal says about a trimmed reel. `nil` when every playable frame plays, so a
    /// caller that has one knows the reel was trimmed.
    struct Summary: Equatable {
        /// Frames the reveal plays.
        let shown: Int
        /// Every shot in the roll, burst frames included: the number the roll's grid shows.
        let total: Int

        init?(shown: Int, total: Int, playable: Int) {
            guard shown < playable else { return nil }
            self.shown = shown
            self.total = total
        }
    }

    /// `played` (already in the order the reveal shows it: chronological, one frame per burst,
    /// dead frames removed) trimmed to at most `cap` frames, still in that order.
    ///
    /// 1. The roll is cut into `cap` stretches of equal frame count, so a busy hour gets more of
    ///    the reel than a quiet one, and the start and end of the day are both in it.
    /// 2. Each stretch gives its best frame: highest capture-time `quality` (Vision aesthetics
    ///    plus a face bonus, the score Chapters picks by), then sharper, then earlier. Sharpness
    ///    alone picked a crisp sign over a slightly soft group shot, and lost every night frame,
    ///    since a dark frame's sharpness is low by nature (`CaptureAnalysis.MissRule`). There is
    ///    no separate blur cutoff: the aesthetics score already counts blur, and the frames a
    ///    cutoff would catch are dead frames, gone before this runs.
    /// 3. Two neighbouring picks that are the same shot (`phash` within `nearCopyBits`) keep the
    ///    better one; the other stretch gives its best frame unlike either neighbour, if it has
    ///    one. Bursts are already merged; this catches the same scene shot again a minute later
    ///    landing on both sides of a stretch boundary.
    /// 4. Anyone who shot into the roll but has no pick gets their best frame in, replacing the
    ///    pick nearest to it in the roll from someone who has more than one, so a member never
    ///    watches a reel of their own night with none of their shots in it. A swap that would put
    ///    the same shot twice in a row goes to the next-nearest such pick instead, when there is one.
    static func pick(_ played: [Photo], cap: Int = cap) -> [Photo] {
        let n = played.count
        guard cap > 0, n > cap else { return played }

        func quality(_ i: Int) -> Double { played[i].quality ?? unmeasuredQuality }
        func sharpness(_ i: Int) -> Double { played[i].sharpness ?? 0 }
        /// Better quality first, then sharper, then earlier: the order frames compete in.
        func better(_ a: Int, _ b: Int) -> Bool {
            if quality(a) != quality(b) { return quality(a) > quality(b) }
            if sharpness(a) != sharpness(b) { return sharpness(a) > sharpness(b) }
            return a < b
        }
        /// Same shot, by difference hash. A frame with no hash is never a copy of anything.
        func alike(_ a: Int, _ b: Int) -> Bool {
            guard let ha = played[a].phash, let hb = played[b].phash else { return false }
            return CaptureAnalysis.hamming(CaptureAnalysis.hash(fromStored: ha),
                                           CaptureAnalysis.hash(fromStored: hb)) <= nearCopyBits
        }

        // 1 + 2. `n > cap`, so every stretch holds at least one frame.
        let stretches: [Range<Int>] = (0..<cap).map { $0 * n / cap ..< ($0 + 1) * n / cap }
        var chosen: [Int] = stretches.map { $0.min(by: better) ?? $0.lowerBound }

        // 3. Left to right, so a replacement is checked against the pick already settled before it.
        for s in 1..<cap where alike(chosen[s - 1], chosen[s]) {
            let weaker = better(chosen[s - 1], chosen[s]) ? s : s - 1
            let neighbours = [weaker - 1, weaker + 1].filter { chosen.indices.contains($0) }.map { chosen[$0] }
            let replacement = stretches[weaker]
                .filter { i in i != chosen[weaker] && !neighbours.contains { alike(i, $0) } }
                .min(by: better)
            // No replacement: the whole stretch is that one scene, and both stay.
            if let replacement { chosen[weaker] = replacement }
        }

        // 4. Shooters in the order they first appear, so the swaps happen in a stable order.
        var shooters: [UUID] = []
        for photo in played where !shooters.contains(photo.userId) { shooters.append(photo.userId) }
        for shooter in shooters {
            var picksPerShooter: [UUID: Int] = [:]
            for i in chosen { picksPerShooter[played[i].userId, default: 0] += 1 }
            guard picksPerShooter[shooter] == nil else { continue }
            guard let best = played.indices.filter({ played[$0].userId == shooter }).min(by: better) else { continue }
            // A pick whose shooter keeps at least one other, nearest to the frame coming in, so the
            // reel's spread across the day barely moves. No such pick: more shooters than the cap.
            let donors = chosen.indices.filter { picksPerShooter[played[chosen[$0]].userId, default: 0] > 1 }
            guard !donors.isEmpty else { break }
            func distance(_ a: Int, _ b: Int) -> Bool {
                let da = abs(chosen[a] - best), db = abs(chosen[b] - best)
                return da != db ? da < db : chosen[a] < chosen[b]
            }
            // Prefer a slot whose swap adds no same-shot pair to the reel. Judged on the reel as it
            // will PLAY, re-sorted: the incoming frame lands wherever its time puts it, not in the
            // slot it replaces, so the slot's own neighbours are the wrong ones to check whenever
            // another shooter's pick sits between the two (and after an earlier swap `chosen` is
            // not in roll order at all). Taking a pick out can also close a gap between two copies.
            // No safe slot: fall back to the nearest donor, since a missing shooter is worse than
            // one adjacent near-duplicate.
            func copyPairs(_ picks: [Int]) -> Int {
                let inOrder = picks.sorted()
                return zip(inOrder, inOrder.dropFirst()).filter { alike($0, $1) }.count
            }
            let pairsNow = copyPairs(chosen)
            let safeDonors = donors.filter { slot in
                var swapped = chosen
                swapped[slot] = best
                return copyPairs(swapped) <= pairsNow
            }
            guard let slot = (safeDonors.isEmpty ? donors : safeDonors).min(by: distance) else { break }
            chosen[slot] = best
        }

        return chosen.sorted().map { played[$0] }
    }
}

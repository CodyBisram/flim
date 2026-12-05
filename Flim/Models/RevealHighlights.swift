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
    /// 2. Each stretch gives its sharpest frame (an unmeasured frame ranks lowest; ties go to the
    ///    earlier frame). A burst arrives here as its own sharpest frame already.
    /// 3. Anyone who shot into the roll but has no pick gets their sharpest frame in, replacing
    ///    the pick nearest to it in the roll from someone who has more than one, so a member
    ///    never watches a reel of their own night with none of their shots in it.
    static func pick(_ played: [Photo], cap: Int = cap) -> [Photo] {
        let n = played.count
        guard cap > 0, n > cap else { return played }

        func sharpness(_ i: Int) -> Double { played[i].sharpness ?? 0 }
        /// Sharper first, then earlier: the order a stretch's frames compete in.
        func better(_ a: Int, _ b: Int) -> Bool {
            sharpness(a) != sharpness(b) ? sharpness(a) > sharpness(b) : a < b
        }

        // 1 + 2. `n > cap`, so every stretch holds at least one frame.
        var chosen: [Int] = (0..<cap).map { stretch in
            (stretch * n / cap ..< (stretch + 1) * n / cap).min(by: better) ?? stretch * n / cap
        }

        // 3. Shooters in the order they first appear, so the swaps happen in a stable order.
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
            guard let slot = donors.min(by: { a, b in
                let da = abs(chosen[a] - best), db = abs(chosen[b] - best)
                return da != db ? da < db : chosen[a] < chosen[b]
            }) else { break }
            chosen[slot] = best
        }

        return chosen.sorted().map { played[$0] }
    }
}

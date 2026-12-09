import Foundation
import Observation
import SwiftUI

/// Orchestration for the roll reveal: loading and re-verifying the deck, the playback state
/// machine (develop → auto-advance → pause/resume/hold), the cover card's own beat, reactions,
/// and the save-all export. Pulled out of `RollRevealView` once that single `View` carried all
/// of it directly alongside the pixels.
///
/// `@MainActor @Observable`, matching `DarkroomViewModel` and `FeedService`, not left unisolated.
/// This codebase's one production `EXC_BAD_ACCESS` was an `@Observable` view model with no
/// class-level isolation, where a background read raced a main-actor write on the same tracked
/// property (see `DarkroomViewModel`'s header for the symbolicated report). This view model is
/// written to from timers, gesture callbacks and awaited network results, the same shape, so it
/// gets the same isolation from the start.
///
/// Gesture recognition (the pending hold timer, its cancellation latch), the pinch-zoom, and
/// profile-sheet routing stay in `RollRevealView`. They are about reading one finger on the
/// glass or presenting a screen, not about the reveal's own state, and moving them here would
/// only add indirection between a gesture callback and the view that owns it.
///
/// Durations, thresholds and gesture-outcome resolution stay in `RevealPacing`, which is pure
/// and tested. This type owns when things happen; `RevealPacing` owns how long they take.
@MainActor
@Observable
final class RollRevealViewModel {
    let rollId: UUID
    /// The caller's own fetch (`RollDetailView`'s already-loaded, possibly-paginated photos).
    /// Used only as a fallback if the fresh re-fetch in `loadDeck` fails, and as the cover
    /// card's source until the fresh deck lands, so the card can render before any network work.
    private let fallbackPhotos: [Photo]
    #if DEBUG
    /// Demo routes only: signed URLs by path, so the reveal plays its own photos with no network
    /// (see `RollDetailDemoFixture`).
    var demoURLs: [String: URL]?
    #endif

    init(rollId: UUID, photos: [Photo]) {
        self.rollId = rollId
        self.fallbackPhotos = photos
        // Provisional, from the caller's photos, so the cover card can say the reel is trimmed
        // from its first frame. The reveal only opens once the roll has fully paged, so these are
        // normally the whole roll; if not, `assignPlayback` corrects it when the fresh deck lands.
        let playable = BurstGrouping.playback(photos.filter { !$0.isDeadFrame }).played
        highlights = RevealHighlights.Summary(shown: min(playable.count, RevealHighlights.cap),
                                              total: photos.count, playable: playable.count)
    }

    /// Stored from `loadDeck`'s own parameter: `finish()` needs it to report completion, and it
    /// is the same instance the view's `@Environment(RollService.self)` resolves for the whole
    /// session, so threading it through `finish()` as a second parameter would only mean also
    /// touching `RollRevealView`'s existing call site for no functional gain.
    private weak var rollService: RollService?
    /// The one deck load, owned here rather than by the view's `.task`, so a profile pushed
    /// while it runs neither cancels it halfway nor starts a second one on the way back.
    private var deckLoad: Task<Void, Never>?

    /// Roll ids whose reveal was opened and then dismissed unfinished (closed, backgrounded,
    /// swiped away) THIS APP LAUNCH. `RollDetailView`'s auto-present check skips a roll in this
    /// set, so an abandoned reveal does not pop back up on every reappearance of the roll for the
    /// rest of the session; the always-reachable "Play reveal" button (see
    /// `RollDetailView.replayReveal`) still opens it on request. Cleared on account change by
    /// `RollService.resetForAccountChange()`, the same static per-launch shape
    /// `NewAccountIntro.shownThisLaunch` uses, and for the same reason: two accounts signing in
    /// and out on one phone in one launch must not leak one's abandoned reveals into the other's.
    static var dismissedThisLaunch: Set<UUID> = []

    /// Whether the reveal should auto-present the moment a developed roll's photos finish
    /// loading. Pure, so the rule is pinned without mounting `RollDetailView`: `developed` and
    /// `hasPhotos` are the roll's own state, `seen` is `rollRevealSeen.<id>` (written only on
    /// genuine completion, see `finish()`), and `dismissedThisLaunch` is whether this roll is in
    /// the set above. `nonisolated`: it touches no actor-isolated state of its own, every input
    /// arrives already resolved by the caller, so it is callable (and testable) without hopping
    /// to the main actor this class otherwise requires.
    nonisolated static func shouldAutoPresent(developed: Bool, hasPhotos: Bool, seen: Bool, dismissedThisLaunch: Bool) -> Bool {
        developed && hasPhotos && !seen && !dismissedThisLaunch
    }

    /// Synced from the view's environment (`.task` on appear, `.onChange` for Reduce Motion,
    /// which can flip mid-reveal via the accessibility shortcut). Read directly by every
    /// playback method below rather than threaded through each call, the same values SwiftUI
    /// itself reads to lay out the reveal.
    var reduceMotion = false
    var displayScale: CGFloat = 3

    // MARK: - Deck

    // The deck actually being played, starts empty and is populated by the fresh fetch, so a
    // photo deleted between the caller's fetch and this view opening never gets a frame. Kept as
    // the FULL roll (every frame, burst extras included) for `Save all` and the ordinary
    // post-reveal viewer; `playedDeck` below is what the pager, the rack, and the credit line
    // actually walk.
    var deck: [Photo] = []
    /// One sharpest frame per burst run in `deck`, plus every non-burst frame, same order `deck`
    /// is already sorted in (`BurstGrouping.playback`, shared with the grid's own grouping). This
    /// is the reveal's actual playlist: the sharpest frame of each burst plays, the rest are
    /// skipped, never removed from `deck` itself. A big roll is then trimmed to a highlights reel
    /// (`RevealHighlights`, see `highlights`).
    ///
    /// FROZEN once `loadDeck` assigns it: nothing after that point may change this array's
    /// length or order, for the whole reveal session. The pager's `ForEach` is anchored to it and
    /// its `TabView` selection is keyed by photo id (see `RollRevealView.revealPager`), which
    /// together make every page's identity permanent the moment play starts. A dead frame
    /// (`skipDeadFrame`) is recorded in `deadFrameIds` and skipped in navigation, never spliced
    /// out here: removing an element used to shift every later frame's ARRAY POSITION down one,
    /// and the reader's `index` is a position, so the two-hop bridge that kept a positional
    /// `selection` following that shift (view state corrected one render pass after the model)
    /// had a real gap on device: a neighbour page's image can fail from a plain network blip
    /// while the reader is mid-scroll (any `CachedImage` mounted near the current page can miss,
    /// not just a genuinely deleted shot), and for one frame the `TabView` showed whatever photo
    /// the reader's stale numeric tag now pointed at post-shift, before the correction landed.
    /// On a big roll that read as the pager lurching backward into shots already watched.
    var playedDeck: [Photo] = []
    /// Frames whose full-resolution image failed to load during this session (deleted between
    /// the fetch and play, or any other load failure `CachedImage` reports). Recorded, never
    /// spliced out of `playedDeck`: see that property's own doc for why removal was the bug.
    /// Navigation (`skipDeadFrame`, the forward/back search it does) treats a member of this set
    /// as unreachable and steps past it; the rack still draws its well or its last-good thumbnail
    /// in place.
    var deadFrameIds: Set<UUID> = []
    /// `photoId` → how many further frames its burst holds, keyed by the COVER's id (the one
    /// frame in `playedDeck` that represents the burst). Absent for a photo that isn't itself a
    /// burst cover, the "and N more like it" credit line reads this directly.
    var burstExtraCount: [UUID: Int] = [:]
    /// Set when the reveal plays a highlights reel instead of every frame (`RevealHighlights`):
    /// how many it plays and how many shots the roll holds. `nil` for a roll that plays in full.
    var highlights: RevealHighlights.Summary?
    var index = 0
    var urls: [String: URL] = [:]
    /// Which frames have already played their develop beat, keyed by PHOTO ID and never by
    /// index: index-keyed would hand one photo's developed state to whichever frame the reader's
    /// position later named. A frame develops once, on first reach, and is sharp on every later
    /// visit.
    var developedFrameIds: Set<UUID> = []
    var showSummary = false
    /// Set when the reader genuinely reached the end: arriving on the last frame, or tapping
    /// Done. THIS, not opening the reveal, is what writes `rollRevealSeen.<id>`, so a reveal
    /// abandoned at frame 2 of 47 stays unwatched and replays from the cover.
    var completed = false
    var isEmpty = false
    /// True when the roll has frames but every one of them is a dead frame (black or blurred
    /// at capture), so there is nothing to play yet nothing was deleted; the empty state says
    /// which (nightly review, 2026-09-10: "shots were deleted" was wrong for this case).
    var onlyDeadFrames: Bool { isEmpty && !deck.isEmpty }
    /// Reactions across the whole deck, keyed by photo id, batch-loaded once in `loadDeck`.
    /// Includes the reactions others left BEFORE you opened the reveal, so the moment feels
    /// communal, you see the group's response accreting even though everyone arrives at their
    /// own time.
    var reactionsByPhoto: [UUID: [PhotoReaction]] = [:]
    /// The group's progress through this reveal ("you're the Nth of M to open it"), recorded and
    /// fetched on open. Shown on the summary card so the roll feels shared, not solitary.
    var presence: RollService.RevealPresence?

    // MARK: - Opening card
    //
    // The reveal opened cold on photo 1, behind a spinner. Two problems in one: nothing said what
    // you were about to see, and the wait was represented by the one thing that cannot develop
    // into anything. The cover card solves both, because it needs no network (the caller already
    // passed the photos) and can therefore be on screen instantly, with the deck loading behind
    // it. The anticipation IS the loading state.

    var showCover = true
    /// The deck is loaded (or known to be empty) and the show can actually start.
    var deckReady = false
    /// The minimum beat has been served.
    var beatElapsed = false
    /// Someone tapped to get on with it.
    var viewerTappedCover = false
    /// When the card came on screen, so the fill line measures the real elapsed beat rather than
    /// restarting whenever SwiftUI rebuilds the view.
    var coverAppearedAt: Date?

    /// What the cover card says about this roll. Falls back to the caller's photos until the
    /// fresh deck lands, which is what lets the card render before any network work.
    var cover: RevealCover { RevealCover(photos: deck.isEmpty ? fallbackPhotos : deck) }

    // MARK: - Closing actions

    var savingAll = false
    /// File URLs, not UIImages. See PhotoExport.
    var shareImages: [URL] = []
    var showShareAll = false
    /// A TOTAL failure, shown inline beside the Save all button with a retry (rule 4 of the
    /// confirmations redesign: failures land where the action was, never as a modal). A
    /// partial result doesn't set this; it proceeds to the share sheet with `partialNotice`.
    var saveAllError: String?
    /// The some-of-them line ("Only 4 of 9..."), shown alongside the share sheet rather than
    /// as a modal in front of it. Cleared when the sheet closes.
    var partialNotice: String?


    // MARK: - Load

    /// Starts `loadDeck` the first time and waits for it every time; see `deckLoad`.
    func loadDeckOnce(photoService: PhotoService, auth: AuthService, rollService: RollService) async {
        if deckLoad == nil {
            deckLoad = Task { await loadDeck(photoService: photoService, auth: auth, rollService: rollService) }
        }
        await deckLoad?.value
    }

    /// Re-fetches the roll's CURRENT photos so a shot deleted after the caller's own fetch (but
    /// before this reveal opened) never enters the deck, then resolves signed URLs and starts
    /// playback. Falls back to `fallbackPhotos` if the re-fetch itself fails (e.g. offline); an
    /// empty deck should mean "everything was deleted", not "the network hiccuped".
    ///
    /// The deck is built from the fresh fetch, not the fallback: the fallback is
    /// `RollDetailView`'s paginated `vm.developedPhotos`, capped at PhotoService's 30-photo page
    /// size until the grid has been scrolled far enough to load more. The snapshot fetch has no
    /// such cap, it's the roll's complete current row set, so a roll of 60+ shots showed only the
    /// ~30 loaded so far back when this intersected the fresh fetch against the truncated
    /// fallback instead of using the fresh fetch directly.
    ///
    /// Multi-await, and every write below is behind its own `AccountEpoch` check taken right
    /// after the await that could have let the account change underneath it, not once at the
    /// top: a stale response is internally consistent, it's just consistent with an account that
    /// isn't signed in anymore. See `AccountEpoch`.
    ///
    /// Runs once per reveal, through `loadDeckOnce`. The view's `.task` re-fires every time a
    /// profile pushed from the credit line is popped, and a second run replaced the frozen
    /// `playedDeck` mid-reveal: after a co-member's delete, the positional index then pointed one
    /// frame on, and reactions and comments went to the wrong photo (audit RC-2).
    private func loadDeck(photoService: PhotoService, auth: AuthService, rollService: RollService) async {
        self.rollService = rollService
        #if DEBUG
        if let demoURLs {
            deck = fallbackPhotos.sorted { $0.takenAt < $1.takenAt }
            assignPlayback()
            urls = demoURLs
            deckReady = true
            beginIfReady()
            return
        }
        #endif
        let epoch = AccountEpoch.current
        let fresh: [Photo]
        do {
            fresh = try await photoService.fetchRollPhotosSnapshot(rollId: rollId)
        } catch {
            fresh = fallbackPhotos
        }
        guard AccountEpoch.isCurrent(epoch) else { return }
        deck = fresh.sorted { $0.takenAt < $1.takenAt }
        assignPlayback()

        guard !playedDeck.isEmpty else {
            isEmpty = true
            deckReady = true
            beginIfReady()
            return
        }

        // Sign the display paths AND the thumbnails in one batched call, so the progressive first
        // frame below costs no extra round trip.
        async let signed = photoService.signedURLs(for: deck.map(\.viewPath) + deck.compactMap(\.thumbPath))
        // Reactions don't gate the first frame, so they no longer sit in front of it. This used to
        // be a third sequential round trip before anything could be drawn.
        async let reactions = photoService.fetchReactions(photoIds: deck.map(\.id))
        // Batched for the whole deck, same as `reactions`, and cached ON `photoService` itself
        // (nothing here to assign back), so the reaction bar reads it straight off
        // `photoService.reactionDefaults(for:)` once this lands.
        async let suggestions: () = photoService.fetchSuggestedEmoji(photoIds: deck.map(\.id))
        let resolvedURLs = await signed
        let resolvedReactions = await reactions
        _ = await suggestions
        guard AccountEpoch.isCurrent(epoch) else { return }
        urls = resolvedURLs
        reactionsByPhoto = resolvedReactions

        // Warm the FIRST print before starting the show, but warm the cheap one.
        //
        // `develop()` opens at blur radius 26 and takes 1.4s to resolve. At that blur a ~30KB
        // thumbnail and the full rendition are indistinguishable, and the thumbnail is usually
        // already in cache from the roll grid the viewer just came from, so this typically
        // returns instantly and the reveal starts on a real photograph instead of a spinner.
        //
        // Each warm passes the EXACT cacheKey and maxPixel the view asks for at that phase
        // (thumbPath at 400 for the underlay, viewPath at 1400 for the full-size layer). Warm
        // and view must agree on key+size or the warm files bytes under an entry the view never
        // looks for, and CachedImage falls through to a second, redundant download.
        // `playedDeck.first`, not `deck.first`: the burst cover, not necessarily the earliest
        // frame in the run, is what the reveal actually opens on.
        if let first = playedDeck.first {
            if let thumbPath = first.thumbPath, let thumbURL = urls[thumbPath] {
                _ = await ImageLoader.fetch(url: thumbURL, maxPixel: 400, scale: displayScale, cacheKey: thumbPath)
            } else if let url = urls[first.viewPath] {
                // No thumbnail (an older photo, or a rendition upload that failed): fall back to
                // waiting on the full image, which is the old behaviour rather than a blank frame.
                _ = await ImageLoader.fetch(url: url, maxPixel: 1400, scale: displayScale, cacheKey: first.viewPath)
            }
        }
        // Full renditions warm in the background, the first one included: it has the develop
        // animation to arrive in, and only has to beat the blur clearing, not the frame appearing.
        // Bounded to a sliding window, see prefetchAhead.
        prefetchAhead(from: 0)
        // Record that we opened it and learn the group's progress, shown on the summary card.
        // Presence only, not a watched signal: opening used to fire `Activation.revealWatched`
        // and `Usage.revealWatched` right here, which meant a reveal abandoned at frame two of
        // forty-seven still counted as watched in every nightly number that reads those events.
        // Both now fire only from `finish()`, the one place completion is genuine.
        if let uid = auth.currentUser?.id {
            let recorded = await rollService.recordRevealView(rollId: rollId, userId: uid)
            guard AccountEpoch.isCurrent(epoch) else { return }
            presence = recorded
        }
        guard AccountEpoch.isCurrent(epoch) else { return }
        deckReady = true
        beginIfReady()
    }

    /// Builds the frozen playlist from `deck`: dead frames out, one frame per burst, then trimmed
    /// to a highlights reel if the roll is big (`RevealHighlights`).
    ///
    /// A dead frame (the phone's own capture-time verdict, `Photo.isDeadFrame`) stays in the
    /// roll and in the grid, where it is labelled, but the reveal does not stop on it.
    private func assignPlayback() {
        let playback = BurstGrouping.playback(deck.filter { !$0.isDeadFrame })
        playedDeck = RevealHighlights.pick(playback.played)
        burstExtraCount = playback.extraCount
        highlights = RevealHighlights.Summary(shown: playedDeck.count, total: deck.count,
                                              playable: playback.played.count)
    }

    // MARK: - Opening card

    /// The beat before the first frame. Owns the chime too: it belongs at the moment the reveal
    /// becomes an event, not three network round trips later when the first frame happens to be
    /// ready.
    func startCoverBeat() async {
        coverAppearedAt = .now
        SoundFX.reveal()
        try? await Task.sleep(for: .seconds(RevealCover.holdDuration))
        beatElapsed = true
        beginIfReady()
    }

    /// Someone tapped the cover to get on with it.
    func tapCover() {
        viewerTappedCover = true
        beginIfReady()
    }

    /// Starts the show once the deck is there and the beat has been served or skipped.
    ///
    /// Called from three places (the beat timer, a tap, and the deck finishing) because any of
    /// them can be last, and the guard makes the other two harmless.
    func beginIfReady() {
        guard showCover,
              RevealCover.canBegin(deckReady: deckReady, beatElapsed: beatElapsed,
                                   viewerTapped: viewerTappedCover)
        else { return }
        withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.45)) { showCover = false }
        guard !isEmpty else { return }
        develop(at: 0)
    }

    // MARK: - Paging

    /// Plays the develop beat for the frame at `index`, once ever. Reduce Motion marks it
    /// developed immediately: the beat is the one part of the reveal that IS motion, so the
    /// setting removes it rather than shortening it.
    ///
    /// Doesn't touch the pinch-zoom: that's view-local state, reset by the view whenever the
    /// photo on screen changes.
    func develop(at index: Int) {
        guard playedDeck.indices.contains(index) else { return }
        let photo = playedDeck[index]
        prefetchAhead(from: index)
        guard !developedFrameIds.contains(photo.id) else { return }
        if reduceMotion {
            developedFrameIds.insert(photo.id)
        } else {
            withAnimation(.easeOut(duration: RevealPacing.developDuration)) {
                _ = developedFrameIds.insert(photo.id)
            }
        }
        // Reaching the last frame IS finishing. The pager cannot page past its own last page, so
        // "paging past the end" never happened, and Done in the corner was the only way out:
        // two members swiped all 30 of a highlights reel, closed it, and kept the Rolls dot until
        // they came back for Done (2026-12-07, build 510). The reader stays on the frame; Done
        // still opens the closing card.
        if reachedLastFrame { finish(showingSummary: false) }
    }

    /// Whether the frame at `index` has already developed. The view reads this per page, so a
    /// frame ahead of the reader stays a well until they actually reach it.
    func hasDeveloped(_ photo: Photo) -> Bool { developedFrameIds.contains(photo.id) }

    /// Whether the reader got to the last frame there was to see (the last one that did not die).
    /// A frame develops only once the reader is on it, so its develop mark says it was reached.
    /// Done at frame 2 of 47 still completes the reveal; it is not a reveal watched to the end.
    var reachedLastFrame: Bool {
        guard let last = playedDeck.last(where: { !deadFrameIds.contains($0.id) }) else { return false }
        return developedFrameIds.contains(last.id)
    }

    /// The reader paged to a new frame.
    func moved(to newIndex: Int) {
        guard newIndex != index, playedDeck.indices.contains(newIndex) else { return }
        index = newIndex
        Haptics.tap()
        develop(at: newIndex)
    }

    /// Warms a bounded window of upcoming slides instead of the whole deck.
    ///
    /// Already-cached entries are cheap no-ops in ImageLoader, so re-calling this on every step
    /// costs nothing and keeps the runway ahead of the viewer however they move through the roll.
    private func prefetchAhead(from index: Int) {
        let range = RevealPacing.prefetchRange(from: index, count: playedDeck.count)
        // cacheKey: photo.viewPath, matching exactly what the view's CachedImage keys the
        // full-size layer under (see RollRevealView). A nil key here would warm a URL-only
        // entry the view never looks for, downloading the same bytes twice.
        let items: [(url: URL, cacheKey: String?)] = playedDeck[range].compactMap { photo in
            urls[photo.viewPath].map { (url: $0, cacheKey: photo.viewPath) }
        }
        ImageLoader.prefetch(items, maxPixel: 1400, scale: displayScale)
    }

    /// A frame's image failed to load (deleted between fetch and play, or any other load
    /// failure), so it can never be shown again this session. Recorded, not spliced out; see
    /// `playedDeck`'s own doc for why removal was the bug this replaced.
    ///
    /// `deck` still loses it (it's genuinely unreachable, `Save all` must not keep retrying it),
    /// but `playedDeck`'s length and order never change, which is what lets `index` stay a plain,
    /// always-valid position for the rest of the session.
    ///
    /// A dead frame the reader is not currently on moves NOTHING: it stays a permanently-failed
    /// well in the rack, reachable by name, and `index` is left alone whether it died ahead of or
    /// behind the reader. Only the frame actually on screen dying advances anything, and that
    /// advance always prefers FORWARD, the direction the reader is already headed; it only steps
    /// backward when the dying frame was the last living one in the roll and there is nowhere
    /// forward left to go.
    func skipDeadFrame(_ photoId: UUID) {
        guard playedDeck.contains(where: { $0.id == photoId }) else { return }
        guard deadFrameIds.insert(photoId).inserted else { return }   // already recorded once
        deck.removeAll { $0.id == photoId }
        burstExtraCount[photoId] = nil
        guard deadFrameIds.count < playedDeck.count else {
            isEmpty = true
            deckReady = true
            beginIfReady()
            return
        }
        guard playedDeck.indices.contains(index), playedDeck[index].id == photoId else { return }
        if let next = ((index + 1)..<playedDeck.count).first(where: { !deadFrameIds.contains(playedDeck[$0].id) }) {
            index = next
        } else if let prev = (0..<index).reversed().first(where: { !deadFrameIds.contains(playedDeck[$0].id) }) {
            index = prev
        }
        develop(at: index)
    }

    /// The end of the reveal, and the ONLY thing that counts as having watched it: reached by
    /// arriving on the last frame (`develop(at:)`) or by tapping Done. See `completed`.
    ///
    /// The only call site for `Activation.revealWatched` / `Usage.revealWatched` and for
    /// `RollService.completeRevealView`: `loadDeck`'s own `recordRevealView` records that the
    /// reveal was OPENED, for the presence line only. Genuine completion is what
    /// `seedRevealSeen` now keys the local `rollRevealSeen.<id>` flag on everywhere else this
    /// account signs in, so this is the one place that signal is allowed to originate.
    ///
    /// `showingSummary: false` is "See all" on a highlights reel: the reader chose the whole roll
    /// over the rest of the reel, which counts as watched, and the view closes straight onto the
    /// roll's grid instead of stopping at the closing card.
    func finish(showingSummary: Bool = true) {
        if !completed {
            completed = true
            Activation.log(.revealWatched)
            Usage.log(.revealWatched)
            rollService?.completeRevealView(rollId: rollId)
        }
        if showingSummary {
            withAnimation(.easeInOut(duration: 0.3)) { showSummary = true }
        }
    }

    // MARK: - Reactions

    /// Optimistically toggle the current user's reaction, then persist. Mirrors the carousel /
    /// full-screen viewer, and the same reaction feeds Piece 2's pull-back notification server-side.
    func toggleReaction(_ emoji: String, on photo: Photo, auth: AuthService, photoService: PhotoService) {
        guard let uid = auth.currentUser?.id else { return }
        var list = reactionsByPhoto[photo.id] ?? []
        let mine = list.contains { $0.emoji == emoji && $0.userId == uid }
        let key = "photo|\(photo.id)|\(emoji)|\(uid)"
        if mine {
            list.removeAll { $0.emoji == emoji && $0.userId == uid }
            reactionsByPhoto[photo.id] = list
            OptimisticToggle.shared.perform(key: key, write: { await photoService.removeReaction(photoId: photo.id, emoji: emoji, userId: uid) }) { [weak self] in
                self?.reactionsByPhoto[photo.id, default: []].append(PhotoReaction(id: UUID(), photoId: photo.id, userId: uid, emoji: emoji))
            }
        } else {
            list.append(PhotoReaction(id: UUID(), photoId: photo.id, userId: uid, emoji: emoji))
            reactionsByPhoto[photo.id] = list
            OptimisticToggle.shared.perform(key: key, write: { await photoService.addReaction(photoId: photo.id, emoji: emoji, userId: uid) }) { [weak self] in
                self?.reactionsByPhoto[photo.id, default: []].removeAll { $0.emoji == emoji && $0.userId == uid }
            }
        }
    }

    // MARK: - Save all / share

    /// Collects every frame in the roll and hands them to the share sheet.
    ///
    /// Reads through `ImageLoader`, which means the frames already shown come straight from cache
    /// and only a skipped tail costs anything.
    /// Every frame in the roll: members share it. See `PhotoExport.eligible`.
    func saveAll(viewer: UUID?) {
        guard !savingAll else { return }
        savingAll = true
        saveAllError = nil
        partialNotice = nil
        Haptics.tap()
        Task {
            // Same streaming export as the roll's own Save all, for the same reason: a reveal can
            // be a 75-shot roll, and collecting that as UIImages is a jetsam kill. See PhotoExport.
            let exportDir = PhotoExport.begin()
            var images: [URL] = []
            let mine = PhotoExport.eligible(deck, viewer: viewer, inRoll: true)
            for (i, photo) in mine.enumerated() {
                guard let url = urls[photo.viewPath] else { continue }
                if let file = await PhotoExport.download(url, into: exportDir, index: i, total: mine.count, cachePath: photo.viewPath) {
                    images.append(file)
                }
            }
            shareImages = images
            savingAll = false
            if images.isEmpty {
                // Silence here is indistinguishable from a broken button.
                Haptics.error()
                ReviewPrompt.noteVisibleFailure()
                saveAllError = "Couldn't load the photos. Check your connection."
            } else {
                if images.count < deck.count {
                    // Some photos IS better than none, but claiming "all" when it was 4 of 9
                    // would be a lie discovered later in the camera roll. Said beside the
                    // sheet, not as a modal in front of it.
                    partialNotice = "Only \(images.count) of \(deck.count) photos could be loaded. Saving those now."
                }
                showShareAll = true
            }
        }
    }
}

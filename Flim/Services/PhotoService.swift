import CoreGraphics
import Foundation
import ImageIO
import Observation
import Supabase
import os

// Personal "instants" are ready immediately, they land unsorted and are triaged in the sort
// deck (archive → Darkroom, publish → Feed). Shared rolls still develop TOGETHER: every shot
// in a roll reveals at one time, set by the roll's first contribution + 12h. (Debug shortens
// the roll delay so the group-reveal loop is testable without waiting half a day.)
private let personalDevelopDelay: TimeInterval = 0
#if DEBUG
private let rollDevelopDelay: TimeInterval = 2 * 60
#else
private let rollDevelopDelay: TimeInterval = 12 * 3600
#endif

/// Pinned to the main actor, like every other `@Observable` service in the app.
///
/// It was the one exception. Its state was instead kept safe by hand-wrapping each mutation in
/// `MainActor.run`, and the comment on `fetchPage` recorded that the resulting race was "real (if
/// narrow-window), not hypothetical" — written after exactly that wrapping had been forgotten on
/// this file's most-invoked mutator. That is the shape of a crash we have on record: SwiftUI
/// reading observable state on the main thread inside `libswiftObservation` while a background
/// thread writes it.
///
/// An audit found the discipline holding, but correctness that depends on every future edit
/// remembering a convention is not correctness. Isolation makes it the compiler's problem.
///
/// The two things that made this more than an annotation, both now handled: `uploadRenditions`
/// encoded JPEGs synchronously (moved to a detached task), and `InstantFilmProcessor.process`
/// already ran detached. Network `await`s are fine to resume on the main actor — they suspend
/// rather than block — so nothing here holds up a frame.
///
/// The existing `await MainActor.run { }` wraps below are now redundant and are deliberately left
/// in place for this release. Unwrapping a dozen of them is pure hygiene with no behavioural
/// gain, and 1.2's whole point is being the steadiest release yet, so it is not the moment to
/// churn every mutation site in the file. They are harmless: a hop to the actor you are already
/// on. Remove them opportunistically when a function is being edited anyway.
@Observable
@MainActor
final class PhotoService {
    /// ONE PAGE of whatever query ran last, not a total and not scoped to any particular roll.
    ///
    /// Named `loadedPhotos`, not `photos`, deliberately. As `photos` it read like "the photos",
    /// and counting it has now produced three separate bugs: two roll-count labels showing a
    /// page-1 fragment, and the develop reminder reporting a shot count from an unrelated query.
    /// If you want a total, ask the server (`personalPhotoCount`, `rollPhotoCount`); if you want
    /// every photo in a roll, drain the pages first (see RollDetailView's `rollFullyPaged`).
    var loadedPhotos: [Photo] = []
    var isUploading = false
    var isLoading = false
    var uploadError: String?
    var failedUploads: [FailedUpload] = []
    /// Photos this session deleted. A retry already holding one of them (it left `failedUploads`
    /// before the delete landed) checks here and stands down rather than putting it back.
    private var deletedPhotoIds: Set<UUID> = []

    /// Bumped once each time a queued capture for a roll that finished developing before the
    /// upload landed is re-saved as a personal instant instead of staying stuck (see
    /// `captureAsPersonalFallback`). A view watches this to show a one-time toast; see its own
    /// doc for why this is a counter rather than a message.
    var personalFallbackCount = 0

    /// Disk backing for `failedUploads`. Without it, quitting the app destroys unsent captures,
    /// and a capture is the one thing here that cannot be reproduced.
    var failedUploadStore = FailedUploadStore()
    /// Raw captures on disk from the moment the shutter fires; see `CaptureQueueStore`.
    var captureQueueStore = CaptureQueueStore()
    /// Shots saved on this phone that have not reached the server yet (queued or mid-upload),
    /// for the camera's status pill. Failed uploads are counted separately in `failedUploads`.
    var pendingCaptureCount = 0
    /// A raw capture could not be written to disk and exists only in memory until it uploads.
    /// Cleared when that shot lands (or fails into the retry list, which is durable). Its
    /// message lives here, not in `uploadError`: the upload that starts right after the failed
    /// save clears `uploadError` on the way in, which used to take this warning with it (A5).
    var localSaveFailed = false
    static let localSaveFailedMessage = "A shot could not be saved to this phone. Keep FLIM open until it uploads."

    var hasFailedUploads: Bool { !failedUploads.isEmpty }

    /// One photo's `get_suggested_emoji` state. `.negative` records WHEN the empty answer was
    /// fetched (not just that it was), which is what lets a suggestion that lands right after
    /// eventually surface again; see `suggestedEmojiByPhoto`'s own doc for why a bare `[]` isn't
    /// enough.
    ///
    /// Not `private`: `shouldRefetchSuggestion` (below) takes one directly, and is `nonisolated`
    /// so it's testable without a live account, the same reasoning as `shouldAttemptEmojiBackfill`.
    enum SuggestionCacheEntry: Equatable {
        case found([String])
        case negative(Date)
    }

    /// `get_suggested_emoji`'s response, cached by photo id, for the reaction bar's two
    /// contextual slots. An entry is always present once fetched: `.negative` for "fetched,
    /// nothing suggested as of this timestamp" (a photo absent from the server's response),
    /// distinct from "never asked", so `fetchSuggestedEmoji` knows not to re-request it every
    /// time a screen reappears. Absent entirely just means not yet fetched, which
    /// `reactionDefaults(for:)` also reads as "show the ordinary fallback two" until it lands.
    ///
    /// A `.negative` used to be permanent (a bare `[]`), which poisoned a photo the instant
    /// anything read it before its suggestion existed. That happens constantly, not rarely:
    /// on-capture classification (`EmojiSuggestion.suggest`) and the opportunistic backfill
    /// (`backfillSuggestedEmoji`) both write their result well after the row itself is visible,
    /// so a feed or grid that asks about a fresh photo the moment it appears routinely reads
    /// "nothing yet" a beat before the write lands, and that answer used to stick for the rest
    /// of the session.
    ///
    /// Fixed two ways, deliberately not just one:
    ///  - Both writers that run on THIS device (the capture classifier, via
    ///    `noteSuggestionWritten`, and the backfill, directly) patch this cache the moment their
    ///    write succeeds, so the common case, a screen reappearing after its own capture or its
    ///    own backfill, self-heals immediately with no extra network call.
    ///  - Direct patching only reaches a write this device's own `PhotoService` instance knows
    ///    about. It CANNOT reach a suggestion written by this same user from a different device
    ///    or a different app launch, there is nothing local to hook. `negativeCacheTTL` covers
    ///    that gap: a negative older than the TTL is treated as unfetched again the next time
    ///    `fetchSuggestedEmoji` is asked about it, so it retries instead of staying poisoned
    ///    until the app restarts. This is deliberately NOT "stop caching negatives": most photos
    ///    genuinely have none, and re-asking about every one of them on every screen appearance
    ///    would be a request storm against a metered backend. Bounding the retry to once per TTL
    ///    window keeps that cost flat while still healing eventually.
    private var suggestedEmojiByPhoto: [UUID: SuggestionCacheEntry] = [:]

    /// How long a `.negative` is trusted before `fetchSuggestedEmoji` will ask again. Short
    /// enough that a suggestion missed by the direct-patch paths above (a race, or a write from
    /// another device) surfaces on the next ordinary reappearance of a screen rather than needing
    /// a restart; long enough that scrolling back and forth over the same photo within that
    /// window doesn't re-request it. Not `private`, so tests can pin the exact boundary rather
    /// than a value copy-pasted from here. `nonisolated`, like `shouldRefetchSuggestion` itself,
    /// a plain `TimeInterval` constant needs no actor to read safely.
    nonisolated static let negativeCacheTTL: TimeInterval = 90

    // Serial capture pipeline. Chaining each shot onto the previous one keeps bursts from
    // racing on the shared Core Image context or on `photos`/`failedUploads`, the race
    // that was making rapid multi-shot capture fail and prompt a retry.
    private var pipeline: Task<Void, Never>?

    /// Shots this process is working on right now, counted by id: a capture from the moment it is
    /// enqueued until its pipeline run ends, a retried upload for the length of its attempt, and
    /// either one's rendition leg until it clears the copies on disk.
    /// Launch recovery reads the disk while the camera may already be shooting, and a shot taken
    /// in that moment is on disk too; without this, recovery replayed or retried it a second time
    /// alongside the run that already had it, so the grid showed it twice and the burst detector
    /// grouped it with itself. Counted rather than a set because a retry can pick a record up in
    /// the moment between its own run queueing it and that run returning. Not cleared on account
    /// change: the runs that hold these end on their own, and they release as they do.
    private var inFlightCaptureCounts: [UUID: Int] = [:]

    var inFlightCaptureIds: Set<UUID> { Set(inFlightCaptureCounts.keys) }

    /// Shots that have not fully reached the server: queued, uploading, retrying, building their
    /// cards, or waiting in the retry list. A union, not `pendingCaptureCount + failedUploads.count`:
    /// a retry takes its records out of `failedUploads` for the length of the attempt, and a shot
    /// can sit in both sets in the moment one hands over to the other. What the sign-out warning
    /// counts.
    var unsentShotCount: Int {
        inFlightCaptureIds.union(failedUploads.map(\.id)).count
    }

    /// `Cache-Control` for a photo or rendition object: one year, where Storage's default is an
    /// hour. Every one of these paths is named by the photo's own UUID and never names different
    /// pixels later (an upsert only ever rewrites the same shot after a lost reply), so there is
    /// nothing a shorter lifetime protects, and each expiry cost a revalidation per viewer.
    nonisolated static let immutableCacheControl = "31536000"

    private func beginInFlight(_ id: UUID) {
        inFlightCaptureCounts[id, default: 0] += 1
    }

    private func endInFlight(_ id: UUID) {
        guard let count = inFlightCaptureCounts[id] else { return }
        inFlightCaptureCounts[id] = count > 1 ? count - 1 : nil
    }

    /// Writes a shot whose account went away between the shutter and its bytes arriving, for that
    /// account's replay (`restorePendingCaptures`), without uploading it. Marked in flight for the
    /// length of the write like every other queue writer: recovery running at the same moment (the
    /// same account's session coming straight back) would otherwise read the half-written entry
    /// as empty and prune it from under the write, losing the shot with nothing in the retry list
    /// (review 2026-11-17).
    func keepForReplay(_ meta: PendingCapture, raw: Data) async {
        beginInFlight(meta.id)
        defer { endInFlight(meta.id) }
        let queueStore = captureQueueStore
        _ = await Task.detached(priority: .userInitiated) { await queueStore.save(meta, raw: raw) }.value
    }

    /// Drops everything cached for the previous account. Called on `flimAccountDidChange`.
    /// Clears memory only. The pending files stay on disk under their own account's folder, so
    /// signing back in returns your unsent captures instead of finding them deleted.
    func resetForAccountChange() {
        loadedPhotos = []
        loadedPhotosSession &+= 1
        hasMore = true
        photoCursor = nil
        failedUploads = []
        deletedPhotoIds = []
        uploadError = nil
        isUploading = false
        pendingCaptureCount = 0   // queued shots belong to the previous account; see enqueueCapture
        isLoading = false
        suggestedEmojiByPhoto = [:]
        emojiBackfillAttempted = []
    }

    // MARK: - Capture & Upload

    /// Enqueues a captured frame to be processed with the chosen film look and uploaded.
    /// Shots are handled strictly one-at-a-time; `onFinish` runs after a successful save.
    ///
    /// - Parameter knownRevealAt: the caller's already-loaded `Roll.revealAt` for `rollId`, if
    ///   any (see `developDate(forRoll:knownRevealAt:)`); passed straight through, unused for
    ///   personal shots.
    /// - Parameter previewAspect: the live viewfinder's measured aspect at capture time
    ///   (`CameraViewModel.previewAspectRatio`). This is what the shot is CROPPED against, as of
    ///   2026-09-21: the crop used to run inside the camera's capture callback, and it moved here
    ///   so the capture is decoded once for the crop, the grade and the classifier together
    ///   instead of once each. Subject to the plausibility band below, and still logged in DEBUG
    ///   alongside the processed image's own pixel aspect when that deviates from
    ///   `FlimTheme.frameAspect`, so an off-aspect capture (see the roll viewer's own per-photo
    ///   log) can be traced back to whether the crop ran at all, or ran against a measurement
    ///   that was itself off.
    func enqueueCapture(rawData: Data, stock: FilmStock, userId: UUID, rollId: UUID?,
                        knownRevealAt: Date? = nil,
                        previewAspect: CGFloat? = nil,
                        capturedAt: Date = .now,
                        photoId: UUID = UUID(),
                        alreadyQueued: Bool = false,
                        onFinish: @escaping (Photo) async -> Void) {
        enqueueCapture(loadRaw: { rawData }, stock: stock, userId: userId, rollId: rollId,
                       knownRevealAt: knownRevealAt, previewAspect: previewAspect,
                       capturedAt: capturedAt, photoId: photoId, alreadyQueued: alreadyQueued,
                       onFinish: onFinish)
    }

    /// The same, with the shot's bytes read by `loadRaw` rather than held (2026-09-26). The
    /// camera passes the bytes it already has; a crash replay (`restorePendingCaptures`) passes
    /// a read from the queue on disk, called only at the shot's turn. Before this, a replay read
    /// every waiting shot's file up front and each queued task held its copy until its turn, so
    /// forty frames shot offline meant forty compressed captures in memory at launch. `nil` means
    /// the bytes are gone from disk; the shot is skipped and its entry is left for the next
    /// launch's recovery plan to settle.
    func enqueueCapture(loadRaw: @escaping @Sendable () async -> Data?,
                        stock: FilmStock, userId: UUID, rollId: UUID?,
                        knownRevealAt: Date? = nil,
                        previewAspect: CGFloat? = nil,
                        capturedAt: Date = .now,
                        photoId: UUID = UUID(),
                        alreadyQueued: Bool = false,
                        onFinish: @escaping (Photo) async -> Void) {
        // To disk first (1.5.3): the raw bytes and the facts needed to redo this shot, written
        // before it waits its turn behind earlier shots. A kill while it is in line no longer
        // loses it; `restorePendingCaptures` replays it on the next launch with this capture
        // time. `alreadyQueued` is that replay, whose files are already there.
        let meta = PendingCapture(id: photoId, userId: userId, rollId: rollId, capturedAt: capturedAt,
                                  stockId: stock.id, knownRevealAt: knownRevealAt,
                                  previewAspect: previewAspect)
        // Marked in flight before the bytes can reach the disk, so launch recovery, reading the
        // queue at the same moment, never finds this shot there without also finding it here.
        // Released when this shot's pipeline run ends, whichever way it ends.
        beginInFlight(photoId)
        let queueStore = captureQueueStore
        // The camera's own bytes go to disk NOW, before the decode below, so a kill during the
        // decode, crop or grade still finds the shot on the next launch. The queue holds the raw
        // capture, never a cropped copy: the crop is recomputed on replay from `previewAspect`.
        let saved: Task<Bool, Never> = Task.detached(priority: .userInitiated) {
            if alreadyQueued { return true }
            guard let rawData = await loadRaw() else { return false }
            return await queueStore.save(meta, raw: rawData)
        }

        // The capture, decoded exactly once, for everything downstream: the grade, the durable
        // copy on disk, and the on-device classifier. This runs HERE rather than in the camera's
        // capture callback (where the crop used to live) so the shutter is free the moment
        // AVFoundation hands the bytes over, and the one decode replaces three.
        //
        // The plausibility policy is applied here, at the point the viewfinder's measurement is
        // read, exactly as it was when the callback owned the crop: a target outside the band did
        // not come from the 3:4 box, so the shot is left uncropped rather than having 40% of its
        // width thrown away (`CapturedPhotoCropper.plausibleTargetAspectRange`).
        //
        // `bytes` is the shot as every fallback path uses it (the upload when the grade fails,
        // the classifier when the frame is unavailable): the cropped q0.95 JPEG when the crop
        // actually trimmed something, otherwise the camera's own untouched bytes. It no longer
        // goes to disk; the queue has the raw bytes already.
        //
        // The decode does NOT start here. It starts inside the pipeline task below, once this
        // shot's turn has come (2026-09-26): a decoded full-resolution frame is roughly 48 MB, and
        // starting it at enqueue meant every shot waiting in line held one. A burst, or a launch
        // replaying every shot a crash left on disk (`restorePendingCaptures` enqueues them all
        // at once), multiplied that by the length of the queue and could run the app out of
        // memory, which on replay is a crash loop. Only the compressed bytes wait in line now.
        // The shutter is still free: this function only enqueues, and the decode still runs off
        // the main actor in its own detached task.
        let prepare: @Sendable () async -> PreparedCapture? = {
            guard let rawData = await loadRaw() else { return nil }
            return await Task.detached(priority: .userInitiated) { () -> PreparedCapture in
                let target = previewAspect.flatMap {
                    CapturedPhotoCropper.isPlausibleTargetAspect($0) ? $0 : nil
                }
                guard let frame = CapturedPhotoCropper.prepare(from: rawData, targetAspectRatio: target)
                else { return PreparedCapture(frame: nil, bytes: rawData) }
                guard frame.didCrop,
                      let jpeg = CapturedPhotoCropper.jpegData(from: frame)
                else { return PreparedCapture(frame: frame, bytes: rawData) }
                return PreparedCapture(frame: frame, bytes: jpeg)
            }.value
        }
        Task { [weak self] in
            // Say so if the phone could not keep the shot: it is only in memory until it uploads.
            if await !saved.value, let self {
                self.localSaveFailed = true
            }
        }
        // The account that owns this shot, fixed NOW, before the shot waits its turn. A queued
        // shot from account A must never run under account B: it would fail B's storage
        // authorization and then land A's image bytes in B's retry list. The files stay on disk
        // under A's folder and replay when A signs back in (`restorePendingCaptures`).
        let epoch = AccountEpoch.current
        pendingCaptureCount += 1
        let previous = pipeline
        pipeline = Task {
            defer { endInFlight(photoId) }
            // Held for this shot's whole run, its wait in line included. `captureAndUpload` takes
            // its own, but only once the shot's turn comes: when the shot ahead of it finished and
            // released ITS assertion, nothing was held while this one decoded and graded, so a
            // phone locked mid-burst suspended the rest of the queue until it was opened again.
            let keepAlive = BackgroundKeepAlive.begin("capture pipeline")
            defer { BackgroundKeepAlive.end(keepAlive) }
            let queuedAt = ContinuousClock.now
            _ = await saved.value
            await previous?.value
            guard AccountEpoch.isCurrent(epoch) else {
                Self.captureLog.info("capture left in the queue on disk: the account changed while it waited")
                return
            }

            // Timed in three parts, because "a photo takes a while to appear" has three possible
            // causes with three different fixes, and guessing between them is how you optimise
            // the wrong one. `waited` is time spent queued behind earlier shots in a burst,
            // `filtered` is the Core Image graph at full sensor resolution, `uploaded` is the
            // three storage writes plus the row insert. `filtered` includes this shot's decode
            // and crop, which run here, at its turn, rather than while it waited. Read with:
            //   log stream --predicate 'subsystem == "com.flim.app"' --info
            let startedAt = ContinuousClock.now
            // A processing failure falls back to the untouched capture bytes, which are always
            // JPEG (`CapturedPhotoCropper`'s own re-encode, or the camera's own output if no crop
            // was needed), matching the pipeline's own JPEG output. `graded` carries the SAME
            // pixels the master was encoded from (see `gradeForCapture`), so `captureAndUpload`
            // can thread them straight into the thumb/feed renditions instead of re-decoding the
            // master JPEG a second time.
            guard let capture = await prepare() else {
                Self.captureLog.error("a queued shot's bytes were gone at its turn; left for the next launch's recovery")
                pendingCaptureCount = max(0, pendingCaptureCount - 1)
                if pendingCaptureCount == 0 { localSaveFailed = false }
                return
            }
            let (processed, graded) = await Self.gradeForCapture(frame: capture.frame,
                                                                 bytes: capture.bytes, stock: stock)
            // Classify NOW, off the same pixels, and let go of them. The suggestion cannot be
            // written until the row exists, which is after the upload, and holding a decoded 12MP
            // frame for the length of an upload is roughly 48 MB pinned on a slow network. So the
            // frame's life ends here: `takeFrame` hands it to this one task and clears it, and the
            // bitmap is freed as soon as Vision is done with it. The same discipline
            // `uploadRenditions` already applies to the graded bitmap.
            let classification: Task<[String], Never>? = capture.takeFrame().map { frame in
                Task.detached(priority: .utility) { EmojiSuggestion.classify(frame.image) }
            }
            #if DEBUG
            Self.logCaptureAspectIfMismatched(processed: processed, graded: graded, previewAspect: previewAspect)
            #endif
            let filteredAt = ContinuousClock.now

            guard AccountEpoch.isCurrent(epoch) else { return }
            let photo = await captureAndUpload(imageData: processed, userId: userId, rollId: rollId,
                                               gradedImage: graded, knownRevealAt: knownRevealAt,
                                               queued: meta, epoch: epoch)
            guard AccountEpoch.isCurrent(epoch) else { return }
            pendingCaptureCount = max(0, pendingCaptureCount - 1)
            if pendingCaptureCount == 0 { localSaveFailed = false }   // everything in line has landed or is durable
            let finishedAt = ContinuousClock.now

            let waited = Self.seconds(queuedAt.duration(to: startedAt))
            let filtering = Self.seconds(startedAt.duration(to: filteredAt))
            let uploading = Self.seconds(filteredAt.duration(to: finishedAt))
            Self.captureLog.info(
                "capture waited=\(waited, privacy: .public)s filtered=\(filtering, privacy: .public)s uploaded=\(uploading, privacy: .public)s ok=\(photo != nil, privacy: .public)"
            )

            if let photo {
                // Fire-and-forget, on the UNGRADED capture (not `processed`, see
                // `EmojiSuggestion`'s own doc for why), and only once the row exists so it has
                // something to attach a suggestion to. The classification itself already ran, on
                // the same pixels the master was graded from, decoded once at the top of this
                // pipeline: this only writes the answer. The byte form is the fallback for a
                // capture that could not be decoded, which is also a capture that did not grade. Placed after the row lands and before `onFinish`, same spot as
                // `Activation.log(.firstShot)` inside `captureAndUpload`: nothing here is awaited,
                // so it can never delay the capture this photo belongs to.
                //
                // `onWritten` patches `suggestedEmojiByPhoto` the moment the classifier's write
                // actually lands, so a screen that read this exact photo moments too early (before
                // classification finished) self-heals immediately instead of waiting out
                // `negativeCacheTTL`. See `suggestedEmojiByPhoto`'s own doc for why both this and
                // the TTL exist together.
                let epoch = AccountEpoch.current
                let written: @MainActor ([String]) -> Void = { [weak self] emoji in
                    self?.noteSuggestionWritten(photoId: photo.id, emoji: emoji, epoch: epoch)
                }
                if let classification {
                    EmojiSuggestion.suggest(classification: classification, photoId: photo.id,
                                            onWritten: written)
                } else {
                    EmojiSuggestion.suggest(rawData: capture.bytes, photoId: photo.id, onWritten: written)
                }
                await onFinish(photo)
            }
        }
    }

    /// One shot on its way through the capture pipeline: the bytes that go to disk, and the
    /// decoded frame that the grade and the classifier share.
    ///
    /// A class, and mutable, for one reason: the frame has to be RELEASABLE before the pipeline
    /// task that carries it finishes. A tuple or a struct would be stored inside the `Task` that
    /// produced it and pinned for as long as anything references that task, which on this path is
    /// the whole capture, upload included. `takeFrame()` is what ends its life, and it is called
    /// the moment the grade and the classification have the pixels they need.
    ///
    /// `bytes` is immutable and is what the durable copy and every fallback use; `frame` is
    /// touched only by the pipeline task, in order, which is what makes the unchecked conformance
    /// honest rather than a wish.
    private final class PreparedCapture: @unchecked Sendable {
        private(set) var frame: CapturedPhotoCropper.Prepared?
        let bytes: Data

        init(frame: CapturedPhotoCropper.Prepared?, bytes: Data) {
            self.frame = frame
            self.bytes = bytes
        }

        /// The frame, once, after which this holds no bitmap.
        func takeFrame() -> CapturedPhotoCropper.Prepared? {
            defer { frame = nil }
            return frame
        }
    }

    /// Grades a capture once and returns both the encoded master bytes and the graded pixels
    /// behind them, so the caller can encode the thumb/feed renditions from those SAME pixels
    /// instead of re-decoding the master JPEG a second time (see `uploadRenditions`'s own doc for
    /// what that used to cost: worse quality AND larger files, at once).
    ///
    /// Mirrors `InstantFilmProcessor.process`'s own non-calibration branch exactly, `gradedPixels`
    /// then `encodeImage` at `fullEncoding`, so from the same input the master bytes this produces
    /// are byte-identical to what `process` would have produced. Nothing about the master's
    /// quality, dimensions, or encoding changes here, only what gets handed onward alongside it.
    ///
    /// The overload below grades from the capture's already-decoded pixels instead of from bytes.
    /// That is the same grade on a cleaner input, not a different grade: what it skips is the
    /// q0.95 JPEG generation the crop used to put between the sensor and the pipeline.
    ///
    /// The Film Lab calibration path (`neutralCaptureKey`, TestFlight-only) stays on the ORIGINAL
    /// `process` entry point instead: it deliberately returns an UNGRADED image, so there is no
    /// graded CGImage to share with the renditions at all. Taking the fast path here anyway would
    /// silently re-grade what calibration needs to stay neutral, invalidating the calibration
    /// captures without a single visible symptom.
    ///
    /// A processing failure falls back to the untouched capture bytes with no graded image
    /// returned, same as `process`'s own documented fallback; the caller then re-derives the
    /// renditions from those raw bytes exactly as it always has.
    ///
    /// Off the main actor, like `process` itself: this runs the same full-resolution Core Image
    /// graph.
    ///
    /// Not `private`: same reasoning as `isRollDevelopedRefusal`/`developDate` below, this is
    /// deterministic given its inputs and the `neutralCaptureKey` default, which is what makes the
    /// calibration branch above directly testable without a live capture.
    nonisolated static func gradeForCapture(rawData: Data, stock: FilmStock) async -> (data: Data, graded: CGImage?) {
        await gradeForCapture(frame: nil, bytes: rawData, stock: stock)
    }

    /// The same thing from an already-decoded capture (`CapturedPhotoCropper.prepare`), which is
    /// what the shutter has.
    ///
    /// `bytes` is still required and is not redundant: it is the calibration branch's input, the
    /// fallback when grading fails, and the only thing either of those can be. `frame` being nil
    /// means the capture could not be decoded at all, and the byte path runs exactly as before.
    ///
    /// The flash gate moves with the pixels: a `CGImage` has no EXIF, so the tag read off the
    /// original bytes during `prepare` is passed in explicitly. Absent counts as did-not-fire,
    /// the same fail-closed rule `InstantFilmProcessor.flashFired` documents.
    nonisolated static func gradeForCapture(frame: CapturedPhotoCropper.Prepared?, bytes: Data,
                                            stock: FilmStock) async -> (data: Data, graded: CGImage?) {
        if UserDefaults.standard.bool(forKey: InstantFilmProcessor.neutralCaptureKey), !AppInfo.isAppStore {
            let data = await InstantFilmProcessor.process(bytes, stock: stock)?.data ?? bytes
            return (data, nil)
        }
        return await Task.detached(priority: .userInitiated) { () -> (Data, CGImage?) in
            let cg: CGImage?
            if let frame {
                cg = InstantFilmProcessor.gradedPixels(frame.image, stock: stock,
                                                       flashFired: frame.exifFlash.map { $0 & 1 == 1 } ?? false)
            } else {
                cg = InstantFilmProcessor.gradedPixels(bytes, stock: stock)
            }
            guard let cg, let master = InstantFilmProcessor.encodeImage(cg, InstantFilmProcessor.fullEncoding)
            else { return (bytes, nil) }
            return (master.data, cg)
        }.value
    }

    private static let captureLog = Logger(subsystem: "com.flim.app", category: "capture")
    private static let errorLog = Logger(subsystem: "com.flim.app", category: "photos")

    #if DEBUG
    /// DEBUG-only: names an off-aspect capture the moment it's processed, before it ever reaches
    /// Storage, so an owner report of a photo with visible letterboxing in the roll viewer
    /// (`PhotoPagerView`'s own decode-time log) can be traced back to the capture that produced
    /// it, and to whether the crop ran against a plausible preview measurement at all. Pixel size
    /// comes from `graded` when grading succeeded (the common path); falls back to reading
    /// `processed`'s own header (no full decode) for the rare cases with no graded image, the
    /// Film Lab calibration branch and a grading failure.
    private static func logCaptureAspectIfMismatched(processed: Data, graded: CGImage?, previewAspect: CGFloat?) {
        let size: CGSize?
        if let graded {
            size = CGSize(width: graded.width, height: graded.height)
        } else if let source = CGImageSourceCreateWithData(processed as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
                  let h = props[kCGImagePropertyPixelHeight] as? CGFloat {
            size = CGSize(width: w, height: h)
        } else {
            size = nil
        }
        guard let size, aspectDeviatesFromFrame(width: size.width, height: size.height) else { return }
        let aspect = size.height > 0 ? size.width / size.height : 0
        let previewText = previewAspect.map { String(format: "%.4f", $0) } ?? "unknown"
        captureLog.info(
            "capture aspect mismatch: \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public) aspect=\(aspect, privacy: .public) expected=\(FlimTheme.frameAspect, privacy: .public) previewAspect=\(previewText, privacy: .public)"
        )
    }
    #endif

    /// `Duration` to seconds. `.seconds` is a static factory on Duration, not a read accessor,
    /// so the components have to be recombined by hand.
    private static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// - Parameter retryOf: the queued record being retried, if this call came from
    ///   `retryFailedUploads` rather than a fresh shutter press. When it carries a `photoId` (see
    ///   `FailedUpload`), this attempt reuses that SAME id and Storage path instead of minting a
    ///   new one, so a row-insert failure after a successful upload can be retried without
    ///   stranding the bytes that already made it to Storage.
    /// - Parameter gradedImage: the graded pixels `imageData` was encoded from, when the caller
    ///   has them (a fresh shutter press, via `gradeForCapture`). Threaded into `uploadRenditions`
    ///   so the thumb/feed renditions encode from these SAME pixels instead of re-decoding
    ///   `imageData`. `nil` on every retry path (`retryFailedUploads`, `restoreFailedUploads`):
    ///   only the encoded bytes survive a queued capture on disk, never the decoded pixels, so
    ///   those calls fall back to `uploadRenditions`'s own imageData-based path, same as today.
    @discardableResult
    func captureAndUpload(imageData: Data, userId: UUID, rollId: UUID?,
                          retryOf pending: FailedUpload? = nil,
                          gradedImage: CGImage? = nil,
                          knownRevealAt: Date? = nil,
                          queued: PendingCapture? = nil,
                          epoch: Int? = nil) async -> Photo? {
        // Locking the phone right after the shutter must not freeze the upload mid-flight; see
        // BackgroundKeepAlive. Released whichever way this returns.
        let keepAlive = BackgroundKeepAlive.begin("capture upload")
        defer { BackgroundKeepAlive.end(keepAlive) }
        // A capture makes two round trips (storage upload, then the row insert) before inserting
        // into the shared list. Same class as createRoll: an INSERT of new content, so a
        // completion that outlives its account would splice the departing account's photo into
        // the new account's Darkroom grid.
        // The caller's epoch when it queued the shot (see `enqueueCapture`), else now.
        let epoch = epoch ?? AccountEpoch.current
        await MainActor.run { isUploading = true; uploadError = nil }

        let photoId = pending?.photoId ?? queued?.id ?? UUID()
        // Sniffed from the actual bytes, not assumed. Every rendition we produce is JPEG today
        // (`InstantFilmProcessor.EncodeSpec` records why), so this reads .jpeg in practice, but
        // this is the one place the pipeline's output and the untouched-capture fallback
        // converge, so labelling from the bytes is what keeps a future format change from
        // silently uploading one format under another's content type.
        let format = InstantFilmProcessor.detectedEncoding(of: imageData)
        // Lowercased to match Postgres `auth.uid()::text` (lowercase) in the storage RLS
        // policy, Swift's uuidString is uppercase, which would 403 the upload otherwise.
        let path = pending?.storagePath
            ?? "\(userId.uuidString.lowercased())/\(photoId.uuidString.lowercased()).\(format.pathExtension)"
        let developsAt = await developDate(forRoll: rollId, knownRevealAt: knownRevealAt)
        let capturedAt = pending?.capturedAt ?? queued?.capturedAt ?? .now

        // Burst analysis: only for a FRESH capture (`pending == nil`). A retry reuses whatever
        // THIS capture already computed the first time (`pending.burstGroup`/`.sharpness`), never
        // recomputes: `BurstDetector`'s ring only ever compares a capture against the MOST RECENT
        // prior one in the same stream, and a failed upload can retry long after that ring has
        // moved on to captures with nothing to do with this one, sometimes a full relaunch later.
        //
        // `async let` starts this eagerly, so it overlaps the Storage upload below instead of
        // stacking in front of it, the "alongside the upload" half of the capture-pass contract.
        // It's still awaited BEFORE the row insert (below), because `burst_group`/`sharpness` have
        // to be in that exact payload, not patched on afterwards.
        async let burstTask: BurstDetector.Decision = { () async -> BurstDetector.Decision in
            if let pending {
                return BurstDetector.Decision(group: pending.burstGroup, sharpness: pending.sharpness, patchEarlier: nil,
                                              quality: pending.quality, phash: pending.phash, isMiss: pending.isMiss ?? false)
            }
            return await BurstDetector.shared.analyze(
                photoId: photoId, userId: userId, streamKey: BurstDetector.streamKey(rollId: rollId),
                takenAt: capturedAt, image: gradedImage)
        }()

        // Written to disk BEFORE the upload even starts, not only once it has failed. Without
        // this, killing the app between the storage upload succeeding and the row insert landing
        // loses the photo outright: the bytes sit in Storage, nothing local remembers them, and
        // the account never gets a row for them. `restoreFailedUploads` picks this back up on the
        // next launch exactly like any other queued capture.
        //
        // Off the main actor for the same reason the old failure-only write was: this is a
        // full-resolution JPEG, and captures are chained one-at-a-time (see `pipeline`), so a slow
        // write here delays every shot behind it in a burst. Removed again below once the row
        // actually exists, so the common case leaves nothing behind but a brief on-disk copy no
        // UI ever surfaces.
        //
        // Written WITHOUT the burst analysis above, deliberately: waiting on it here would cancel
        // out the whole point of starting it concurrently with the upload. `record` is patched
        // with the resolved values just before the insert, below, so any retry queued AFTER that
        // point (same session) still carries them; only a crash in the narrow window before then
        // loses the grouping, never the photograph itself.
        var record = FailedUpload(id: photoId, data: imageData, userId: userId, rollId: rollId,
                                  capturedAt: capturedAt, photoId: photoId, storagePath: path)
        let store = failedUploadStore
        let persisted = await Task.detached(priority: .utility) { await store.save(record) }.value
        // The processed copy is the durable one from here; the manifest says so, so a launch
        // after a crash retries the upload instead of grading the raw a second time.
        if persisted { await captureQueueStore.markProcessed(id: photoId, userId: userId) }

        do {
            // `upsert: true` makes this idempotent: a retry that reused `pending`'s id/path
            // overwrites the SAME object instead of a fresh upload landing next to an orphan no
            // row will ever name.
            try await supabase.storage
                .from("photos")
                .upload(path, data: imageData,
                       options: FileOptions(cacheControl: Self.immutableCacheControl,
                                            contentType: format.contentType, upsert: true))

            // The photo EXISTS once the full image and its row are in. The thumbnail and feed
            // renditions follow in the background and patch the row when they land.
            //
            // All three uploads used to have to finish before the photo existed at all, so the
            // shot the user was waiting on carried roughly 3x the bytes at exactly the moment
            // they were waiting, and a network that died between the second and third upload
            // failed the WHOLE capture and queued a full retry of work that had already
            // succeeded. Both rendition columns are nullable and fall back to the full image
            // (that's how pre-rendition photos still display), so a photo with neither is a
            // supported state rather than a broken one, it just costs more egress until the
            // patch lands.
            let burst = await burstTask
            // Folded back into `record` so a same-session retry (queued below, or by
            // `retryFailedUploads` later in this launch) carries this exact capture's own
            // grouping instead of the burst-free snapshot written to disk above.
            record = FailedUpload(id: record.id, data: record.data, userId: record.userId, rollId: record.rollId,
                                  capturedAt: record.capturedAt, photoId: record.photoId, storagePath: record.storagePath,
                                  burstGroup: burst.group, sharpness: burst.sharpness,
                                  quality: burst.quality, phash: burst.phash, isMiss: burst.isMiss)
            // The disk copy carries the analysis too, so a retry after a relaunch inserts the
            // numbers this capture actually scored (the first sidecar above predates them).
            if persisted { _ = await Task.detached(priority: .utility) { [record] in await store.save(record) }.value }
            // This capture is the SECOND frame of a fresh pair: the earlier frame's row already
            // exists (it inserted before this one) and only just learned its group. Patched HERE,
            // as soon as the verdict is known and whatever happens to this capture's own insert:
            // a group of one on the earlier frame is harmless, while a patch that waited for
            // success was dropped for good by any failure below (nightly review, 2026-09-05).
            // One UPDATE, its own row only, best-effort, fire-and-forget.
            Self.patchEarlierBurstGroup(burst.patchEarlier)
            // Deleted while this upload was in flight. The retry loop checks before it starts,
            // but the Storage upload and the burst wait above are long enough for a delete to
            // land in between, and the insert below would then put the photo back (audit DS-1).
            if deletedPhotoIds.contains(photoId) {
                await discardDeletedUpload(photoId: photoId, userId: userId, path: path, rowInserted: false, epoch: epoch)
                return nil
            }
            let payload = InsertPhoto(
                id: photoId,
                userId: userId,
                rollId: rollId,
                storagePath: path,
                thumbPath: nil,
                feedPath: nil,
                developsAt: developsAt,
                // Roll shots skip the deck; personal instants start unsorted for triage.
                isSorted: rollId != nil,
                burstGroup: burst.group,
                sharpness: burst.sharpness,
                quality: burst.quality,
                phash: burst.phash,
                isMiss: burst.isMiss,
                takenAt: record.capturedAt
            )

            let inserted: Photo
            do {
                inserted = try await supabase
                    .from("photos")
                    .insert(payload)
                    .select()
                    .single()
                    .execute()
                    .value
            } catch let error as PostgrestError where error.code == "23505" && Self.isDuplicatePhotoId(error) {
                // A row with this id already exists. Since `photoId` is only ever reused from a
                // PRIOR attempt at this exact capture (never freshly minted for a different one),
                // this means that earlier insert actually landed and we simply never saw the
                // response, e.g. the app was killed right after. Not a real failure, so fetch the
                // row that is already there instead of queueing a retry that would just collide
                // again forever.
                guard let existing: Photo = try? await supabase
                    .from("photos")
                    .select()
                    .eq("id", value: photoId.uuidString)
                    .single()
                    .execute()
                    .value
                else {
                    // The re-fetch itself failed, e.g. the network dropped again right here. That
                    // is NOT the same as "the row never landed": the 23505 above already proved a
                    // row exists (or did a moment ago), so we know FOR CERTAIN the object at
                    // `path` may still be exactly what that row names. The outer `catch` below
                    // deletes that object on the assumption the insert never landed, which would
                    // be true for every other error but is proven false here, so this returns
                    // directly rather than falling into it. Nothing is lost: the disk sidecar
                    // stays, and the next retry's `upsert` either overwrites live bytes with the
                    // same live bytes (harmless) or restores ones that truly went missing.
                    //
                    // This guard is only a fast path (skip the call entirely when already
                    // obviously stale); `queueForRetry` re-checks the epoch itself, right before
                    // the append, since entering that `async` function is itself an `await` this
                    // guard cannot see past.
                    guard AccountEpoch.isCurrent(epoch) else { return nil }
                    await queueForRetry(error, record: record, rollId: rollId, persisted: persisted, epoch: epoch)
                    return nil
                }
                inserted = existing
            }
            // And while the insert itself was in flight: the delete removed the old row, then
            // this insert made a new one. Take it back out rather than leave it for every member.
            if deletedPhotoIds.contains(photoId) {
                await discardDeletedUpload(photoId: photoId, userId: userId, path: path, rowInserted: true, epoch: epoch)
                return nil
            }

            // The row exists now, under whichever account captured it, independent of whether
            // that account is still the current one below.
            // Seeds the raw-bytes cache with the master JPEG under its OWN storage path, the same
            // key `DiskImageCache.loadRaw`/`saveRaw` use everywhere else. Unconditional, not gated
            // on the camera-roll auto-save toggle: this cache backs every existing share/save path
            // too, and it's a bounded 200MB LRU, so seeding it here just means a save later (this
            // photo develops and either the sort deck or `CameraRollAutoSave.sweep` wants its
            // bytes) skips a redundant re-download of exactly what's already in hand. Fire-and-
            // forget, like every other `saveRaw` call site.
            DiskImageCache.saveRaw(imageData, path: path)
            // Every successful capture, not just the first ever: the server dedupes by
            // (user, event), so this is what makes "first shot" correct without a local flag.
            Activation.log(.firstShot)
            // A new frame is the other thing that changes the tile. Fires on every capture, not
            // just the first: `Activation.log` dedupes server-side, this deliberately does not.
            WidgetSync.refresh()
            // And the lock-screen card, which carries its own shot count. It was only ever
            // re-synced from the Rolls list, so shooting into a roll left the card reading "no
            // shots yet" until that tab was next visited. The card is on screen precisely when
            // the app is not, which is when it is most wrong.
            if let rollId { scheduleRollActivitySync(rollId: rollId) }
            Usage.log(.photoCaptured)

            // The photo is still returned and its renditions still upload: it exists server-side
            // under the account that took it, and abandoning that work would lose a real photo.
            // Only the shared list is left alone.
            //
            // Fast path only: skips the extra rendition-upload/return work below when already
            // obviously stale. Does NOT by itself prove the epoch is still current by the time the
            // write below runs, `await MainActor.run` is itself a suspension this guard cannot see
            // past, so the closure re-checks with no `await` between that check and the writes it
            // guards, same discipline as `captureAsPersonalFallback`.
            guard AccountEpoch.isCurrent(epoch) else {
                uploadRenditions(photoId: photoId, userId: userId, imageData: imageData, gradedImage: gradedImage)
                return inserted
            }
            await MainActor.run {
                guard AccountEpoch.isCurrent(epoch) else { return }
                loadedPhotos = Self.insertingLanded(inserted, into: loadedPhotos)
                isUploading = false
            }
            uploadRenditions(photoId: photoId, userId: userId, imageData: imageData, gradedImage: gradedImage)
            return inserted
        } catch {
            // A failed upload belongs to the account that attempted it. Queueing its retry under
            // a different account would re-upload one person's photo as another's. The disk copy
            // written above stays right where it is, under this account's own folder, and
            // `restoreFailedUploads` will find it if this account signs back in.
            //
            // Only a fast path: skips the delete attempt below when already obviously stale, but
            // does NOT by itself prove the epoch is still current by the time `queueForRetry`
            // actually appends, since the delete is itself an `await` this guard cannot see past.
            guard AccountEpoch.isCurrent(epoch) else { return nil }

            // A roll can develop during the round trip: the INSERT policy refuses any further
            // photo once `is_roll_developed(roll_id)` is true, and that never reverses. Queueing
            // this for the ordinary retry below would fail it identically forever, permanently
            // pinning the Retry pill at N with nothing the user can do about it. Fall back to
            // saving the shot as a personal instant instead of leaving it stuck; see
            // `captureAsPersonalFallback`.
            //
            // Detected by `isRollDevelopedRefusal`, the same test `queueForRetry`'s own message
            // uses, so a network error (or any other insert failure) falls straight through to
            // the unchanged retry queue below. Reaching this branch also already proves the
            // Storage upload above succeeded: 42501 is a `PostgrestError`, thrown only by the
            // insert, never by the Storage client, so the bytes at `path` are guaranteed to still
            // be there right now, before the best-effort delete a few lines down would otherwise
            // remove them.
            if Self.isRollDevelopedRefusal(rollId: rollId, error: error) {
                return await captureAsPersonalFallback(
                    photoId: photoId, userId: userId, path: path, imageData: imageData,
                    record: record, rollId: rollId, persisted: persisted, epoch: epoch,
                    gradedImage: gradedImage, burst: await burstTask
                )
            }

            // The row never landed here: this is either the Storage upload itself failing (no
            // insert was ever attempted) or the insert failing with something OTHER than 23505
            // (23505's own ambiguous case returns above, before reaching this catch, precisely so
            // it never runs this delete). Best-effort delete the object just written rather than
            // leave it sitting in Storage, unreferenced by any row, until (if ever) this id gets
            // retried. If the delete itself fails, the next retry's `upsert` above still
            // overwrites the same path, so nothing is duplicated either way.
            // A failed insert and a lost response look identical from here, and only one of
            // them is safe to clean up after. The row is asked about before the object is
            // touched: if it exists, the insert landed and this is a success with a slow reply;
            // if the question itself cannot be answered (the same outage that lost the reply),
            // nothing is deleted and the retry path decides later, where a duplicate-key answer
            // means "already there". Only a positive "no row" earns the delete. Before this,
            // a timeout after a committed insert deleted the master and left the row pointing
            // at nothing, and recovery then discarded the local copy as already uploaded.
            let rowExists: Bool? = await Self.photoRowExists(photoId, supabase: supabase)
            if rowExists == true, let landed: Photo = try? await supabase
                .from("photos").select().eq("id", value: photoId.uuidString).single().execute().value {
                DiskImageCache.saveRaw(imageData, path: path)
                await MainActor.run {
                    guard AccountEpoch.isCurrent(epoch) else { return }
                    loadedPhotos = Self.insertingLanded(landed, into: loadedPhotos)
                    isUploading = false
                }
                uploadRenditions(photoId: photoId, userId: userId, imageData: imageData, gradedImage: gradedImage)
                return landed
            }
            if Self.shouldDeleteUploadedOriginal(rowExists: rowExists) {
                _ = try? await supabase.storage.from("photos").remove(paths: [path])
            }

            await queueForRetry(error, record: record, rollId: rollId, persisted: persisted, epoch: epoch)
            return nil
        }
    }

    /// Whether a capture's uploaded original may be removed from Storage after its row insert
    /// failed. Only a definite "no such row" (`false`) earns the delete. `true` means the insert
    /// landed and only its reply was lost, and `nil` means the question itself could not be
    /// answered: both keep the bytes, and the retry settles it later. Shared by the ordinary
    /// catch and the personal fallback's, which used to delete unconditionally and so could take
    /// the master out from under a row that had committed (audit C-1, 1.6.1).
    nonisolated static func shouldDeleteUploadedOriginal(rowExists: Bool?) -> Bool {
        rowExists == false
    }

    /// `list` with `photo` at the front, and no other copy of it. A shot can reach the grid from
    /// more than one path (its own run, a lost reply recovered by id, a retry), and each of them
    /// inserts at the top; this keeps the grid to one tile per photo whichever lands second.
    nonisolated static func insertingLanded(_ photo: Photo, into list: [Photo]) -> [Photo] {
        var result = list
        result.removeAll { $0.id == photo.id }
        result.insert(photo, at: 0)
        return result
    }

    /// Whether a `photos` row with this id exists: `true`/`false` from a definite answer, `nil`
    /// when the question could not be asked (offline, timeout). Callers must treat `nil` as
    /// "do nothing destructive".
    private static func photoRowExists(_ id: UUID, supabase: SupabaseClient) async -> Bool? {
        struct Row: Decodable { let id: UUID }
        guard let rows: [Row] = try? await supabase
            .from("photos").select("id").eq("id", value: id.uuidString).limit(1).execute().value
        else { return nil }
        return !rows.isEmpty
    }

    /// Re-homes a capture as a personal instant when its roll finished developing before the
    /// upload landed, instead of leaving it queued behind a retry that can never succeed (see the
    /// 42501 branch in `captureAndUpload`'s catch, the only caller). A personal insert
    /// (`rollId: nil`) skips the roll-developed check entirely, and `InsertPhoto`'s
    /// `isSorted: rollId != nil` then lands it UNSORTED, which is what puts it in front of the
    /// user in the sort deck (archive/publish/trash, with undo) rather than it just vanishing.
    ///
    /// Reuses `photoId`/`path` rather than minting new ones, and does NOT re-upload. The only
    /// caller reaches here after its own Storage upload to `path` already succeeded (that's the
    /// precondition checked at the call site), so the bytes this row is about to name are already
    /// sitting there; minting a fresh id would mean a second, redundant upload of the same bytes
    /// to a new path, and would leave the original object behind for nothing to ever clean up,
    /// since this path deliberately skips the generic catch's delete. This is what guarantees the
    /// row that lands never names missing bytes: it is the same row-after-upload ordering the rest
    /// of this function already uses, just with `rollId` swapped to nil before the insert.
    private func captureAsPersonalFallback(
        photoId: UUID, userId: UUID, path: String, imageData: Data,
        record: FailedUpload, rollId: UUID?, persisted: Bool, epoch: Int,
        gradedImage: CGImage? = nil, burst: BurstDetector.Decision = .none
    ) async -> Photo? {
        let payload = InsertPhoto(
            id: photoId, userId: userId, rollId: nil, storagePath: path,
            thumbPath: nil, feedPath: nil,
            developsAt: Self.developDate(rollId: nil, rollReveal: nil, now: .now,
                                         personalDelay: personalDevelopDelay, rollDelay: rollDevelopDelay),
            isSorted: false,
            burstGroup: burst.group, sharpness: burst.sharpness,
            quality: burst.quality, phash: burst.phash, isMiss: burst.isMiss,
            takenAt: record.capturedAt
        )
        do {
            let inserted: Photo = try await supabase
                .from("photos")
                .insert(payload)
                .select()
                .single()
                .execute()
                .value

            // The row exists now, independent of whether this account is still the current one
            // below, same reasoning as the ordinary success path above.
            // Same seed as the ordinary success path: `imageData` is the exact byte buffer already
            // sitting in Storage under `path` (uploaded before the primary insert refused), so the
            // re-homed shot's later save/share reads from disk instead of re-downloading.
            DiskImageCache.saveRaw(imageData, path: path)
            // This fallback insert and the ordinary success path above are mutually exclusive
            // outcomes of the SAME capture (this only runs from the catch branch after the
            // primary insert refused with a roll-developed error, see this function's own
            // header), never both, so logging here alongside the fallback's own `Activation.log`
            // cannot double-count a single capture the way logging at both unconditionally would.
            Activation.log(.firstShot)
            Usage.log(.photoCaptured)

            // Fast path only: skips the extra rendition-upload/return work below when already
            // obviously stale. Does NOT by itself prove the epoch is still current by the time the
            // write below runs, `await MainActor.run` is itself a suspension this guard cannot see
            // past, so the closure re-checks with no `await` between that check and the writes it
            // guards, same discipline as `queueForRetry`.
            guard AccountEpoch.isCurrent(epoch) else {
                uploadRenditions(photoId: photoId, userId: userId, imageData: imageData, gradedImage: gradedImage)
                return inserted
            }
            await MainActor.run {
                guard AccountEpoch.isCurrent(epoch) else { return }
                loadedPhotos = Self.insertingLanded(inserted, into: loadedPhotos)
                isUploading = false
                // Told once, right here, exactly when the fallback actually lands, an incrementing
                // counter rather than a message so a view watching for it fires again even if a
                // second fallback in a row would otherwise carry the identical copy (an `onChange`
                // on a String coalesces two equal values into one appearance).
                personalFallbackCount += 1
            }
            uploadRenditions(photoId: photoId, userId: userId, imageData: imageData, gradedImage: gradedImage)
            return inserted
        } catch {
            // The fallback insert itself failed, e.g. the network dropped again right here. Do not
            // lose the photo: fall back to the exact same queued-retry path any other insert
            // failure takes. `record` (unchanged, still naming the ORIGINAL roll) is what a future
            // retry reads, so it simply re-attempts this same fallback rather than the roll insert
            // itself, `is_roll_developed` never reverses, so retrying the roll again could only
            // 42501 again, and this function's own caller catches that on the very next retry,
            // same as it did this one.
            //
            // A failed insert and a lost reply look identical from here, exactly as in the
            // ordinary catch, and this one used to delete the original unconditionally: a
            // fallback row that committed with its reply lost was left naming nothing, and the
            // retry then found the row, rebuilt the renditions and cleared the local copy, so the
            // full-size photo was gone everywhere. The same rule now: ask first. The row is
            // there, so finish this as the success it was. No answer, so keep everything and let
            // the retry reconcile (it lands back here, and a duplicate id then reads as "there").
            // Only a definite "no row" earns the delete.
            let rowExists: Bool? = await Self.photoRowExists(photoId, supabase: supabase)
            if rowExists == true, let landed: Photo = try? await supabase
                .from("photos").select().eq("id", value: photoId.uuidString).single().execute().value {
                DiskImageCache.saveRaw(imageData, path: path)
                await MainActor.run {
                    guard AccountEpoch.isCurrent(epoch) else { return }
                    loadedPhotos = Self.insertingLanded(landed, into: loadedPhotos)
                    isUploading = false
                    personalFallbackCount += 1
                }
                uploadRenditions(photoId: photoId, userId: userId, imageData: imageData, gradedImage: gradedImage)
                return landed
            }
            if Self.shouldDeleteUploadedOriginal(rowExists: rowExists) {
                _ = try? await supabase.storage.from("photos").remove(paths: [path])
            }
            await queueForRetry(error, record: record, rollId: rollId, persisted: persisted, epoch: epoch)
            return nil
        }
    }

    /// Fires the one UPDATE a fresh burst pair needs: the SECOND frame's `analyze` call just
    /// minted a group for both itself (already in its own insert payload) and an earlier frame
    /// whose row was inserted before this pairing was known. `nil` on every capture except that
    /// exact one. Best-effort and fire-and-forget, matching every other post-insert patch in this
    /// file (`uploadRenditions`'s own thumb/feed patch): a dropped UPDATE here leaves one frame
    /// temporarily ungrouped, never a lost photograph, so it is not worth gating this capture's own
    /// success on, nor worth an `AccountEpoch` check, the target row's id already names a specific,
    /// already-inserted photo regardless of which account is current by the time this lands.
    private static func patchEarlierBurstGroup(_ patch: (photoId: UUID, group: UUID)?) {
        guard let patch else { return }
        struct Patch: Encodable { let burst_group: String }
        Task.detached(priority: .utility) {
            _ = try? await supabase.from("photos")
                .update(Patch(burst_group: patch.group.uuidString))
                .eq("id", value: patch.photoId.uuidString)
                .execute()
        }
    }

    /// Shared tail of a failed capture: sets the message and queues the retry. Split out because
    /// a capture can now fail from two places that must behave identically except for whether
    /// Storage gets a best-effort delete first (the caller does that, or doesn't, before calling
    /// this): the ordinary catch below, and the 23505 branch above it when ITS OWN recovery fetch
    /// can't confirm anything and must not risk deleting live bytes.
    ///
    /// - Parameter epoch: re-checked HERE, inside the same `MainActor.run` closure that performs
    ///   the append, not by the caller before calling this function. A caller's own guard can only
    ///   promise the epoch was current at that line; every `await` since (calling into this
    ///   `async` function is itself one, and so is the best-effort Storage delete a caller may run
    ///   first) is a window an account switch can land in. Checking again right here, with no
    ///   `await` between the check and the mutation it guards, is what actually closes it: this
    ///   array is shared, observable state the retry pill reads, an account switch splicing a
    ///   departing account's failed capture (raw image bytes included) into it is exactly the
    ///   cross-account leak `AccountEpoch` exists to prevent.
    private func queueForRetry(_ error: Error, record: FailedUpload, rollId: UUID?, persisted: Bool, epoch: Int) async {
        await MainActor.run {
            guard AccountEpoch.isCurrent(epoch) else { return }
            // A roll can develop during the round trip: the INSERT policy refuses any further
            // photo once `is_roll_developed(roll_id)` is true, and that never reverses. Say so
            // plainly rather than surface Postgres's row-level-security wording, which reads like
            // a bug rather than a roll that simply finished without this shot.
            //
            // In practice `captureAndUpload`'s own catch now intercepts this exact case before
            // ever calling here (see `captureAsPersonalFallback`), so this branch fires only if
            // the FALLBACK insert itself somehow also comes back 42501, which the fallback's own
            // `rollId: nil` payload should make impossible. Left in rather than removed: it is
            // still a correct, harmless description of the code if that assumption is ever wrong.
            // Unlike a feed page load, cancellation here isn't a no-op: `record` is appended to
            // `failedUploads` below regardless of why the upload didn't land, so a message is
            // always owed, even if the underlying error happens to be a `CancellationError`. The
            // raw error goes to the Logger either way; nobody reading this pill can act on
            // Swift's own description of it.
            Self.errorLog.error("capture failed to upload: \(String(describing: error), privacy: .public)")
            let message = Self.isRollDevelopedRefusal(rollId: rollId, error: error)
                ? "This roll finished developing before this photo could be saved to it."
                : UserFacingError.genericMessage
            // The queue is what the retry pill counts, so it holds the capture either way. Only
            // the promise changes: if the disk write failed, the photo lives until the app quits
            // and the copy says so rather than implying it is safe.
            uploadError = persisted
                ? message
                : "\(message) This one is only held until you close \(AppInfo.appName)."
            failedUploads.append(record)
            // The retry pill is up: no rating prompt for a day (see `ReviewPrompt`).
            ReviewPrompt.noteVisibleFailure()
            isUploading = false
        }
        // The raw entry stays, marked `.processed` when the copy was persisted, so recovery
        // retries the upload; if persisting failed, it stays `.saved` and the next launch grades
        // it again. Either way the shot is on disk exactly once as far as recovery is concerned.
    }

    /// The row is on the server: nothing on disk needs to remember this shot any more.
    private func clearPersistedCopies(photoId: UUID, userId: UUID) async {
        await failedUploadStore.remove(id: photoId, userId: userId)
        await captureQueueStore.remove(id: photoId, userId: userId)
    }

    /// Replays every raw capture still on disk for this account through the pipeline, oldest
    /// shutter first, with its original capture time and roll. Called on launch and sign-in,
    /// before `restoreFailedUploads`, since a shot can only be in one of the two stores.
    /// One decision per shot on disk (see `CaptureRecovery.plan`): raw replay, upload retry, or
    /// drop. Returns the ids the failed-upload restore may retry, so the two paths never both
    /// take the same shot.
    @discardableResult
    func restorePendingCaptures(userId: UUID) async -> Set<UUID> {
        let epoch = AccountEpoch.current
        let queue = captureQueueStore
        let failed = failedUploadStore
        let (diskPlan, entries) = await Task.detached(priority: .utility) { () -> (CaptureRecovery.Plan, [(meta: PendingCapture, hasRaw: Bool)]) in
            await queue.prune(userId: userId)
            await failed.prune(userId: userId)
            let entries = await queue.entries(userId: userId)
            let processed = Set(await failed.load(userId: userId).map(\.id))
            return (CaptureRecovery.plan(entries: entries, processedIds: processed), entries)
        }.value
        // The account may have changed while the disk was read; those files are not ours now.
        guard AccountEpoch.isCurrent(epoch) else { return [] }
        // A shot this process already has in hand is not recovery's to take. The camera can
        // shoot while the disk above is being read, and that shot is on disk too; replaying or
        // retrying it here ran it twice. Read now, back on the main actor after the disk read,
        // so any shot enqueued during that read is already marked. One that finished in the
        // meantime is harmless: its files are gone (the replay then finds no bytes and skips
        // it), or it failed and sits in `failedUploads`, which the restore below dedupes by id.
        let plan = diskPlan.excluding(inFlightCaptureIds)
        for id in plan.dropStaleProcessed { await failed.remove(id: id, userId: userId) }
        for id in plan.dropEmpty { await queue.remove(id: id, userId: userId) }
        if !plan.replayRaw.isEmpty {
            Self.captureLog.info("replaying \(plan.replayRaw.count, privacy: .public) capture(s) saved on this phone")
        }
        for id in plan.replayRaw {
            guard let entry = entries.first(where: { $0.meta.id == id }), entry.hasRaw else { continue }
            guard AccountEpoch.isCurrent(epoch) else { return [] }
            // The bytes are read at the shot's turn, not here: only one replayed capture is in
            // memory at a time, however many a crash left on disk.
            enqueueCapture(loadRaw: { await queue.raw(for: id, userId: userId) },
                           stock: FilmStock.stock(id: entry.meta.stockId),
                           userId: userId, rollId: entry.meta.rollId,
                           knownRevealAt: entry.meta.knownRevealAt,
                           previewAspect: entry.meta.previewAspect,
                           capturedAt: entry.meta.capturedAt, photoId: entry.meta.id,
                           alreadyQueued: true) { _ in }
        }
        return Set(plan.retryProcessed)
    }

    /// Whether `error` is specifically the roll-developed INSERT policy refusal: the row was
    /// destined for a roll (`rollId` non-nil) and Postgres's RLS code is `42501`. Not any other
    /// insert failure, and not a Storage failure, `PostgrestError` is thrown only by the insert.
    ///
    /// Pulled out as its own pure, testable function (same reasoning as `AuthService
    /// .isPrimaryKeyConflict`, and as `developDate` below) rather than left as the inline
    /// `rollId != nil && (error as? PostgrestError)?.code == "42501"` check duplicated at both call
    /// sites, so a network error mid-upload provably keeps its ordinary retry behaviour instead of
    /// that guarantee living only in prose. `nonisolated` for the same reason `developDate` is:
    /// inputs in, a Bool out, no access to any state on this class.
    nonisolated static func isRollDevelopedRefusal(rollId: UUID?, error: Error) -> Bool {
        rollId != nil && (error as? PostgrestError)?.code == "42501"
    }

    /// Distinguishes a 23505 on `photos`' own primary key (`id`) from one on some other unique
    /// constraint on the table, using the constraint name Postgres reports, same technique as
    /// `AuthService.isPrimaryKeyConflict`. `photos` has no other unique constraint today, so this
    /// is currently always true whenever the insert's own catch reaches it, but it is pulled out
    /// and tested anyway so a future constraint on the table can't silently get swept into "the
    /// row already exists, fetch it and call the capture a success", the classification the retry
    /// path leans on completely.
    nonisolated static func isDuplicatePhotoId(_ error: PostgrestError) -> Bool {
        let text = "\(error.detail ?? "") \(error.message)".lowercased()
        return text.contains("photos_pkey") || text.contains("(id)")
    }

    /// Whether a `FailedUpload` restored from disk (or about to be retried) should be discarded
    /// outright rather than re-queued or re-uploaded, because the photo it names already exists
    /// on the server: the upload plainly succeeded on some earlier attempt, and the local record
    /// is just a sidecar that outlived it (see `PhotoService.restoreFailedUploads`'s own doc for
    /// the exact window that leaves one behind).
    ///
    /// Checked by `photoId` first, the common case since every capture writes one before its
    /// first Storage attempt. Falls back to `storagePath` only when `photoId` is absent, for a
    /// sidecar that somehow carries a path without an id; a record with NEITHER never reached
    /// Storage on any prior attempt (see `FailedUpload.photoId`'s own doc), so there is nothing
    /// to look up and it is never discarded here, only ever kept as still-pending.
    ///
    /// Pure and `nonisolated`, same reasoning as `isRollDevelopedRefusal`: the actual lookups (two
    /// batched `select ... in (...)` calls against `photos`, one by id and one by storage path)
    /// stay in `confirmedUploaded`, the only caller; this is just the decision in front of it,
    /// kept pure so it's testable without a live network.
    nonisolated static func shouldDiscardFailedUpload(
        photoId: UUID?, storagePath: String?,
        existingPhotoIds: Set<UUID>, existingStoragePaths: Set<String>
    ) -> Bool {
        if let photoId { return existingPhotoIds.contains(photoId) }
        if let storagePath { return existingStoragePaths.contains(storagePath) }
        return false
    }

    /// Generates and uploads the thumbnail + feed renditions after the photo already exists, then
    /// patches the row and the local copy.
    ///
    /// Deliberately not awaited by the caller: the capture is already complete and saved by the
    /// time this runs. Retried once, because the common failure here is a brief network dropout
    /// right after a capture, and the cost of never retrying is that every future view of this
    /// photo downloads the full image instead of a ~30KB thumbnail, forever.
    ///
    /// - Parameter gradedImage: when present (a fresh capture, see `gradeForCapture`), both
    ///   renditions are downsampled and encoded from THESE pixels directly, the same pixels
    ///   `imageData` itself was encoded from. Until 2026-09-21 they went through a lossless PNG,
    ///   because `rendition` only took `Data`: one full-frame PNG encode and one full-frame decode
    ///   per rendition, on every shot, to move pixels that were already in memory. `rendition` now
    ///   takes the CGImage and the renditions come out byte for byte the same (measured, see
    ///   `InstantFilmProcessor.rendition(from:longEdge:encoding:)`). Without any of this, both
    ///   renditions used to encode
    ///   from `imageData`, which is already a lossy q0.85 JPEG, so the smaller renditions were a
    ///   JPEG-of-a-JPEG: measurably worse (median 1.56 8-bit levels of error on the feed card, the
    ///   rendition people see most, p99 9, max 45) AND ~3% larger, at once. `nil` on every retry
    ///   path, which only ever has `imageData` on hand, falls back to that same imageData-based
    ///   encode exactly as before.
    /// The renditions are the last leg of a capture, and the shot's on-disk copy lives until they
    /// are done (or have been tried): `clearPersistedCopies` runs HERE, not after the row insert.
    /// A kill mid-rendition therefore leaves the sidecar for `restoreFailedUploads` to find, and
    /// that path rebuilds the missing cards from it rather than surfacing a retry. Held under a
    /// background assertion so a phone locked after the shutter still finishes the two uploads.
    /// Still in flight for launch recovery until the copies are cleared: marked before this
    /// returns, so the capture run that called it hands over without a gap.
    private func uploadRenditions(photoId: UUID, userId: UUID, imageData: Data, gradedImage: CGImage? = nil) {
        beginInFlight(photoId)
        Task { [weak self] in
            guard let self else { return }
            defer { endInFlight(photoId) }
            let keepAlive = BackgroundKeepAlive.begin("renditions")
            await performRenditionUpload(photoId: photoId, userId: userId, imageData: imageData, gradedImage: gradedImage)
            await clearPersistedCopies(photoId: photoId, userId: userId)
            BackgroundKeepAlive.end(keepAlive)
        }
    }

    private func performRenditionUpload(photoId: UUID, userId: UUID, imageData: Data, gradedImage: CGImage?) async {
        do {
            let prefix = "\(userId.uuidString.lowercased())/\(photoId.uuidString.lowercased())"

            func upload(_ encoded: InstantFilmProcessor.EncodedImage, to path: String) async -> String? {
                for attempt in 0..<2 {
                    if (try? await supabase.storage.from("photos")
                        .upload(path, data: encoded.data,
                               // upsert: a rendition whose upload succeeded but whose reply was lost is
                               // simply overwritten with identical bytes on retry, never refused as a duplicate.
                               options: FileOptions(cacheControl: Self.immutableCacheControl,
                                                    contentType: encoded.format.contentType, upsert: true))) != nil {
                        return path
                    }
                    if attempt == 0 { try? await Task.sleep(for: .seconds(3)) }
                }
                return nil
            }

            // Encoded OFF the main actor. Both of these do a downsample plus an encode, tens of
            // milliseconds each on a full-resolution capture, and this class is now
            // @MainActor-isolated, so leaving them inline would stutter the UI on every shot. The
            // detached task is what makes that annotation safe rather than a regression.
            //
            // `[gradedImage]` captures a copy into THIS closure only, so the decoded bitmap (large:
            // the full capture resolution, uncompressed) is released as soon as this detached task
            // returns, rather than staying pinned for the two Storage uploads and the row patch
            // still to come below.
            var gradedImage = gradedImage
            let (thumbEncoded, feedEncoded) = await Task.detached(priority: .utility) { [gradedImage] in
                if let gradedImage {
                    return (InstantFilmProcessor.rendition(from: gradedImage, longEdge: 500, encoding: InstantFilmProcessor.thumbEncoding),
                            InstantFilmProcessor.rendition(from: gradedImage, longEdge: 1400, encoding: InstantFilmProcessor.feedEncoding))
                }
                return (InstantFilmProcessor.thumbnail(from: imageData),
                        InstantFilmProcessor.feedRendition(from: imageData))
            }.value
            gradedImage = nil

            var thumbPath: String?
            if let thumbEncoded {
                let path = "\(prefix)_thumb.\(thumbEncoded.format.pathExtension)"
                // The bytes were made on this phone; filing them under their own path means the
                // Darkroom grid and the pager never download this shot's renditions back
                // (egress audit, 2026-09-19: 0.4 to 2.3 MB a day per shooter).
                DiskImageCache.saveRaw(thumbEncoded.data, path: path)
                thumbPath = await upload(thumbEncoded, to: path)
            }
            var feedPath: String?
            if let feedEncoded {
                let path = "\(prefix)_feed.\(feedEncoded.format.pathExtension)"
                DiskImageCache.saveRaw(feedEncoded.data, path: path)
                feedPath = await upload(feedEncoded, to: path)
            }
            guard thumbPath != nil || feedPath != nil else { return }

            // `.select()` on the patch is what makes the next line answerable at all: an UPDATE
            // matching zero rows otherwise returns success exactly like one matching one row, so
            // a photo deleted mid-upload (the delete can land ANY time during the two uploads
            // above, not just before they start) would be indistinguishable from a normal patch,
            // and the thumb/feed objects just uploaded would strand forever, named by a row that
            // no longer exists to name them.
            struct Patch: Encodable { let thumb_path: String?; let feed_path: String? }
            let patched: [Photo]
            do {
                patched = try await supabase.from("photos")
                    .update(Patch(thumb_path: thumbPath, feed_path: feedPath))
                    .eq("id", value: photoId.uuidString)
                    .select()
                    .execute()
                    .value
            } catch {
                // Couldn't even confirm whether the patch landed, e.g. the network dropped after
                // the request went out. That is NOT the same as zero rows matching, so this must
                // not delete anything: the row may well exist with the patch already applied.
                // `repairRenditions` already exists to backfill a row's thumb/feed later if not.
                return
            }

            guard !patched.isEmpty else {
                // Confirmed zero rows matched: the photo is gone. Clean up the objects this
                // upload just created rather than leave them behind, best-effort, same as every
                // other Storage cleanup here.
                let orphaned = [thumbPath, feedPath].compactMap { $0 }
                if !orphaned.isEmpty {
                    _ = try? await supabase.storage.from("photos").remove(paths: orphaned)
                }
                return
            }

            // Keep the in-memory copy in step, or the grid keeps pulling the full image for this
            // photo until something refetches it from the server.
            await MainActor.run {
                guard let i = self.loadedPhotos.firstIndex(where: { $0.id == photoId }) else { return }
                if let thumbPath { self.loadedPhotos[i].thumbPath = thumbPath }
                if let feedPath { self.loadedPhotos[i].feedPath = feedPath }
            }
        }
    }

    /// Photos this session has already tried to repair, so a swipe back and forth doesn't retry a
    /// photo whose bytes simply aren't on the device.
    private var repairAttempted: Set<UUID> = []

    /// Rebuilds renditions that never uploaded, using ONLY bytes already on this device.
    ///
    /// 47 of 510 photos in production have no 1400px card and 26 have no thumbnail, because
    /// `uploadRenditions` retries twice, three seconds apart, in-process. Anything longer than
    /// that — a kill, a background, a tunnel — loses them permanently, and the photo then falls
    /// back to the 2048px original everywhere: 1250 kB instead of 123 kB in a grid cell, on every
    /// view, for the life of the photo.
    ///
    /// **This never downloads.** The obvious repair, sweeping the library and fetching each
    /// original, would cost ~59 MB of egress to save egress later, which is self-defeating on a
    /// plan whose whole problem is egress. Instead it reads the raw bytes out of the disk cache
    /// and does nothing when they aren't there. A photo gets repaired as a side effect of someone
    /// looking at it full-screen, which is exactly the set of photos worth repairing: the ones
    /// being viewed repeatedly are the ones paying the penalty repeatedly.
    ///
    /// The bytes it reads are keyed by `storagePath` (the original) first. Viewers cache under
    /// `photo.viewPath`, which IS `storagePath` for any photo still missing its feed rendition,
    /// so that covers rebuilding a missing feed. For the much smaller set that's missing only a
    /// thumbnail (and so already has a feed card), the original was never cached under
    /// `storagePath` by anything, so the thumbnail alone falls back to the cached 1400px card
    /// instead, a legitimate source to downsample further. The feed rendition never falls back
    /// to the card, rebuilding it from itself would just re-save the same rendition.
    ///
    /// Only the missing column is written. The capture path patches both at once, which is right
    /// for a new photo where both are nil, and would be wrong here: it would null out a rendition
    /// that already exists.
    func repairRenditions(for photo: Photo) async {
        guard photo.needsRenditionRepair, !repairAttempted.contains(photo.id) else { return }
        repairAttempted.insert(photo.id)

        let needThumb = photo.thumbPath == nil
        let needFeed = photo.feedPath == nil

        // The full original, when it happens to be cached under its own key. A photo missing its
        // feed rendition has `viewPath == storagePath` (see `Photo.viewPath`), so whichever
        // viewer downloaded it cached the ORIGINAL under this exact key, that covers every photo
        // that still needs a feed rebuilt.
        let original = await DiskImageCache.loadRaw(path: photo.storagePath)

        // Reached only when the original isn't cached, which now happens for a photo that
        // already HAS a feed card: viewers cache under `viewPath` (the card), not `storagePath`.
        // A thumbnail can legitimately be downsampled from that 1400px card; the FEED rendition
        // cannot stand in for itself, so `feedSource` below never falls back to it.
        let card = (original == nil && needThumb)
            ? await DiskImageCache.loadRaw(path: photo.viewPath) : nil

        let thumbSource = original ?? card
        let feedSource = original
        guard thumbSource != nil || feedSource != nil else { return }

        let prefix = "\(photo.userId.uuidString.lowercased())/\(photo.id.uuidString.lowercased())"

        // Off the main actor: two ImageIO downsamples plus encodes, and this class is
        // MainActor-isolated.
        let (thumbEncoded, feedEncoded) = await Task.detached(priority: .utility) {
            (needThumb ? thumbSource.flatMap { InstantFilmProcessor.thumbnail(from: $0) } : nil,
             needFeed ? feedSource.flatMap { InstantFilmProcessor.feedRendition(from: $0) } : nil)
        }.value

        func upload(_ encoded: InstantFilmProcessor.EncodedImage, to path: String) async -> String? {
            (try? await supabase.storage.from("photos")
                .upload(path, data: encoded.data,
                       options: FileOptions(cacheControl: Self.immutableCacheControl,
                                            contentType: encoded.format.contentType, upsert: true))) != nil ? path : nil
        }

        var newThumb: String?
        if let thumbEncoded {
            let path = "\(prefix)_thumb.\(thumbEncoded.format.pathExtension)"
            DiskImageCache.saveRaw(thumbEncoded.data, path: path)
            newThumb = await upload(thumbEncoded, to: path)
        }
        var newFeed: String?
        if let feedEncoded {
            let path = "\(prefix)_feed.\(feedEncoded.format.pathExtension)"
            DiskImageCache.saveRaw(feedEncoded.data, path: path)
            newFeed = await upload(feedEncoded, to: path)
        }

        guard newThumb != nil || newFeed != nil else { return }

        struct ThumbPatch: Encodable { let thumb_path: String }
        struct FeedPatch: Encodable { let feed_path: String }
        struct BothPatch: Encodable { let thumb_path: String; let feed_path: String }

        let table = supabase.from("photos")
        let id = photo.id.uuidString
        if let newThumb, let newFeed {
            _ = try? await table.update(BothPatch(thumb_path: newThumb, feed_path: newFeed)).eq("id", value: id).execute()
        } else if let newThumb {
            _ = try? await table.update(ThumbPatch(thumb_path: newThumb)).eq("id", value: id).execute()
        } else if let newFeed {
            _ = try? await table.update(FeedPatch(feed_path: newFeed)).eq("id", value: id).execute()
        }

        // Keep the in-memory copy in step, or every grid keeps pulling the full image for this
        // photo until something refetches it from the server.
        if let i = loadedPhotos.firstIndex(where: { $0.id == photo.id }) {
            if let newThumb { loadedPhotos[i].thumbPath = newThumb }
            if let newFeed { loadedPhotos[i].feedPath = newFeed }
        }
    }

    /// Photos this session has already attempted an emoji backfill for, so scrolling back and
    /// forth over the same photo doesn't reclassify it (or retry a failed write) on every
    /// re-appearance. Separate from `repairAttempted`: the two repairs run independently and one
    /// succeeding says nothing about whether the other has been tried.
    private var emojiBackfillAttempted: Set<UUID> = []

    /// Opportunistically fills in a suggested emoji for a photo that predates FLIM 1.4's
    /// on-capture classification (`EmojiSuggestion.suggest`, the only other caller of
    /// `EmojiSuggestion.classify`), using ONLY bytes already sitting in the on-device image
    /// cache. Same shape and the same "never downloads" discipline as `repairRenditions`: a photo
    /// gets backfilled as a side effect of someone looking at it, which is exactly the set of
    /// photos worth spending classification time on, and nothing here ever fetches bytes over the
    /// network purely to classify them.
    ///
    /// Classifies the GRADED bytes, not a raw capture, unlike `EmojiSuggestion.suggest` at
    /// capture time. Nothing upstream of the on-disk cache remembers a pre-1.4 photo's untouched
    /// original, the cache only ever holds what a viewer downloaded to display, `photo.viewPath`
    /// (the feed card, or the original for a photo that never got one). That means a backfilled
    /// suggestion is classified through FLIM's own grain and warm shift and will be somewhat less
    /// accurate than a fresh capture's. That is an acceptable trade for the back catalogue, and it
    /// must STAY this way: fetching the original instead would spend real egress backfilling a
    /// two-emoji hint, which is exactly the cost this whole repair family exists to avoid.
    ///
    /// Server-side, `set_photo_suggested_emoji` only succeeds for the photo's OWNER (see the
    /// migration that added it: it checks `photos.user_id = auth.uid()` and returns `false`
    /// otherwise, it never throws). This bails out before classifying anything for a photo
    /// somebody else took, so a roll grid full of other members' photos never fires a guaranteed-
    /// failing RPC call per photo, and so a graded-through-OUR-look classification can never
    /// silently overwrite a roll-mate's own, better, capture-time suggestion.
    func backfillSuggestedEmoji(for photo: Photo) async {
        guard !emojiBackfillAttempted.contains(photo.id) else { return }
        emojiBackfillAttempted.insert(photo.id)
        let epoch = AccountEpoch.current

        let viewerId = try? await supabase.auth.session.user.id

        // Only for a photo confirmed, via the ordinary read path, to have no suggestion yet.
        // `fetchSuggestedEmoji` itself skips any id already cached, so this is a no-op network
        // call when some other screen already asked about this exact photo this session.
        // Without this check, a photo that already has a capture-time suggestion would get
        // silently overwritten (`set_photo_suggested_emoji` upserts) by a worse graded-image
        // guess every single time it's viewed.
        await fetchSuggestedEmoji(photoIds: [photo.id])
        guard Self.shouldAttemptEmojiBackfill(
            photo: photo, viewerId: viewerId, existingSuggestion: knownSuggestion(for: photo.id)
        ) else { return }

        guard let bytes = await DiskImageCache.loadRaw(path: photo.viewPath) else { return }

        // Off the main actor: Vision's classifier is real CPU work, and this class is
        // MainActor-isolated.
        let emoji = await Task.detached(priority: .utility) { EmojiSuggestion.classify(bytes) }.value
        guard !emoji.isEmpty else { return }

        struct Params: Encodable { let p_photo_id: UUID; let p_emoji: [String] }
        guard (try? await supabase
            .rpc("set_photo_suggested_emoji", params: Params(p_photo_id: photo.id, p_emoji: emoji))
            .execute()) != nil
        else { return }

        // Keep the in-memory cache in step so the reaction bar can show this without a re-fetch.
        noteSuggestionWritten(photoId: photo.id, emoji: emoji, epoch: epoch)
    }

    /// Patches `suggestedEmojiByPhoto` the moment a write to `set_photo_suggested_emoji` from
    /// THIS device is known to have landed, so the reaction bar can show it without waiting for a
    /// re-fetch or for `negativeCacheTTL` to lapse. Called from `backfillSuggestedEmoji` directly
    /// and from the on-capture classifier via the `onWritten` callback passed to
    /// `EmojiSuggestion.suggest`. See `suggestedEmojiByPhoto`'s own doc for why this alone isn't
    /// sufficient (it can't reach a write from another device) and what covers the rest.
    ///
    /// - Parameter epoch: guarded like every other write this release, though not for a leak this
    ///   one could actually cause: the payload is keyed by an immutable photo id and carries
    ///   nothing account-specific, so a stale write here would just be a harmless no-op patch to a
    ///   cache entry nobody but that same photo id reads. Threaded through anyway so this file
    ///   reads consistently and nobody has to re-derive that it's safe.
    private func noteSuggestionWritten(photoId: UUID, emoji: [String], epoch: Int) {
        guard AccountEpoch.isCurrent(epoch) else { return }
        suggestedEmojiByPhoto[photoId] = .found(emoji)
    }

    /// `suggestedEmojiByPhoto[photoId]` translated into the shape `shouldAttemptEmojiBackfill`
    /// expects: `nil` for "unknown", `[]` for "confirmed no suggestion", a real suggestion
    /// otherwise. Kept separate from the raw cache so callers outside this file never need to know
    /// `SuggestionCacheEntry` exists.
    private func knownSuggestion(for photoId: UUID) -> [String]? {
        switch suggestedEmojiByPhoto[photoId] {
        case nil: return nil
        case .found(let emoji): return emoji
        case .negative: return []
        }
    }

    /// Whether an emoji backfill is even worth attempting, given who's asking and what the
    /// ordinary read path already knows about this photo. Pure and `nonisolated`, same reasoning
    /// as `isRollDevelopedRefusal`: the actual side effects (reading the disk cache, classifying,
    /// writing the RPC) stay inline in `backfillSuggestedEmoji`, this is only the gate in front of
    /// them, and keeping it pure is what makes it testable without a live network or account.
    ///
    /// `viewerId` is `nil` whenever the session lookup itself failed (signed out, a dropped
    /// token), which must refuse exactly like a mismatched id does, not be treated as "unknown,
    /// try anyway": either way there is no proof this viewer owns `photo`, and the write would
    /// just fail server-side.
    ///
    /// `existingSuggestion == []` (fetched, confirmed empty), not `== nil` (never fetched): `nil`
    /// means the caller doesn't yet know whether a suggestion exists, and attempting on that would
    /// risk the exact overwrite this whole check exists to prevent.
    nonisolated static func shouldAttemptEmojiBackfill(
        photo: Photo, viewerId: UUID?, existingSuggestion: [String]?
    ) -> Bool {
        guard let viewerId, viewerId == photo.userId else { return false }
        return existingSuggestion == []
    }

    func retryFailedUploads() async {
        // Bound to the account that owns these records at entry: if the account changes while
        // the confirmation round trip is in flight, nothing below runs, and the records stay on
        // disk under their owner's folder for that account's next restore.
        let epoch = AccountEpoch.current
        let pending = await MainActor.run { () -> [FailedUpload] in
            let p = failedUploads
            failedUploads = []
            return p
        }
        guard !pending.isEmpty else { return }
        // In flight for launch recovery from the moment they leave `failedUploads` until each
        // attempt below is over, so a restore reading the same records off disk meanwhile does
        // not start a second upload of any of them.
        for upload in pending { beginInFlight(upload.id) }
        defer { for upload in pending { endInFlight(upload.id) } }

        // Checked BEFORE spending a network attempt on any of them, not just at launch: a record
        // that already exists on the server (its own earlier attempt landed everywhere, only the
        // local sidecar/pill outlived it, see `restoreFailedUploads`'s own doc for the exact
        // window) does not need `captureAndUpload`'s own 23505 self-heal to prove that, it can be
        // dropped right here, and the tap that surfaced this pill never has to wait on a
        // redundant re-upload of bytes already sitting in Storage.
        let verdict = await confirmedUploaded(pending)
        guard AccountEpoch.isCurrent(epoch) else { return }
        for upload in pending where verdict.confirmed.contains(upload.id) {
            if verdict.needingRenditions.contains(upload.id), let photoId = upload.photoId {
                // Row there, cards not: finish that leg from the sidecar (it clears itself).
                uploadRenditions(photoId: photoId, userId: upload.userId, imageData: upload.data)
            } else {
                // Both copies, not just the sidecar: the capture queue's raw would otherwise be
                // replayed on the next launch and uploaded over the photo, or re-insert it if it
                // was deleted in between (audit DS-1).
                await clearPersistedCopies(photoId: upload.id, userId: upload.userId)
            }
        }
        let stillPending = pending.filter { !verdict.confirmed.contains($0.id) }

        for upload in stillPending {
            guard AccountEpoch.isCurrent(epoch) else { return }
            // Deleted while this retry was in hand: no row is exactly what a delete leaves, and
            // uploading now would bring the photo back (audit DS-1).
            if deletedPhotoIds.contains(upload.photoId ?? upload.id) {
                await clearPersistedCopies(photoId: upload.id, userId: upload.userId)
                continue
            }
            await captureAndUpload(imageData: upload.data,
                                   userId: upload.userId,
                                   rollId: upload.rollId,
                                   retryOf: upload,
                                   epoch: epoch)
            // Only a record queued before `photoId` existed needs cleanup here. It carries no id
            // to reuse, so `captureAndUpload` mints a FRESH one for it and manages that new file
            // itself (removed on success, rewritten on a further failure); `upload.id` names a
            // now-stale file that nothing will ever point at again, so it goes regardless of how
            // the retry went, same as it always did.
            //
            // A record that already carries a `photoId` is retried under `upload.id` itself
            // (they're the same id, see the capture-failure path above), and `captureAndUpload`
            // already either removed that file (success) or rewrote it (failure). Removing it
            // unconditionally here would discard a still-pending failure's only copy the moment
            // it fails again, the exact loss this field exists to prevent.
            if upload.photoId == nil {
                await failedUploadStore.remove(id: upload.id, userId: upload.userId)
            }
        }
    }

    /// Which of `records` are already fully uploaded, so neither `retryFailedUploads` nor
    /// `restoreFailedUploads` ever re-attempts, or leaves visible as a pill, a capture whose row
    /// is already sitting on the server. Two batched lookups against `photos` (one `select id in
    /// (...)`, one `select storage_path in (...)`), never one call per record, so a queue of many
    /// stale files costs at most two round trips rather than one each.
    ///
    /// Returns `FailedUpload.id`, the identity every caller already removes records by
    /// (`FailedUploadStore.remove(id:)`, `queueForRetry`'s own `record.id`), not `photoId`: the
    /// two are equal for every record with a `photoId` at all (see `FailedUpload.photoId`'s own
    /// doc), but keying the result this way means a caller never has to re-derive which record a
    /// confirmed `photoId` belonged to.
    /// `confirmed` are records whose upload plainly succeeded (row exists). `needingRenditions`
    /// is the subset whose row is missing its thumb or feed card: the kill landed between the
    /// insert and the rendition leg, and the sidecar still holds the bytes to rebuild them from.
    private struct SidecarVerdict { var confirmed: Set<UUID> = []; var needingRenditions: Set<UUID> = [] }

    private func confirmedUploaded(_ records: [FailedUpload]) async -> SidecarVerdict {
        let byPhotoId: [(recordId: UUID, photoId: UUID)] = records.compactMap { record in
            record.photoId.map { (record.id, $0) }
        }
        let byPathOnly: [(recordId: UUID, path: String)] = records.compactMap { record in
            guard record.photoId == nil, let path = record.storagePath else { return nil }
            return (record.id, path)
        }
        guard !byPhotoId.isEmpty || !byPathOnly.isEmpty else { return SidecarVerdict() }

        var existingPhotoIds: Set<UUID> = []
        var missingRenditions: Set<UUID> = []
        if !byPhotoId.isEmpty {
            struct Row: Decodable { let id: UUID; let thumb_path: String?; let feed_path: String? }
            let ids = Array(Set(byPhotoId.map(\.photoId)))
            let rows: [Row] = await QueryBatch.inChunks(ids.map { $0.uuidString }) { chunk in
                (try? await supabase
                    .from("photos")
                    .select("id, thumb_path, feed_path")
                    .in("id", values: chunk)
                    .execute()
                    .value) ?? []
            }
            existingPhotoIds = Set(rows.map(\.id))
            missingRenditions = Set(rows.filter { $0.thumb_path == nil || $0.feed_path == nil }.map(\.id))
        }

        var existingStoragePaths: Set<String> = []
        if !byPathOnly.isEmpty {
            struct Row: Decodable { let storage_path: String }
            let paths = Array(Set(byPathOnly.map(\.path)))
            let rows: [Row] = await QueryBatch.inChunks(paths) { chunk in
                (try? await supabase
                    .from("photos")
                    .select("storage_path")
                    .in("storage_path", values: chunk)
                    .execute()
                    .value) ?? []
            }
            existingStoragePaths = Set(rows.map(\.storage_path))
        }

        var verdict = SidecarVerdict()
        for (recordId, photoId) in byPhotoId
        where Self.shouldDiscardFailedUpload(photoId: photoId, storagePath: nil,
                                             existingPhotoIds: existingPhotoIds, existingStoragePaths: []) {
            verdict.confirmed.insert(recordId)
            if missingRenditions.contains(photoId) { verdict.needingRenditions.insert(recordId) }
        }
        for (recordId, path) in byPathOnly
        where Self.shouldDiscardFailedUpload(photoId: nil, storagePath: path,
                                             existingPhotoIds: [], existingStoragePaths: existingStoragePaths) {
            verdict.confirmed.insert(recordId)
        }
        return verdict
    }

    /// Re-queues anything left unsent by a previous run. Called after the account resolves.
    ///
    /// This is the half that makes the disk queue worth having: saving captures nobody ever
    /// offers to retry is just a leak.
    /// Off the main actor, because `load` reads every pending capture's JPEG off disk.
    ///
    /// This class is `@MainActor`, so the enumeration, the JSON decode and one full-resolution
    /// image read PER QUEUED CAPTURE all ran on the main thread at account resolution — which is
    /// launch. Empty queue, no cost; a week of shooting with a bad connection, and launch blocks
    /// on tens of megabytes of synchronous reads. The store is an actor, so it crosses to the
    /// detached task safely, and its own isolation is what keeps this `prune` then `load` from
    /// interleaving with a concurrent `save` off a capture in flight elsewhere.
    /// `only`: the ids the recovery plan assigned to this path (see `restorePendingCaptures`);
    /// nil restores everything, for callers that did not consult the plan.
    func restoreFailedUploads(userId: UUID, only allowed: Set<UUID>? = nil) async {
        // Captured before the only `await` below, and re-checked immediately after it, right
        // before this touches `failedUploads`. `ContentView` launches this unstructured
        // (`Task { await photos.restoreFailedUploads(userId:) }`) right after
        // `resetForAccountChange()` has just cleared that array for a NEW account, so a rapid
        // sign-out-then-sign-in-as-someone-else can let an earlier call for the DEPARTING account
        // finish its disk read after the newer one already reset state. Without this, that stale
        // call splices the departing account's queued captures, raw image bytes included, into
        // the new account's retry pill. `AccountEpoch`'s own doc names exactly this sequence as
        // "what App Review does."
        let epoch = AccountEpoch.current
        let store = failedUploadStore
        let restored = await Task.detached(priority: .utility) { () -> [FailedUpload] in
            await store.prune(userId: userId)
            return await store.load(userId: userId).filter { allowed?.contains($0.id) ?? true }
        }.value
        guard AccountEpoch.isCurrent(epoch), !restored.isEmpty else { return }

        // A sidecar can outlive its own success: `captureAndUpload`'s success path removes it
        // right after the row insert lands (and `captureAsPersonalFallback`'s does the same), but
        // both of those are themselves a suspension a hard kill can land inside, after the upload
        // and insert (and, in the ordinary case, the rendition uploads that follow) are already
        // sitting on the server. Without this check, that one leftover file comes back on every
        // launch forever: this method has no other way to learn the upload it names already
        // succeeded, since nothing tells it so.
        let verdict = await confirmedUploaded(restored)
        guard AccountEpoch.isCurrent(epoch) else { return }

        var toRestore: [FailedUpload] = []
        for record in restored {
            if verdict.needingRenditions.contains(record.id), let photoId = record.photoId {
                // The row landed but the kill came before its thumb and feed cards did. The
                // sidecar IS the processed master those cards are built from, so build them now
                // and let that leg clear the sidecar when it finishes. Nothing to surface: the
                // photo is already in the Darkroom.
                uploadRenditions(photoId: photoId, userId: userId, imageData: record.data)
                continue
            }
            if verdict.confirmed.contains(record.id) {
                // The upload plainly succeeded: drop the stale sidecar so this stops coming back,
                // and never surface a retry for a photo already sitting in the Darkroom. The
                // capture queue's raw goes too, or the next launch replays it (audit DS-1).
                await clearPersistedCopies(photoId: record.id, userId: userId)
                continue
            }
            toRestore.append(record)
        }
        guard AccountEpoch.isCurrent(epoch), !toRestore.isEmpty else { return }

        // Neither a record already waiting in the pill nor one this process is uploading right
        // now (a capture run, a retry, or its rendition leg): both would be a second upload of
        // the same shot. Read here, with no `await` between this and the append.
        let known = Set(failedUploads.map(\.id)).union(inFlightCaptureIds)
        let fresh = toRestore.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return }
        failedUploads.append(contentsOf: fresh)
        if uploadError == nil {
            uploadError = fresh.count == 1
                ? "One photo didn't finish uploading last time. It only exists on this phone until it does."
                : "\(fresh.count) photos didn't finish uploading last time. They only exist on this phone until they do."
        }
        // Restore runs on launch and sign-in, and `confirmedUploaded` just proved the server is
        // reachable, so try now rather than leaving them for the pill. Anything that fails
        // again comes straight back into `failedUploads`.
        await retryFailedUploads()
    }

    // MARK: - Develop timing

    /// When a freshly captured shot should develop. Personal shots use the short "instant"
    /// delay. Roll shots develop TOGETHER at a time fixed when the ROLL WAS CREATED
    /// (created_at + delay), so the deadline is the same for everyone from the very start,
    /// it does not depend on when the first photo is taken.
    ///
    /// - Parameter knownRevealAt: the roll's `revealAt` as the caller already has it locally
    ///   (e.g. `RollService.rolls`), used only if the fresh fetch below fails outright. Without
    ///   this, a mid-capture network blip fell back to `now + rollDelay` off the DEVICE clock,
    ///   which can stamp one photo's `develops_at` early or late relative to the rest of the
    ///   roll, since every other photo in it resolved the real `created_at`.
    private func developDate(forRoll rollId: UUID?, knownRevealAt: Date? = nil) async -> Date {
        var reveal: Date?
        if let rollId {
            reveal = await rollRevealDateWithRetry(rollId: rollId)
        }
        return Self.developDate(
            rollId: rollId, rollReveal: reveal, knownRevealAt: knownRevealAt, now: .now,
            personalDelay: personalDevelopDelay, rollDelay: rollDevelopDelay
        )
    }

    /// Pure develop-time policy (unit-tested): personal shots develop after `personalDelay`;
    /// roll shots use the roll's fixed `rollReveal` (created_at + delay) so the whole roll
    /// unlocks together. If the fresh fetch that produces `rollReveal` came back nil, prefer
    /// `knownRevealAt` (the caller's already-loaded copy of the same fixed instant) over the
    /// device clock; the clock is the last resort, used only when neither is available.
    /// `nonisolated` because it is pure policy: inputs in, a Date out, no access to any state on
    /// this class. Isolating the type would otherwise drag this along with it and force every
    /// caller, including the tests that exist precisely to exercise it without a service, onto the
    /// main actor for no reason.
    nonisolated static func developDate(
        rollId: UUID?, rollReveal: Date?, knownRevealAt: Date? = nil, now: Date,
        personalDelay: TimeInterval, rollDelay: TimeInterval
    ) -> Date {
        guard rollId != nil else { return now.addingTimeInterval(personalDelay) }
        return rollReveal ?? knownRevealAt ?? now.addingTimeInterval(rollDelay)
    }

    /// `rollRevealDate`, retried once before giving up. A single dropped request mid-capture
    /// used to fall straight through to the device-clock fallback above; one retry is enough to
    /// ride out a blip without meaningfully delaying the capture it's blocking.
    private func rollRevealDateWithRetry(rollId: UUID) async -> Date? {
        if let date = try? await rollRevealDate(rollId: rollId) { return date }
        if let date = try? await rollRevealDate(rollId: rollId) { return date }
        return nil
    }

    /// The roll's fixed reveal time, read straight from `rolls.reveal_at`: the server, not
    /// `created_at + delay`, is the source of truth (a reveal can move via
    /// `RollService.setRevealAt`, and the column defaults to `created_at + 12h` for a roll that
    /// never had it moved, so this is a strict superset of what the old formula produced).
    private func rollRevealDate(rollId: UUID) async throws -> Date? {
        struct Row: Decodable { let reveal_at: Date }
        let rows: [Row] = try await supabase
            .from("rolls")
            .select("reveal_at")
            .eq("id", value: rollId.uuidString)
            .limit(1)
            .execute()
            .value
        return rows.first?.reveal_at
    }

    // MARK: - Delete

    /// Undoes what an upload still in flight put back after its photo was deleted: the row it
    /// inserted (if it got that far), the master it rewrote, and the copies on disk. Best-effort,
    /// like the delete's own Storage removal; `sweep-orphaned-storage` reconciles any bytes left.
    private func discardDeletedUpload(photoId: UUID, userId: UUID, path: String,
                                      rowInserted: Bool, epoch: Int) async {
        Self.captureLog.info("upload stood down: its photo was deleted while it was in flight")
        if rowInserted {
            _ = try? await supabase.from("photos").delete().eq("id", value: photoId.uuidString).execute()
        }
        _ = try? await supabase.storage.from("photos").remove(paths: [path])
        await clearPersistedCopies(photoId: photoId, userId: userId)
        if AccountEpoch.isCurrent(epoch) { isUploading = false }
    }

    /// Deletes a photo the current user owns, removes the storage objects and the row,
    /// then drops it from the in-memory list.
    ///
    /// The storage removal is NOT best-effort: if it fails, the row stays put and the photo stays
    /// visible rather than being deleted anyway. The row is the only thing that names these
    /// objects, so deleting it after a failed removal would turn a retryable failure into orphans
    /// nothing can ever find again.
    ///
    /// Returns whether the photo is actually gone, so a caller that already hid it optimistically
    /// (a swipe, an undo toast) knows not to treat a failure as a completed delete.
    @discardableResult
    func deletePhoto(_ photo: Photo) async -> Bool {
        // One protocol for single and batch deletes: the row first, then the bytes best-effort,
        // with `sweep-orphaned-storage` as the backstop. See `deletePhotos`.
        await deletePhotos([photo])
    }

    /// Shared tail of a failed delete (single or batch). Nothing about the delete actually
    /// happened, so unlike `queueForRetry` (which always appends a retry record regardless of
    /// why), a cancelled delete has nothing to explain: the caller's optimistic UI reverts on the
    /// `false` return either way, and a superseded delete showing an error would be the same
    /// false alarm as the feed's cancelled refresh.
    private func reportDeleteFailure(_ error: Error, context: String) async {
        guard let message = UserFacingError.messageIfNotCancelled(for: error) else { return }
        Self.errorLog.error("delete failed (\(context, privacy: .public)): \(String(describing: error), privacy: .public)")
        await MainActor.run { uploadError = message; Haptics.error() }
    }

    /// Deletes several photos in one round trip (one storage call + one DB call), far faster
    /// than looping `deletePhoto` for multi-select. Same ordering as `deletePhoto`: the rows are
    /// only ever deleted after the storage removal has actually succeeded. Same reasoning for the
    /// return value too.
    ///
    /// A DELETE that does not throw is not proof: RLS filters a row this session cannot see
    /// (another account's, after a switch) to zero rows without an error. So the deleted ids are
    /// read back, and only those count. Zero rows back is a failure; the local list and the
    /// Storage objects are touched only for the ids the server confirmed.
    ///
    /// `epoch` is the account generation the caller staged the delete under (an undo window can
    /// close after a switch); nil means "now". A stale epoch refuses before any request, and
    /// every write after an await re-checks it.
    ///
    /// Returns true when at least one row was confirmed deleted, so for a batch it cannot tell a
    /// partial delete from a whole one. A caller that hid a batch optimistically uses
    /// `deletePhotosConfirmed` instead and restores whatever is not in the returned set.
    @discardableResult
    func deletePhotos(_ toDelete: [Photo], epoch: Int? = nil) async -> Bool {
        guard !toDelete.isEmpty else { return true }
        return await !deletePhotosConfirmed(toDelete, epoch: epoch).isEmpty
    }

    /// `deletePhotos`, returning exactly the ids the server confirmed deleted (empty when nothing
    /// was; a subset when a later chunk of a large batch failed after earlier chunks landed).
    /// Only these are removed locally and have their Storage objects removed.
    ///
    /// Known limit, kept on purpose: a retry of a batch whose rows were already deleted by an
    /// earlier attempt gets zero rows back and reports failure, even though the end state holds.
    /// The caller restores those frames and the next reload drops them again.
    func deletePhotosConfirmed(_ toDelete: [Photo], epoch: Int? = nil) async -> Set<UUID> {
        guard !toDelete.isEmpty else { return [] }
        let epoch = epoch ?? AccountEpoch.current
        guard AccountEpoch.isCurrent(epoch) else { return [] }
        let ids = toDelete.map(\.id.uuidString)
        // Row first, bytes second (1.5.3, audit item 3). The old order removed the objects and
        // then deleted the row; if the row delete failed, the app restored a photograph whose
        // bytes were already gone. Now the row is the record of intent: once it is gone the
        // photo is gone from every read, and the objects are removed best-effort. A failure
        // there leaves orphaned bytes, which `sweep-orphaned-storage` exists to reconcile.
        //
        // Chunked by hand rather than through `QueryBatch.inChunks`, which throws away every
        // chunk's result when a later one fails. A batch past `inListLimit` whose second chunk
        // failed used to report nothing deleted although the first chunk's rows were gone, and
        // the caller's revert then put those already-deleted photos back on screen. Now the rows
        // earlier chunks confirmed are kept, handled below like any partial delete, and returned.
        struct DeletedRow: Decodable { let id: UUID }
        var deleted: [DeletedRow] = []
        var chunkFailed = false
        for chunk in ids.chunked(into: QueryBatch.inListLimit) {
            do {
                let rows: [DeletedRow] = try await supabase.from("photos").delete().in("id", values: chunk)
                    .select("id").execute().value
                deleted.append(contentsOf: rows)
            } catch {
                chunkFailed = true
                if AccountEpoch.isCurrent(epoch) {
                    await reportDeleteFailure(error, context: "batch row delete")
                }
                break
            }
        }
        // Nothing landed before the failure: same as a whole-batch failure always was.
        if chunkFailed && deleted.isEmpty { return [] }
        let confirmed = Set(deleted.map(\.id))
        guard !confirmed.isEmpty else {
            Self.errorLog.error("batch row delete removed zero of \(ids.count, privacy: .public) rows")
            return []
        }
        if confirmed.count < toDelete.count {
            Self.errorLog.error("batch row delete removed \(confirmed.count, privacy: .public) of \(ids.count, privacy: .public) rows")
        }
        let gone = toDelete.filter { confirmed.contains($0.id) }
        if AccountEpoch.isCurrent(epoch) {
            loadedPhotos.removeAll { confirmed.contains($0.id) }
            // A deleted photo may still have an upload retry waiting (its row insert committed
            // but the reply was lost, so it was queued and also showed up in the Darkroom). That
            // retry finds no row, which is what a delete leaves, and uploads it again: the photo
            // came back, into a developing roll for every member (audit DS-1).
            deletedPhotoIds.formUnion(confirmed)
            failedUploads.removeAll { confirmed.contains($0.photoId ?? $0.id) }
        }
        // The files on disk belong to the photo, not to whoever is signed in now.
        for photo in gone {
            await clearPersistedCopies(photoId: photo.id, userId: photo.userId)
        }
        if AccountEpoch.isCurrent(epoch) {
            WidgetSync.refresh()
            // The lock-screen card carries a roll-wide shot count; a delete changes it too.
            for rollId in Set(gone.compactMap(\.rollId)) { scheduleRollActivitySync(rollId: rollId) }
        }
        do {
            try await supabase.storage.from("photos").remove(paths: gone.flatMap(\.allStoragePaths))
        } catch {
            Self.errorLog.error("storage remove after row delete failed, sweeper will reconcile: \(String(describing: error), privacy: .public)")
        }
        return confirmed
    }

    /// One-time test reset: removes EVERY Storage object in your folder (photos, thumbs, avatar,
    /// cover) and all your photo rows (cascades to your posts/reactions/comments). Frees storage +
    /// resets your egress baseline. Only reachable from a gated Settings button (not public).
    func deleteAllMyData(userId: UUID) async {
        let uid = userId.uuidString.lowercased()
        // Rows first, then the folder (see `deletePhotos`); the sweeper reconciles leftovers.
        _ = try? await supabase.from("photos").delete().eq("user_id", value: userId.uuidString).execute()
        while true {
            guard let objects = try? await supabase.storage.from("photos")
                .list(path: uid, options: SearchOptions(limit: 1000)), !objects.isEmpty else { break }
            let paths = objects.map { "\(uid)/\($0.name)" }
            _ = try? await supabase.storage.from("photos").remove(paths: paths)
            if objects.count < 1000 { break }
        }
        await MainActor.run { loadedPhotos = []; loadedPhotosSession &+= 1; failedUploads = [] }
    }

    /// Files a content report against a photo (UGC safety). Write-only from the client.
    /// Returns whether the write actually landed, mirrors `setRollMuted`/`addReaction`: without
    /// this the caller had no way to tell a report that reached the server from one that didn't,
    /// and marked the photo "reported" (disabling retry) either way.
    @discardableResult
    func reportPhoto(_ photo: Photo, reason: String? = nil) async -> Bool {
        guard let session = try? await supabase.auth.session else { return false }
        struct Report: Encodable {
            let photo_id: UUID
            let reporter_id: UUID
            let reason: String?
        }
        do {
            try await supabase
                .from("photo_reports")
                .insert(Report(photo_id: photo.id, reporter_id: session.user.id, reason: reason))
                .execute()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Reactions & stats

    /// Total number of photos the user has taken (for profile stats).
    func photoCount(userId: UUID) async -> Int {
        (try? await supabase
            .from("photos")
            .select("id", head: true, count: .exact)
            .eq("user_id", value: userId.uuidString)
            .execute()
            .count) ?? 0
    }

    func fetchReactions(photoId: UUID) async -> [PhotoReaction] {
        (try? await supabase
            .from("photo_reactions")
            .select()
            .eq("photo_id", value: photoId.uuidString)
            .execute()
            .value) ?? []
    }

    /// Reactions for a whole set of photos in one query, grouped by photo id. Used by the roll
    /// reveal so a deck's reactions load once up front instead of a round trip per shot as each
    /// develops.
    func fetchReactions(photoIds: [UUID]) async -> [UUID: [PhotoReaction]] {
        guard !photoIds.isEmpty else { return [:] }
        let all: [PhotoReaction] = await QueryBatch.inChunks(photoIds.map(\.uuidString)) { chunk in
            (try? await supabase
                .from("photo_reactions")
                .select()
                .in("photo_id", values: chunk)
                .execute()
                .value) ?? []
        }
        return Dictionary(grouping: all, by: \.photoId)
    }

    /// The reaction bar's five default slots for one photo: the three fixed reactions plus
    /// whatever `fetchSuggestedEmoji` has cached for it (or the ordinary fallback two, if that
    /// hasn't been fetched yet or came back empty).
    func reactionDefaults(for photoId: UUID) -> [String] {
        PostEmoji.defaults(suggested: knownSuggestion(for: photoId) ?? [])
    }

    /// Whether `id` is worth asking `get_suggested_emoji` about again: never fetched, or fetched
    /// negative long enough ago that `negativeCacheTTL` has lapsed. A found suggestion never
    /// expires, once real it can't become un-true. `nonisolated static` and given `now` rather
    /// than reading `.now` itself so the TTL boundary is directly testable.
    nonisolated static func shouldRefetchSuggestion(_ entry: SuggestionCacheEntry?, now: Date) -> Bool {
        switch entry {
        case nil: return true
        case .found: return false
        case .negative(let fetchedAt): return now.timeIntervalSince(fetchedAt) > negativeCacheTTL
        }
    }

    /// Batched, deliberately: a feed page or a roll grid renders many photos at once, and
    /// `get_suggested_emoji` is built to be asked about all of them in one call rather than once
    /// per card. Skips any id whose cache entry doesn't warrant a refetch (see
    /// `shouldRefetchSuggestion` and `suggestedEmojiByPhoto`'s own doc), so re-appearing at a
    /// screen doesn't re-request photos it already has a durable answer for, while a negative
    /// old enough to have gone stale still gets retried.
    func fetchSuggestedEmoji(photoIds: [UUID]) async {
        let now = Date.now
        let ids = photoIds.filter { Self.shouldRefetchSuggestion(suggestedEmojiByPhoto[$0], now: now) }
        guard !ids.isEmpty else { return }
        let epoch = AccountEpoch.current
        struct Params: Encodable { let p_photo_ids: [UUID] }
        struct Row: Decodable { let photoId: UUID; let suggestedEmoji: [String]
            enum CodingKeys: String, CodingKey { case photoId = "photo_id"; case suggestedEmoji = "suggested_emoji" }
        }
        // A genuine failure (network down, decode error) leaves these ids uncached rather than
        // poisoning them to `.negative`, so the next fetch (the next time this screen appears)
        // gets to retry them instead of the failure being mistaken for "the server said nothing".
        guard let rows: [Row] = try? await supabase
            .rpc("get_suggested_emoji", params: Params(p_photo_ids: ids))
            .execute()
            .value
        else { return }
        guard AccountEpoch.isCurrent(epoch) else { return }
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.photoId, $0.suggestedEmoji) })
        for id in ids {
            let emoji = byId[id] ?? []
            suggestedEmojiByPhoto[id] = emoji.isEmpty ? .negative(now) : .found(emoji)
        }
    }

    /// Whether the write landed, so an optimistic caller can roll back (see `OptimisticToggle`).
    /// A duplicate insert (23505) means the reaction is already there, which is the desired
    /// end state, so it counts as landed.
    @discardableResult
    func addReaction(photoId: UUID, emoji: String, userId: UUID) async -> Bool {
        struct R: Encodable { let photo_id: UUID; let user_id: UUID; let emoji: String }
        do {
            try await supabase.from("photo_reactions").insert(R(photo_id: photoId, user_id: userId, emoji: emoji)).execute()
            return true
        } catch let error as PostgrestError where error.code == "23505" {
            return true
        } catch { return false }
    }

    @discardableResult
    func removeReaction(photoId: UUID, emoji: String, userId: UUID) async -> Bool {
        do {
            try await supabase.from("photo_reactions").delete()
                .eq("photo_id", value: photoId.uuidString)
                .eq("user_id", value: userId.uuidString)
                .eq("emoji", value: emoji)
                .execute()
            return true
        } catch { return false }
    }

    // MARK: - Roll photo comments

    /// `blockedIds` is the signed-in user's own block list (owned by FeedService, passed in by the
    /// caller rather than fetched here). RLS already hides these bidirectionally; this is
    /// defense-in-depth for stale/offline caches.
    func fetchPhotoComments(photoId: UUID, blockedIds: Set<UUID> = []) async -> [PhotoComment] {
        let rows: [PhotoComment] = (try? await supabase.from("photo_comments").select()
            .eq("photo_id", value: photoId.uuidString)
            .order("created_at", ascending: true)
            .execute().value) ?? []
        return blockedIds.isEmpty ? rows : rows.filter { !blockedIds.contains($0.userId) }
    }

    /// `parentId` makes it a reply in that comment's thread, with the same fallback as
    /// `FeedService.addComment` for a database without threads yet.
    @discardableResult
    func addPhotoComment(photoId: UUID, body: String, userId: UUID, parentId: UUID? = nil) async -> PhotoComment? {
        struct C: Encodable { let photo_id: UUID; let user_id: UUID; let body: String; let parent_id: UUID? }
        do {
            return try await supabase.from("photo_comments")
                .insert(C(photo_id: photoId, user_id: userId, body: body, parent_id: parentId))
                .select().single().execute().value
        } catch let error as PostgrestError where parentId != nil && error.code == "PGRST204" {
            return await addPhotoComment(photoId: photoId, body: body, userId: userId)
        } catch {
            return nil
        }
    }

    func deletePhotoComment(id: UUID) async {
        _ = try? await supabase.from("photo_comments").delete().eq("id", value: id.uuidString).execute()
    }

    // MARK: - Per-roll notification mute

    func fetchMutedRolls(userId: UUID) async -> Set<UUID> {
        struct Row: Decodable { let roll_id: UUID }
        let rows: [Row] = (try? await supabase.from("roll_notification_mutes").select("roll_id")
            .eq("user_id", value: userId.uuidString).execute().value) ?? []
        return Set(rows.map(\.roll_id))
    }

    /// Returns whether the change actually landed, so an optimistic bell can undo itself.
    ///
    /// This used to swallow its result. A failed write left a muted-looking bell on a roll that
    /// still notified you, which is the worst direction for this to fail: you don't find out from
    /// the UI, you find out from a notification you thought you'd switched off.
    @discardableResult
    func setRollMuted(_ muted: Bool, rollId: UUID, userId: UUID) async -> Bool {
        do {
            if muted {
                struct M: Encodable { let roll_id: UUID; let user_id: UUID }
                try await supabase.from("roll_notification_mutes")
                    .insert(M(roll_id: rollId, user_id: userId)).execute()
            } else {
                try await supabase.from("roll_notification_mutes").delete()
                    .eq("roll_id", value: rollId.uuidString)
                    .eq("user_id", value: userId.uuidString).execute()
            }
            return true
        } catch let error as PostgrestError where error.code == "23505" {
            // Already muted server-side; the desired end state holds.
            return true
        } catch {
            return false
        }
    }

    // MARK: - Fetch (paginated)

    private let pageSize = 30
    /// Whether another page is available for the current feed.
    private(set) var hasMore = true

    /// Which timestamp column a keyset page is ordered (and cursored) on. Two callers, two
    /// different orderings, on purpose: `fetchRollPhotos` still cursors on `develops_at` (a roll
    /// develops as one event, and the roll UI is built around that moment), while
    /// `fetchPersonalPhotos` cursors on `taken_at` (the Darkroom now groups nights by CAPTURE
    /// time, see `DarkroomDayUnit`, so a later page anchored to `develops_at` could land a photo
    /// into an already-rendered night — its `develops_at` order says nothing about where it falls
    /// in `taken_at` order). `PhotoCursor` carries one of these rather than the query duplicating
    /// the whole pipeline per column.
    enum PhotoOrderColumn: Equatable {
        case developsAt
        case takenAt

        /// The Postgres column name, used both in `.order(...)` and in `keysetFilter(after:)`.
        var column: String {
            switch self {
            case .developsAt: return "develops_at"
            case .takenAt: return "taken_at"
            }
        }

        /// Which of `Photo`'s two Date fields this column reads, so `nextPhotoCursor` can pull
        /// the right one off the last row without a second switch at every call site.
        var dateKeyPath: KeyPath<Photo, Date> {
            switch self {
            case .developsAt: return \.developsAt
            case .takenAt: return \.takenAt
            }
        }
    }

    /// Keyset (cursor), not offset: `photos` has no uniqueness on either orderable column and is
    /// written to constantly, so a page fetched by ROW POSITION (`.range(from:to:)`) silently
    /// drifts under concurrent writes. Distinctively for this table, the write that moves rows
    /// isn't only an insert or delete: a ROLL REVEAL patches `develops_at`-crossing photos, or a
    /// whole roll's worth of rows can land past the boundary the instant the roll's fixed reveal
    /// time (see `rollRevealDate`) passes, shifting every position below it mid-scroll and
    /// re-serving rows already shown. The project's own notes record this as two separate
    /// roll-count bugs. Anchoring to the last-loaded row's own place in the query's order, and
    /// asking for "everything after that point" rather than "rows N through M", makes that drift
    /// impossible regardless of which column is in play.
    private var photoCursor: PhotoCursor?

    /// Which pagination SESSION `loadedPhotos`/`hasMore`/`photoCursor` currently belong to.
    /// Bumped by every `reset` in `fetchPage`; a fetch that suspended before some other
    /// surface's reset resumes to find its generation stale and discards its response. This is
    /// what keeps one shared service instance safe under a Darkroom `taken_at` fetch and a roll
    /// `develops_at` fetch interleaving: without it the late response appends the wrong
    /// surface's rows into `loadedPhotos` and leaves its own column's cursor on the other
    /// column's ordering. Same discard-the-stale-response shape as `AccountEpoch`, one level
    /// down from accounts to queries.
    private var fetchGeneration = 0

    /// Bumped every time `loadedPhotos` is emptied or replaced wholesale for a new list: every
    /// `reset` in `fetchPage`, an account reset, the data wipe. A screen that copies
    /// `loadedPhotos` into its own list records this alongside the copy; when the two no longer
    /// match, `loadedPhotos` (and `hasMore`, and the cursor behind it) belong to some other list
    /// and must not be read as that screen's. See `DarkroomViewModel.ownsSharedList`.
    ///
    /// Not `fetchGeneration`, on purpose: an account reset clears the list without bumping that
    /// one, so a fetch already in flight for the same account still lands. This counter only
    /// answers "is the list I copied still the list in here", never "may this response apply".
    private(set) var loadedPhotosSession = 0

    /// A boundary in `photos`' own `<column> DESC, id DESC` order: "everything strictly after
    /// this row", see `keysetFilter(after:)`. Compare `FeedService.FeedCursor`'s own doc, where a
    /// `created_at` tie is a rare same-transaction collision: a tie here is the ORDINARY case on
    /// `develops_at`, not the edge case, `rollDevelopDelay` fixes one `develops_at` for an entire
    /// roll at creation time, and every shot in that roll crosses it at THE SAME INSTANT when it
    /// reveals, so a roll's photos routinely share one `develops_at` in a batch, not by
    /// coincidence. Ties are rarer but real on `taken_at` too, a multi-shot burst can land in the
    /// same second. `id` (a primary key) is what turns the pair into a strict total order
    /// regardless: a bare `< cursor` comparison would silently skip every photo sharing the
    /// boundary instant, which for a roll reveal mid-scroll could be most of the roll, not a
    /// single stray row.
    struct PhotoCursor: Equatable {
        let column: PhotoOrderColumn
        let sortDate: Date
        let id: UUID
    }

    /// Personal (non-roll) Darkroom photos, cursored on `taken_at` (see `PhotoOrderColumn`'s own
    /// doc for why this is `taken_at` and not `develops_at`). Only sorted photos live in the
    /// Darkroom; unsorted instants wait in the sort deck.
    ///
    /// Returns whether the response was APPLIED to `loadedPhotos` (see `fetchPage`): a caller
    /// that gets `false` must not read `loadedPhotos` as its own result, because those fields
    /// belong to whichever fetch superseded this one.
    @discardableResult
    func fetchPersonalPhotos(userId: UUID, reset: Bool = true) async throws -> Bool {
        try await fetchPage(reset: reset, orderBy: .takenAt) {
            $0.eq("user_id", value: userId.uuidString).eq("is_sorted", value: true)
        }
    }

    /// Personal Darkroom photos ANCHORED at a fixed point in time instead of at "now": a RESET
    /// fetch whose very first page already starts past `upperEdge` (`DarkroomYearMonth.
    /// upperEdge`, typically), rather than the top of the whole library. PR 5 of the zoom
    /// redesign, revision 2: this is what lets a jump to an old month land in ONE round trip
    /// instead of paging forward from the newest photo one page at a time.
    ///
    /// Goes through the exact same `fetchPage` machinery `fetchPersonalPhotos(userId:reset:)`
    /// uses (the `applied`-Bool contract, `fetchGeneration`, every guard) with only the seeded
    /// starting cursor different — see `anchoredSeedCursor(before:)`'s own doc for exactly what
    /// that cursor is and why its tiebreak id is the maximum possible UUID.
    ///
    /// A single awaited call, deliberately: the predecessor this replaces (`DarkroomView`'s old
    /// `pageUntilMonth`) drove a client-side `while` loop calling `loadMore` repeatedly until the
    /// target month appeared, with no bound on how many times it could spin and no guarantee any
    /// individual iteration actually suspended (`loadMore`'s own `!photoService.isLoading` guard
    /// can return synchronously without progress if another fetch is already in flight). A caller
    /// awaiting exactly one round trip here cannot repeat that failure mode; do not reintroduce a
    /// loop around this call.
    @discardableResult
    func fetchPersonalPhotos(userId: UUID, anchoredBefore upperEdge: Date) async throws -> Bool {
        try await fetchPage(reset: true, orderBy: .takenAt, seedCursor: PhotoService.anchoredSeedCursor(before: upperEdge)) {
            $0.eq("user_id", value: userId.uuidString).eq("is_sorted", value: true)
        }
    }

    /// Starts a fresh personal pagination session that CONTINUES an existing list: `loadedPhotos`
    /// is reset to `keeping` and the next page is fetched from just past `keeping`'s oldest row.
    /// For a screen whose own list is intact but whose session in here was taken over by a reset
    /// that never landed for it (an anchored jump cancelled mid-flight, a jump superseded by a
    /// newer one): paging on with `fetchPersonalPhotos(userId:reset: false)` would continue the
    /// OTHER session's cursor and replace the screen's rows with that session's month.
    ///
    /// Same `applied`-Bool contract as every other fetch here. One awaited call, no loop.
    @discardableResult
    func resumePersonalPhotos(userId: UUID, keeping: [Photo]) async throws -> Bool {
        let seed = PhotoService.resumeCursor(after: keeping)
        return try await fetchPage(reset: true, orderBy: .takenAt, seedCursor: seed, seedPhotos: keeping) {
            $0.eq("user_id", value: userId.uuidString).eq("is_sorted", value: true)
        }
    }

    /// The cursor `resumePersonalPhotos` starts from: the row that sorts LAST in the personal
    /// fetch's own `taken_at DESC, id DESC` order, so the next page is everything strictly after
    /// it. Found by comparison rather than read off `photos.last`, because a list restored by an
    /// Undo is re-sorted by `taken_at` alone and its tail can be a tie in either order. `nil` for
    /// an empty list, which resumes from the top. Uppercase `uuidString` order is byte order, the
    /// order Postgres compares `uuid` in.
    nonisolated static func resumeCursor(after photos: [Photo]) -> PhotoCursor? {
        let last = photos.min { lhs, rhs in
            if lhs.takenAt != rhs.takenAt { return lhs.takenAt < rhs.takenAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return last.map { PhotoCursor(column: .takenAt, sortDate: $0.takenAt, id: $0.id) }
    }

    /// The seeded cursor `fetchPersonalPhotos(userId:anchoredBefore:)` starts an anchored fetch
    /// from: `upperEdge` itself, tie-broken by the maximum possible UUID (no real photo id will
    /// ever equal or exceed it) so the keyset filter's own tie branch (`keysetFilter(after:)`)
    /// never has a reason to exclude a row sharing that exact instant. Which side of that exact
    /// instant a row falls on is decided by the CLIENT-side day-key month grouping
    /// (`DarkroomDayUnit.units(from:anchor:)`, built on `FeedUnit.dayKey`), not by this cursor —
    /// see `DarkroomYearMonth.upperEdge`'s own doc — so this only has to guarantee the fetch
    /// starts far enough back to include everything the anchor month could possibly need. Pulled
    /// out as its own pure function so the exact cursor (and the filter string it produces) is
    /// directly testable without a network round trip.
    static func anchoredSeedCursor(before upperEdge: Date) -> PhotoCursor {
        let maxId = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF") ?? UUID()
        return PhotoCursor(column: .takenAt, sortDate: upperEdge, id: maxId)
    }

    /// The Darkroom's true total kept-photo count, same filter as `fetchPersonalPhotos`, a
    /// headless `count: .exact` request (no rows transferred), so the toolbar's "N shots"
    /// label can show the real total without waiting on (or being capped by) pagination.
    /// `nil` on failure (or cancellation), NEVER zero: a zero is a real answer ("the library
    /// is empty") that callers act on by hiding the count, so a dropped round trip coalesced
    /// to 0 made the header's shot count vanish on any pull-to-refresh whose count query
    /// didn't complete. Callers keep their last known value when this returns nil.
    ///
    /// `readyOnly` counts only frames whose `develops_at` has passed (`Photo.isReady`), for a
    /// caller whose list hides shots still face down in an unrevealed roll, so the number beside
    /// the list matches what the list can show.
    func personalPhotoCount(userId: UUID, readyOnly: Bool = false) async -> Int? {
        var query = supabase.from("photos")
            .select("id", head: true, count: .exact)
            .eq("user_id", value: userId.uuidString)
            .eq("is_sorted", value: true)
        if readyOnly {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            query = query.lte("develops_at", value: formatter.string(from: .now))
        }
        guard let count = try? await query.execute().count else { return nil }
        return count
    }

    /// Server-aggregated per-month shot/night/developing counts, a ranked chronological cover
    /// strip, and the single true rank-1 cover per calendar month, via `public
    /// .darkroom_month_summary_v2(p_timezone, p_covers)`, for the Darkroom's Year and All-time
    /// zoom rungs: caller-scoped server-side (no user id is sent), one row per calendar month
    /// with at least one kept photo, ascending.
    ///
    /// `public.darkroom_month_summary(p_timezone, p_covers)` — the v1 function this replaced as
    /// the app's own client-side consumer — is left alone in the database for whatever older
    /// build still calls it; only the client wrapper and its `DarkroomMonthSummary` model were
    /// removed, this app version calling v2 exclusively.
    ///
    /// `nil` on ANY failure, not just the specific one expected until the schema owner's
    /// migration is pasted in by hand (PostgREST's "Could not find the function ... in the schema
    /// cache", a 404): every call site treats this as a nice-to-have overlay on server counts,
    /// degrading to omitting them rather than spinning, crashing, or toasting about a function
    /// that doesn't exist yet.
    func darkroomMonthSummaryV2(timezone: String, covers: Int = 4) async -> [DarkroomMonthSummaryV2]? {
        struct Params: Encodable { let p_timezone: String; let p_covers: Int }
        return try? await supabase
            .rpc("darkroom_month_summary_v2", params: Params(p_timezone: timezone, p_covers: covers))
            .execute()
            .value
    }

    /// Pushes a roll's current shot count to its Live Activity, if one is running.
    ///
    /// Guarded on a card actually being live, because the count is a round trip and there is no
    /// reason to pay for it when there is nothing to update. `sync` is itself a no-op when the
    /// state has not changed, so a burst of captures costs one update, not one per frame.
    /// Coalesced per roll, the same 700ms shape as `WidgetSync.refresh()`. A burst of shots
    /// changes `shotCount` every frame, so ActivityKit's own dedupe of identical states never
    /// applied and every capture spent two queries and one activity update. The last call in a
    /// burst wins and runs shortly after it.
    func scheduleRollActivitySync(rollId: UUID) {
        guard RollLiveActivity.isRunning(rollId) else { return }
        rollActivitySyncTasks[rollId]?.cancel()
        let epoch = AccountEpoch.current
        rollActivitySyncTasks[rollId] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self else { return }
            self.rollActivitySyncTasks[rollId] = nil
            await self.syncRollActivity(rollId: rollId, epoch: epoch)
        }
    }

    @ObservationIgnored private var rollActivitySyncTasks: [UUID: Task<Void, Never>] = [:]

    private func syncRollActivity(rollId: UUID, epoch: Int) async {
        guard RollLiveActivity.isRunning(rollId) else { return }
        struct Row: Decodable { let name: String; let created_at: Date; let reveal_at: Date }
        // Read here rather than taken from RollService: this is reached from a capture, which
        // does not hold a roll list, and the fields needed are one narrow row.
        let rows: [Row] = (try? await supabase
            .from("rolls").select("name, created_at, reveal_at")
            .eq("id", value: rollId.uuidString).limit(1)
            .execute().value) ?? []
        guard let roll = rows.first else { return }
        let shots = await rollTotalShotCount(rollId: rollId)
        guard AccountEpoch.isCurrent(epoch) else { return }
        RollLiveActivity.sync(rollId: rollId, rollName: roll.name, revealAt: roll.reveal_at,
                              shotCount: shots, developFrom: roll.created_at)
    }

    /// How many shots this user has put into a roll, counted on the SERVER.
    ///
    /// Exists because counting `loadedPhotos` cannot answer this. That array holds one page of
    /// whatever query ran last, which may be a different roll, or the personal Darkroom, or
    /// nothing yet. The develop reminder's "N shots" was being derived that way and could report
    /// a count from an unrelated query. Same headless `count: .exact` shape as above, so it
    /// transfers no rows.
    /// Every shot in a roll, from everyone in it.
    ///
    /// Distinct from `rollPhotoCount`, which is scoped to one person on purpose. The Live
    /// Activity's "N shots so far" is a statement about the ROLL, and it was being fed the
    /// per-user count from the rolls list and the roll-wide count from the roll detail, so the
    /// same card read "3 shots so far" or "14 shots so far" depending on which screen you had
    /// visited last.
    func rollTotalShotCount(rollId: UUID) async -> Int {
        (try? await supabase.from("photos")
            .select("id", head: true, count: .exact)
            .eq("roll_id", value: rollId.uuidString)
            .execute().count) ?? 0
    }

    /// This person's shots in a roll. Used where the number is about YOU (the camera's
    /// "you've taken N in this roll"), not about the roll.
    func rollPhotoCount(rollId: UUID, userId: UUID) async -> Int {
        (try? await supabase.from("photos")
            .select("id", head: true, count: .exact)
            .eq("roll_id", value: rollId.uuidString)
            .eq("user_id", value: userId.uuidString)
            .execute().count) ?? 0
    }

    #if DEBUG
    /// DEBUG: seed a few UNSORTED instants so the sort deck can be exercised in the simulator
    /// (which has no camera to produce real captures).
    func seedUnsortedPhotos(userId: UUID) async {
        for i in 0..<5 {
            guard let data = Self.makeDemoImage(seed: i) else { continue }
            let photoId = UUID()
            let path = "\(userId.uuidString.lowercased())/\(photoId.uuidString.lowercased()).jpg"
            do {
                try await supabase.storage.from("photos")
                    .upload(path, data: data, options: FileOptions(contentType: "image/jpeg"))
                let payload = InsertPhoto(id: photoId, userId: userId, rollId: nil,
                                          storagePath: path, developsAt: .now, isSorted: false)
                _ = try await supabase.from("photos").insert(payload).execute()
            } catch { print("[seedUnsorted] failed \(i): \(error)") }
        }
    }
    #endif

    /// One page of the user's Darkroom photos (sorted = kept), for the profile-photo / cover
    /// picker grid. Same keyset shape as `fetchPersonalPhotos` (`is_sorted = true`, `taken_at
    /// DESC, id DESC`, `KeysetPagination.bandFilter`'s millisecond-band tie break), but entirely
    /// separate from it: does NOT read or write `loadedPhotos`, `photoCursor`, `hasMore`, or
    /// `fetchGeneration`. Those four belong to the Darkroom screen's own pagination session, and a
    /// picker opened mid-scroll used to pull the caller's ENTIRE kept library (`fetchDarkroom`, no
    /// limit) just to fill a grid, which meant every sheet open paid for however many thousand
    /// photos the account had. Keeping the picker's cursor local (the caller's own `@State`)
    /// instead of shared state is what lets it page independently without racing, or truncating,
    /// whatever the Darkroom is doing at the same time.
    ///
    /// `before` is `nil` for the first page, then whatever a prior call's own `next` returned.
    /// `next` is `nil` once a page comes back with nothing to anchor to (an empty page); the
    /// caller should also treat `photos.count < limit` as "no more", the same short-page signal
    /// `fetchPage` itself uses, since a `next` cursor can exist on a page that's already the last.
    func fetchDarkroomPage(userId: UUID, limit: Int, before: PhotoCursor?) async throws -> (photos: [Photo], next: PhotoCursor?) {
        let base = supabase.from("photos").select()
            .eq("user_id", value: userId.uuidString)
            .eq("is_sorted", value: true)
        let cursored = before.map { base.or(PhotoService.keysetFilter(after: $0)) } ?? base
        let page: [Photo] = try await cursored
            .order(PhotoOrderColumn.takenAt.column, ascending: false)
            .order("id", ascending: false)
            .limit(limit)
            .execute()
            .value
        return (page, PhotoService.nextPhotoCursor(afterPage: page, orderBy: .takenAt))
    }

    /// Personal instants that haven't been sorted yet (shown in the swipe deck), oldest first: you
    /// relive the session in the order you shot it, the same order the roll reveal plays
    /// (`RollRevealViewModel.loadDeck` sorts `takenAt` ascending too), the way a physical roll
    /// develops front to back.
    ///
    /// `nil` on failure, mirroring `personalPhotoCount`'s own `Int?` precedent, NEVER `[]` as a
    /// stand-in for a failed round trip: `[]` is a real answer ("nothing left to sort") that
    /// `DarkroomView`'s sort banner acts on by hiding itself, so a dropped fetch coalescing to `[]`
    /// made the banner (and the shots it names) vanish on any pull-to-refresh whose fetch didn't
    /// resolve. Callers keep their last known list when this returns `nil`.
    func fetchUnsorted(userId: UUID) async -> [Photo]? {
        try? await supabase
            .from("photos").select()
            .eq("user_id", value: userId.uuidString)
            .eq("is_sorted", value: false)
            .order("taken_at", ascending: true)
            .execute().value
    }

    /// The sort deck's true count, same filter as `fetchUnsorted` (`is_sorted = false`), a
    /// headless `count: .exact` request (no rows transferred), so the camera's "to sort" badge
    /// doesn't have to pull every unsorted row just to read `.count`. Same `Int?` / nil-on-failure
    /// contract as `personalPhotoCount`: callers keep their last known value rather than flashing
    /// the badge to zero on a dropped round trip.
    func unsortedPhotoCount(userId: UUID) async -> Int? {
        guard let count = try? await supabase.from("photos")
            .select("id", head: true, count: .exact)
            .eq("user_id", value: userId.uuidString)
            .eq("is_sorted", value: false)
            .execute().count else { return nil }
        return count
    }

    /// Photos this user shot that are eligible for camera-roll auto-save: kept (personal, sorted)
    /// or a roll contribution (rolls insert `is_sorted: true` and skip the deck entirely, see
    /// `captureAndUpload`'s `InsertPhoto`), already developed, and taken after `takenAfter` (the
    /// watermark set when the toggle was enabled). Ordered oldest first, the same replay order
    /// `CameraRollAutoSave.sweep` saves in.
    ///
    /// `develops_at <= now`, not `is_developed`: the latter is a cron-maintained cache with an
    /// untracked cadence, `develops_at` is the truthful signal every other "is this ready" check
    /// in the app already uses (`Photo.isReady`).
    ///
    /// `nil` on failure, never `[]`, matching `fetchUnsorted`'s own contract: a dropped fetch must
    /// not read as "nothing to save" to a caller deciding what to sweep. Does NOT touch
    /// `loadedPhotos` or any other published state.
    func fetchDevelopedKept(userId: UUID, takenAfter: Date) async -> [Photo]? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = formatter.string(from: .now)
        let watermark = formatter.string(from: takenAfter)
        return try? await supabase
            .from("photos").select()
            .eq("user_id", value: userId.uuidString)
            .eq("is_sorted", value: true)
            .lte("develops_at", value: now)
            .gt("taken_at", value: watermark)
            .order("taken_at", ascending: true)
            .execute().value
    }

    /// Marks a photo sorted (archived to the Darkroom or published). Removes it from the deck.
    func markSorted(photoId: UUID) async {
        struct U: Encodable { let is_sorted: Bool }
        _ = try? await supabase.from("photos").update(U(is_sorted: true))
            .eq("id", value: photoId.uuidString).execute()
        // Sorting is the ONLY thing that lowers the Darkroom tile's count, and it was the one
        // mutation that never told the widget. The tile kept reporting prints that had already
        // been dealt with until the app was next opened. `refresh` coalesces, so a whole deck
        // sorted in a row costs one recompute rather than one per swipe.
        WidgetSync.refresh()
    }

    /// `blockedIds` is the signed-in user's own block list (owned by FeedService, passed in by
    /// the caller). RLS already hides co-members' photos bidirectionally once blocked; this is
    /// defense-in-depth for stale/offline caches.
    @discardableResult
    func fetchRollPhotos(rollId: UUID, reset: Bool = true, blockedIds: Set<UUID> = []) async throws -> Bool {
        // Rolls cap at 50 members and are a small, finite set, unlike the personal Darkroom's
        // unbounded feed, a bigger page means most rolls finish in a single round trip instead
        // of several, directly cutting how long "Play through the roll" takes to appear (it's
        // gated on RollDetailView eagerly draining every page first).
        //
        // Cursored on `develops_at`, unchanged: a roll develops as one fixed event, and every
        // roll surface (the reveal, the carousel, the develop reminder) is already built around
        // that moment, unlike the personal Darkroom's own `taken_at` cursor above.
        try await fetchPage(reset: reset, blockedIds: blockedIds, pageSize: 100, orderBy: .developsAt) {
            $0.eq("roll_id", value: rollId.uuidString).eq("hidden", value: false)
        }
    }

    /// A standalone snapshot of a roll's CURRENT photo rows, same filter as `fetchRollPhotos`,
    /// but doesn't touch the shared `photos` list or its pagination state. Used to refresh the
    /// reveal slideshow's deck right before it plays, so a shot deleted after the roll developed
    /// (but before this member watched) is dropped instead of showing as a dead frame.
    func fetchRollPhotosSnapshot(rollId: UUID) async throws -> [Photo] {
        try await supabase
            .from("photos")
            .select()
            .eq("roll_id", value: rollId.uuidString)
            .eq("hidden", value: false)
            .execute()
            .value
    }

    // MARK: - Photo pagination (pure)
    //
    // Pulled out of `fetchPage` so the cursor-advance and tie-break rules are one decision,
    // tested once, rather than trusted inline in a function that also does network I/O. Mirrors
    // `FeedService`'s `nextFeedCursor`/`keysetFilter`/`dedupedItems` exactly, so the two pagers
    // cannot drift apart from each other.

    /// Where keyset pagination should resume after `page` (already ordered `<column> DESC, id
    /// DESC`, `fetchPage`'s own query order for whichever `orderBy` it was called with): the last
    /// row's place in that order, so the next fetch can ask for "everything after this point"
    /// instead of a row count.
    ///
    /// `nil` for an empty page: there is no row to anchor to, so the caller should leave whatever
    /// cursor it already had alone rather than clobber it with nothing.
    static func nextPhotoCursor(afterPage page: [Photo], orderBy column: PhotoOrderColumn) -> PhotoCursor? {
        guard let last = page.last else { return nil }
        return PhotoCursor(column: column, sortDate: last[keyPath: column.dateKeyPath], id: last.id)
    }

    /// Raw PostgREST filter syntax for "strictly after `cursor` in `<column> DESC, id DESC`
    /// order": `<column>` strictly before the cursor's millisecond floor, OR `<column>` inside
    /// that floor's millisecond band and `id < cursor.id`. Same shape as
    /// `FeedService.keysetFilter(after:)`; see `PhotoCursor`'s own doc for why the tie branch is
    /// load-bearing far more often here than it is for the feed, and `KeysetPagination.bandFilter`'s
    /// own doc for why a millisecond BAND, not an exact equality, is what the tie compares
    /// against (a hand-edited `develops_at` once carried microsecond precision no client write
    /// ever produces, and the equality branch could never match it).
    static func keysetFilter(after cursor: PhotoCursor) -> String {
        KeysetPagination.bandFilter(column: cursor.column.column, sortDate: cursor.sortDate, id: cursor.id)
    }

    /// `page`, minus anything already in `existingIds`.
    ///
    /// A backstop, not the primary defense: `keysetFilter(after:)`'s own `id <` comparison should
    /// already make a re-fetch of an already-shown row impossible. This exists so that even if
    /// that guarantee were ever violated, a duplicate still can't reach `loadedPhotos.append`.
    static func dedupedPhotos(_ page: [Photo], excluding existingIds: Set<UUID>) -> [Photo] {
        page.filter { !existingIds.contains($0.id) }
    }

    /// Loads one page of photos (newest first, by whichever column `orderBy` names), appending to
    /// `loadedPhotos`. `reset` starts a fresh list; otherwise it continues from where the last
    /// page left off. Only the visible pages are ever fetched, and signed URLs are resolved
    /// lazily per cell.
    ///
    /// Keyset, not offset (see `photoCursor`'s own doc for why `.range(from:to:)` drifts under
    /// concurrent writes to `photos`, roll reveals above all).
    ///
    /// Returns `true` when the response was applied to `loadedPhotos`/`hasMore`/`photoCursor`,
    /// `false` when it was discarded by the account-epoch or pagination-generation guard. A
    /// `false` means those fields belong to whichever fetch superseded this one, so the caller
    /// must not read `loadedPhotos` as its own result.
    private func fetchPage(
        reset: Bool,
        blockedIds: Set<UUID> = [],
        pageSize: Int? = nil,
        orderBy column: PhotoOrderColumn,
        /// Where a RESET fetch starts from, instead of the top of the whole library. `nil` (every
        /// caller except the anchored personal fetch) resets to nothing, exactly as before this
        /// parameter existed. Ignored entirely when `reset` is `false`, since a continuing fetch
        /// resumes from whatever `photoCursor` pagination already advanced to.
        seedCursor: PhotoCursor? = nil,
        /// What a RESET fetch starts `loadedPhotos` from instead of nothing: only
        /// `resumePersonalPhotos` passes any, the rows its seeded cursor continues after.
        seedPhotos: [Photo] = [],
        filter: (PostgrestFilterBuilder) -> PostgrestFilterBuilder
    ) async throws -> Bool {
        let epoch = AccountEpoch.current
        let limit = pageSize ?? self.pageSize
        if reset {
            fetchGeneration &+= 1
            loadedPhotosSession &+= 1
            photoCursor = seedCursor
            hasMore = true
            loadedPhotos = seedPhotos
        }
        // Captured after the reset above, checked after every await below: a response belonging
        // to a superseded pagination session is discarded, exactly the way the AccountEpoch
        // guard discards a response that outlived its account.
        let generation = fetchGeneration
        guard hasMore else { return true }

        isLoading = true
        // Covers every return below, including the epoch guard inside the loop: without this,
        // a response that arrives after an account switch left `isLoading` stuck true forever,
        // the same discipline `FeedService.loadMoreFeed`'s own `isLoadingMoreFeed` uses.
        defer { isLoading = false }

        // Ids already on screen, so a keyset page that re-returns a row exactly at the cursor
        // boundary (see `PhotoCursor`'s tiebreaker) is caught client-side too, not just by the
        // query's own `id <` comparison. Snapshotted once, not re-read per loop iteration: a
        // `reset` page just set `loadedPhotos` above (to nothing, or to a resume's kept rows,
        // which are exactly what its first page must not repeat).
        let existingIds: Set<UUID> = Set(loadedPhotos.map(\.id))

        // Keep pulling pages until we have visible items, so a page that's entirely blocked
        // users (or, at the boundary, entirely a duplicate of what's already shown) doesn't
        // leave nothing to trigger the next load, which would stall pagination.
        var visible: [Photo] = []
        while hasMore, visible.isEmpty {
            let base = supabase.from("photos").select()
            let filtered = filter(base)
            let cursored = photoCursor.map { filtered.or(PhotoService.keysetFilter(after: $0)) } ?? filtered
            let page: [Photo] = try await cursored
                .order(column.column, ascending: false)
                .order("id", ascending: false)
                .limit(limit)
                .execute()
                .value

            // Discard a response that outlived its account. The request went out under whichever
            // session was live when it started and returns THAT account's data, correctly;
            // writing it here after a switch is what silently undoes the cache reset. Guarded
            // here, not only before the final append: this loop writes pagination state the
            // moment each page lands, so a stale response could advance the NEW account's cursor
            // and switch off its `hasMore` before anything visible was appended, truncating a
            // list that had only just been reset. See AccountEpoch.
            guard AccountEpoch.isCurrent(epoch) else { return false }

            // Discard a response that outlived its pagination SESSION, the same shape one level
            // down: `loadedPhotos`, `hasMore`, and `photoCursor` are one shared set of fields,
            // and this service is one shared instance, so a Darkroom page still in flight when a
            // roll fetch resets everything (or vice versa) would otherwise append its rows into
            // the other surface's list and leave its own column's cursor on the other column's
            // ordering. `reset` bumps the generation; a suspended older fetch resumes, fails this
            // guard, and writes nothing.
            guard generation == fetchGeneration else { return false }

            // Advanced from the RAW page, before blocked-user filtering or dedup: the cursor must
            // move past every row this page looked at, even the ones filtered out, or the next
            // fetch would just ask for the same page again.
            //
            // Guarded against a cursor that fails to move at all: a page came back non-empty (so
            // `next` is non-nil) but landed on the exact same row the cursor already pointed at.
            // That should be unreachable given `keysetFilter(after:)`'s own `id <` comparison, but
            // it is exactly the shape of the bug this whole file exists to be immune to (a filter
            // that stops discriminating rows), and a cursor that never advances spins this `while`
            // loop on one page forever instead of failing safely.
            if let next = PhotoService.nextPhotoCursor(afterPage: page, orderBy: column) {
                if !KeysetPagination.cursorAdvanced(from: photoCursor, to: next) { hasMore = false }
                photoCursor = next
            }
            if page.count < limit { hasMore = false }

            let candidates = blockedIds.isEmpty ? page : page.filter { !blockedIds.contains($0.userId) }
            visible = PhotoService.dedupedPhotos(candidates, excluding: existingIds)
        }

        // Same two guards as inside the loop: the loop can exit between an await resuming and
        // this append, and an append past either boundary is exactly the cross-session write
        // the guards exist to prevent.
        guard AccountEpoch.isCurrent(epoch), generation == fetchGeneration else { return false }
        loadedPhotos.append(contentsOf: visible)
        return true
    }

    // MARK: - Signed URLs

    func signedURL(for path: String) async throws -> URL {
        if let cached = await SignedURLStore.shared.cached(path) { return cached }
        let url = try await supabase.storage
            .from("photos")
            .createSignedURL(path: path, expiresIn: Int(SignedURLStore.ttl))
        await SignedURLStore.shared.store(url, for: path)
        return url
    }

    /// Signs many paths, reusing persisted URLs and minting only the misses in ONE request.
    ///
    /// Used to be one `createSignedURL` call per miss, dispatched in parallel: a 30-photo feed
    /// with a cold cache made 30 round trips here. With the TTL cut to an hour (see
    /// `SignedURLStore`), that would mean 30 round trips roughly every hour instead of every
    /// week. `createSignedURLs` signs the whole batch in a single request instead.
    func signedURLs(for paths: [String]) async -> [String: URL] {
        guard !paths.isEmpty else { return [:] }
        var map: [String: URL] = [:]
        var misses: [String] = []
        for path in paths {
            if let cached = await SignedURLStore.shared.cached(path) { map[path] = cached }
            else { misses.append(path) }
        }
        guard !misses.isEmpty else { return map }

        // One `SignedURLResult` per requested path, success or failure, never a thrown error for
        // an individual path, so a deleted object or an RLS denial among the misses can't take
        // the rest of the batch down. A failed path is just absent from `map`, exactly like the
        // old per-path `try?` did: the caller already treats a missing entry as "not resolved
        // yet, try again later", nothing here should cache a placeholder for it.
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

    // MARK: - Mark developed

    func markDevelopedIfReady() async {
        let readyIds = loadedPhotos
            .filter { $0.isReady && !$0.isDeveloped }
            .map(\.id.uuidString)

        guard !readyIds.isEmpty else { return }

        // One UPDATE for the whole batch, not one round-trip per photo. This runs on initial
        // Darkroom load, every pagination page, and the 60-second refresh poll, a batch of, say,
        // 30 shots that just crossed their develop time was firing 30 sequential network writes
        // while the user waited. `deletePhotos` already batches this way with `.in()`.
        try? await QueryBatch.forEachChunk(readyIds) { chunk in
            _ = try await supabase
                .from("photos")
                .update(["is_developed": true])
                .in("id", values: chunk)
                .execute()
        }

        await MainActor.run {
            for i in loadedPhotos.indices where readyIds.contains(loadedPhotos[i].id.uuidString) {
                loadedPhotos[i].isDeveloped = true
            }
        }
    }
}

// MARK: - Failed upload record

/// Fetches a single photo by id.
///
/// Was DEBUG-only, for a screenshot launch argument. The look-back widget needs it in every
/// build: a widget tap names a photo that is very often outside the Darkroom's loaded page, so
/// there is nothing to look it up in and it has to be fetched.
///
/// RLS on `photos` already gates this to owner / roll-member / shared-to-feed, so an id from
/// anywhere cannot widen what an account can see. Returns nil — a graceful no-op — when the photo
/// does not exist or is not visible to this session.
extension PhotoService {
    func fetchPhoto(id: UUID) async -> Photo? {
        (try? await lookUpPhoto(id: id)) ?? nil
    }

    /// `fetchPhoto(id:)` for a widget tap, which has to tell "not there" from "couldn't ask": nil
    /// is the server answering with nothing this session can see, a throw is the request failing.
    /// See `PushLookupOutcome`.
    func lookUpPhoto(id: UUID) async throws -> Photo? {
        let rows: [Photo] = try await supabase
            .from("photos")
            .select()
            .eq("id", value: id.uuidString)
            .limit(1)
            .execute()
            .value
        return rows.first
    }
}

#if DEBUG
import UIKit

extension PhotoService {
    /// Debug-only: seeds the signed-in user's Darkroom with placeholder photos so the grid
    /// + reveal animation can be exercised in the Simulator (which has no camera). Generates
    /// gradient images, uploads them through the real storage path, and inserts rows with a
    /// mix of already-developed and still-developing timestamps. Never compiled for release.
    /// `count` beyond the handful of hand-picked offsets below is purely for pagination testing
    /// (`fetchRollPhotos` pages at 100, so a roll needs 100+ developed rows to reproduce the
    /// viewer-truncation bug at all): those extra rows reuse ONE uploaded image instead of paying
    /// for `count` separate storage uploads, which would make seeding a 130-photo roll take
    /// minutes instead of seconds.
    func seedDemoPhotos(userId: UUID, rollId: UUID? = nil, count: Int = 6) async {
        // Negative = already developed (shows the reveal); positive = still developing.
        let offsets: [TimeInterval] = [-86_400, -3_600, -600, -120, 60, 150]
        // Two bursts among the DEVELOPED shots (indices 0-3, the negative offsets), roll seeding
        // only: exercises `RollDetailView`'s stack-collapse UI without needing a real burst
        // capture, which the Simulator (no camera) can never produce. Each burst deliberately
        // gives its SECOND frame the higher sharpness, so the collapsed cover is provably NOT
        // just "whichever frame came first" when screenshotting the fanned/collapsed states.
        let burstA = rollId != nil ? UUID() : nil
        let burstB = rollId != nil ? UUID() : nil
        let burstGroups: [UUID?] = [burstA, burstA, burstB, burstB, nil, nil]
        let sharpnesses: [Double?] = [0.35, 0.9, 0.85, 0.4, nil, nil]
        for (i, offset) in offsets.enumerated() {
            guard let data = Self.makeDemoImage(seed: i) else { continue }
            let photoId = UUID()
            let path = "\(userId.uuidString.lowercased())/\(photoId.uuidString.lowercased()).jpg"
            do {
                try await supabase.storage
                    .from("photos")
                    .upload(path, data: data, options: FileOptions(contentType: "image/jpeg"))

                let payload = InsertPhoto(
                    id: photoId, userId: userId, rollId: rollId,
                    storagePath: path,
                    developsAt: Date.now.addingTimeInterval(offset),
                    burstGroup: burstGroups[i], sharpness: sharpnesses[i]
                )
                let inserted: Photo = try await supabase
                    .from("photos")
                    .insert(payload).select().single().execute().value
                loadedPhotos.insert(inserted, at: 0)
                print("[seed] inserted photo \(i + 1) at \(path)")
            } catch {
                uploadError = error.localizedDescription
                print("[seed] FAILED photo \(i + 1): \(error)")
            }
        }
        let extra = count - offsets.count
        if extra > 0, let data = Self.makeDemoImage(seed: 99) {
            let sharedId = UUID()
            let sharedPath = "\(userId.uuidString.lowercased())/\(sharedId.uuidString.lowercased()).jpg"
            do {
                try await supabase.storage
                    .from("photos")
                    .upload(sharedPath, data: data, options: FileOptions(contentType: "image/jpeg"))
                // All developed (well in the past) and a minute apart, so `develops_at` (the
                // column `fetchRollPhotos` pages on) has real distinct values to cursor through
                // rather than a tie on every row.
                let payloads = (0..<extra).map { i in
                    InsertPhoto(
                        id: UUID(), userId: userId, rollId: rollId,
                        storagePath: sharedPath, thumbPath: sharedPath, feedPath: sharedPath,
                        developsAt: Date.now.addingTimeInterval(-172_800 - Double(i) * 60)
                    )
                }
                try await supabase.from("photos").insert(payloads).execute()
                print("[seed] bulk inserted \(extra) developed photos sharing \(sharedPath)")
            } catch {
                uploadError = error.localizedDescription
                print("[seed] bulk insert FAILED: \(error)")
            }
        }
        print("[seed] done, userId=\(userId), total requested=\(count)")
    }

    private static func makeDemoImage(seed: Int) -> Data? {
        let size = CGSize(width: 900, height: 1200)
        let hues: [CGFloat] = [0.06, 0.55, 0.85, 0.33, 0.0, 0.70]
        let h = hues[seed % hues.count]
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            let colors = [
                UIColor(hue: h, saturation: 0.55, brightness: 0.85, alpha: 1).cgColor,
                UIColor(hue: h, saturation: 0.70, brightness: 0.32, alpha: 1).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero,
                                      end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let text = "\(seed + 1)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 240, weight: .thin),
                .foregroundColor: UIColor.white.withAlphaComponent(0.85)
            ]
            let ts = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: (size.width - ts.width) / 2, y: (size.height - ts.height) / 2),
                      withAttributes: attrs)
        }
        return image.jpegData(compressionQuality: 0.85)
    }
}
#endif

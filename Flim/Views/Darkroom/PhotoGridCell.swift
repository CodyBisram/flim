import SwiftUI
import UIKit
import ImageIO

struct PhotoGridCell: View {
    @Environment(\.flimAccent) private var accent
    let photo: Photo
    let signedURL: URL?
    /// The roll this shot belongs to (shown so roll photos are distinguishable in the Darkroom).
    var rollName: String? = nil
    /// Whether this tile should show its own "develops in HH:MM:SS" countdown. The personal
    /// Darkroom grid has no other time display, so its tiles keep the real countdown; roll
    /// detail screens already show "Develops in Xh Xm" for the whole roll in a header (every
    /// shot in a roll develops together), so their tiles pass `false` and get a quiet animated
    /// hourglass instead of repeating the same number on every tile.
    var showsCountdown: Bool = true
    /// Whether this photo already has a post on the signed-in user's page. Quiet on purpose: most
    /// tiles in a Darkroom grid are unshared, so only the minority (shared) state gets a mark
    /// rather than every tile carrying a badge.
    var isShared: Bool = false

    var body: some View {
        // A clear 3:4 anchor sizes each cell from the COLUMN width, never from the image
        // fills it as an overlay and is clipped, so a `scaledToFill` photo can never overflow
        // its slot and overlap neighbours.
        Color.clear
            .aspectRatio(FlimTheme.frameAspect, contentMode: .fit)
            .overlay {
                if photo.isReady {
                    CachedImage(url: signedURL, maxPixel: 400, cacheKey: photo.displayPath) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        ShimmerPlaceholder(cornerRadius: 4)
                    }
                } else {
                    developingPlaceholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            // A small roll tag on developed roll shots, so you know which are shared.
            .overlay(alignment: .bottomLeading) {
                if photo.isReady, let rollName {
                    Label(rollName, systemImage: "film.stack")
                        .font(.system(size: 9, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.45), in: Capsule())
                        .padding(5)
                }
            }
            // A quiet mark on the shared minority, not the unshared majority: matches the roll
            // tag's corner-scrim treatment so the grid doesn't grow a second visual language.
            // Fixed size rather than `flimFont`, same reasoning as the roll tag right above: a
            // glyph living in a small fixed badge just clips if Dynamic Type scales it, and the
            // app-wide `flimDynamicTypeCeiling()` already bounds how far that growth can go.
            .overlay(alignment: .topTrailing) {
                if photo.isReady, isShared {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Circle().fill(.black.opacity(0.45)))
                        .padding(5)
                } else if photo.isReady, photo.isDeadFrame {
                    // The phone's own verdict at capture (`CaptureAnalysis.MissRule`): a black or
                    // smeared frame. A label, not a hide; the frame is still yours to open, post,
                    // or delete. Neutral white on the same scrim as the shared check so the grid
                    // stays two-tone.
                    Text("Missed?")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Capsule().fill(.black.opacity(0.5)))
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(photo.isReady
                ? "Photo\(rollName.map { " from \($0)" } ?? ""), \(photo.takenAt.formatted(date: .abbreviated, time: .omitted))\(isShared ? ", posted to your page" : "")"
                : "Developing photo")
            .accessibilityAddTraits(photo.isReady ? .isButton : [])
    }

    private var developingPlaceholder: some View {
        ZStack {
            Color(red: 0.08, green: 0.06, blue: 0.05)
            GrainOverlay()
            VStack(spacing: 6) {
                if showsCountdown {
                    Image(systemName: "hourglass")
                        .font(.system(size: 14, weight: .ultraLight))
                        .foregroundStyle(accent.opacity(0.8))

                    // TimelineView fires once per second, no external timer needed
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        Text(countdown(at: timeline.date))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color(white: 0.35))
                    }
                } else {
                    AnimatedHourglass(size: 16, color: FlimTheme.textTertiary)
                }

                // The word that used to sit here is gone. The tile said "developing" twice, once
                // as the animated hourglass above and once as an 8pt label at `white(0.25)`,
                // which measures about 1.7:1 and is the only genuinely illegible type in the
                // app. Raising it to the 11pt floor would have fixed the contrast and made
                // things worse: at tracking 2 it runs about 100pt wide in a 128pt cell, on every
                // developing tile in the grid at once. Deleting it removes the problem instead
                // of amplifying it, the hourglass already carries the meaning as texture, and
                // VoiceOver reads "Developing photo" from the cell's own label either way.
                //
                // The `rollName` branch it replaced was unreachable: the component's one call
                // site (`RollDetailView.photoGrid`) passes no `rollName` at all.
            }
        }
    }

    private func countdown(at date: Date) -> String {
        let seconds = max(0, Int(photo.developsAt.timeIntervalSince(date)))
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

// MARK: - Loading skeleton

/// A shimmering placeholder grid shown while the Darkroom loads, feels faster and more
/// finished than a bare spinner.
struct LoadingGrid: View {
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 2) {
            ForEach(0..<12, id: \.self) { _ in
                ShimmerPlaceholder(cornerRadius: 4)
                    .aspectRatio(FlimTheme.frameAspect, contentMode: .fit)
            }
        }
        .padding(.horizontal, 2)
        .accessibilityHidden(true)
    }
}

// MARK: - Cached image

/// In-memory cache of *downsampled* decoded images, keyed by URL + target size. Full-res
/// camera photos are many megabytes decoded; caching a screen-sized (or thumbnail-sized)
/// version keeps memory low so entries aren't evicted, which is what made opening a photo
/// slow (the full image had to be re-downloaded and re-decoded every time).
enum ImageCache {
    static let shared: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        // A count limit alone doesn't bound memory: these entries are DECODED bitmaps, and a
        // feed-card image (1400px long edge) is ~10MB decoded, so 300 of them is gigabytes.
        // Without a cost limit, NSCache only sheds under system memory pressure, which for a
        // foreground app tends to arrive as a jetsam kill rather than a graceful eviction.
        //
        // DO NOT TIGHTEN THIS WITHOUT DOING THE ARITHMETIC. It is a backstop against the
        // pathological case, NOT a working-set target. A Darkroom grid thumbnail is requested at
        // maxPixel 400, which `downsample` multiplies by the screen scale, so it decodes to
        // ~1200px: about 4MB each, and a 3-column grid keeps a dozen-plus on screen at once. An
        // earlier 96MB limit here held barely ~20 of them, so cells were evicted while still
        // near the viewport and reloaded from disk asynchronously, which showed up as tiles that
        // stayed blank until you scrolled them off and back. 300MB leaves the normal working set
        // untouched while still capping the 300-entry worst case at something survivable.
        cache.totalCostLimit = 300 * 1024 * 1024
        // Nothing here is needed while the app is in the background, and up to 300MB of decoded
        // bitmaps left resident makes this process one of the first iOS kills to reclaim memory,
        // which turns the next open into a cold launch. Views on screen keep their own reference
        // to the image they show, so emptying the cache never blanks a visible photo; everything
        // else comes back from disk (already decoded off the main thread) on the next look.
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            cache.removeAllObjects()
        }
        return cache
    }()

    /// Inserts with the image's decoded byte size as its cost, so `totalCostLimit` is meaningful.
    /// Always use this instead of `setObject(_:forKey:)`, an entry inserted without a cost counts
    /// as zero and can never trigger eviction.
    static func set(_ image: UIImage, forKey key: NSString) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        shared.setObject(image, forKey: key, cost: cost)
    }
}

/// A persistent, on-disk cache of downsampled JPEGs. Keyed by the storage PATH (not the signed
/// URL, whose token changes each session) + target size, so a photo you've already seen loads
/// instantly on the next scroll-back or app launch instead of re-downloading.
enum DiskImageCache {
    private static let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("flim-images", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// A stable (across-launch) filename hash, String.hashValue is randomized per process.
    private static func file(_ key: String) -> URL {
        var h: UInt64 = 5381
        for b in key.utf8 { h = (h &* 33) &+ UInt64(b) }
        return dir.appendingPathComponent(String(h, radix: 16))
    }

    static func load(_ key: String) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let url = file(key)
            guard let data = try? Data(contentsOf: url) else { return nil }
            touch(url)
            // `UIImage(data:)` alone only wraps the JPEG; the actual decode happened later, on the
            // main thread, the first time the image was drawn, which is a hitch per tile on every
            // cold scroll. Decoding here, in the detached task, hands the view a ready bitmap.
            guard let image = UIImage(data: data) else { return nil }
            return image.preparingForDisplay() ?? image
        }.value
    }

    static func save(_ image: UIImage, key: String) {
        Task.detached(priority: .background) {
            guard let data = image.jpegData(compressionQuality: 0.9) else { return }
            try? data.write(to: file(key), options: .atomic)
            noteWrite(bytes: data.count)
        }
    }

    /// The on-disk budget `trim` holds the cache to. The directory lives in Caches, so the system
    /// can still purge it under storage pressure; 200MB was under a week of feed, so photos seen
    /// a few days ago were already being downloaded again.
    static let maxBytes = 600 * 1024 * 1024

    /// Bytes written since the last trim. Trimming only at launch let a long session sail past
    /// the budget; now every `trimEvery` bytes written schedules a trim, which is cheap
    /// (a directory listing) and keeps the cache near its budget during the session too.
    private static let writeCounter = WriteCounter()
    static let trimEvery = 32 * 1024 * 1024

    private static func noteWrite(bytes: Int) {
        if writeCounter.add(bytes, threshold: trimEvery) { trim() }
    }

    /// Whether `written` bytes since the last trim crosses the line. Pure, for tests.
    static func shouldTrim(writtenSinceTrim: Int, every: Int = trimEvery) -> Bool {
        writtenSinceTrim >= every
    }

    /// A tiny lock-guarded counter; the writers run on detached background tasks.
    final class WriteCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var written = 0
        /// Adds and reports whether the threshold was crossed, resetting when it was.
        func add(_ bytes: Int, threshold: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            written += bytes
            guard written >= threshold else { return false }
            written = 0
            return true
        }
    }

    /// Bumps a cache file's modification date on a hit, so `trim`'s oldest-first eviction is
    /// LRU-ish rather than pure FIFO-by-write-time. Reads never used to touch the file at all, so
    /// a tile revisited constantly (the newest night's thumbnails, the one photo everyone keeps
    /// reopening) aged out on exactly the same schedule as one nobody has looked at since the day
    /// it was written, the file that ends up evicted first at scale is the one most likely to be
    /// re-downloaded again immediately after.
    ///
    /// Only touches files older than a day, so a session that reads the same tile repeatedly (a
    /// grid scroll passing back over already-visible cells) doesn't turn into constant metadata
    /// churn for no ordering benefit within that same day.
    private static func touch(_ url: URL) {
        Task.detached(priority: .background) {
            let fm = FileManager.default
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let modified = attrs[.modificationDate] as? Date,
                  modified.timeIntervalSinceNow < -86400
            else { return }
            try? fm.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path)
        }
    }

    /// The ORIGINAL downloaded bytes for a storage path, before any downsampling.
    ///
    /// The sized caches above key on `path|maxPixel`, so the same file requested at two sizes was
    /// two entries and, more importantly, two DOWNLOADS. The Activity list asks for `displayPath`
    /// at 88 while every grid asks for the same file at 400, so opening Activity re-fetched
    /// thumbnails already sitting on the device. Keeping the raw bytes under a size-independent
    /// key means the second size downsamples locally instead of going back to the network.
    ///
    /// Deliberately in the same directory as the sized entries, so `trim()` bounds it too without
    /// a second budget to keep in sync.
    /// Whether this path's raw bytes are on the device, without reading them.
    static func hasRaw(path: String) -> Bool {
        FileManager.default.fileExists(atPath: file("raw|" + path).path)
    }

    static func loadRaw(path: String) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            let url = file("raw|" + path)
            guard let data = try? Data(contentsOf: url) else { return nil }
            touch(url)
            return data
        }.value
    }

    static func saveRaw(_ data: Data, path: String) {
        Task.detached(priority: .background) {
            try? data.write(to: file("raw|" + path), options: .atomic)
            noteWrite(bytes: data.count)
        }
    }

    /// Deletes every cached image. Exists for one reason: a bug can write the WRONG photo's
    /// bytes under a path's keys (the feed's index-keyed URL bug did exactly that, and the
    /// profile grid then served the wrong photograph from cache, indefinitely), and there is
    /// no way to tell a poisoned entry from an honest one after the fact. The caller gates
    /// this behind a one-shot flag; the cost is one cold re-download of whatever is looked
    /// at next.
    static func purgeAll() {
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Keep the cache bounded, delete the oldest files if it exceeds `maxBytes`. Run at launch.
    ///
    /// "Oldest" is modification date, which `load`/`loadRaw` now bump on every cache hit (via
    /// `touch`, throttled to once a day per file), so this is LRU-ish rather than pure
    /// FIFO-by-write-time: a file that keeps getting read stays fresh and survives a trim, a file
    /// nobody has revisited since it was written ages out first, regardless of which one was
    /// downloaded earlier.
    static func trim(maxBytes: Int = DiskImageCache.maxBytes) {
        Task.detached(priority: .background) {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
            var infos: [(url: URL, date: Date, size: Int)] = files.compactMap {
                guard let v = try? $0.resourceValues(forKeys: Set(keys)),
                      let d = v.contentModificationDate, let s = v.fileSize else { return nil }
                return ($0, d, s)
            }
            var total = infos.reduce(0) { $0 + $1.size }
            guard total > maxBytes else { return }
            infos.sort { $0.date < $1.date }   // oldest first
            for info in infos where total > maxBytes {
                try? fm.removeItem(at: info.url)
                total -= info.size
            }
        }
    }
}

struct CachedImage<Content: View, Placeholder: View>: View {
    let url: URL?
    /// Longest-edge target in points; the image is downsampled to this (× screen scale).
    var maxPixel: CGFloat = 1600
    /// A stable storage path, if known, lets the image load from cache before a URL is resolved
    /// (instant on cold launch) and survive new signed-URL tokens.
    var cacheKey: String? = nil
    /// Called once when the load fails (network error, or the object no longer exists, e.g. it
    /// was deleted after a caller resolved its signed URL). Most call sites just show the built-in
    /// retry tile; a slideshow can use this to skip the frame instead.
    var onFailure: (() -> Void)? = nil
    /// Called whenever a decode actually lands, from any cache tier or a fresh network fetch,
    /// with the decoded image's pixel size. A diagnostic hook only: every caller but the roll
    /// viewer's own aspect-mismatch logging leaves this nil and pays nothing extra.
    var onDecoded: ((CGSize) -> Void)? = nil
    /// The curve the image fades in on when it arrives from the network. Default everywhere is
    /// the app's long-standing `easeIn`; the REVEAL passes an `easeOut` instead, because it is
    /// the one surface where the arrival lands under a clearing blur and an easeIn holds the
    /// photograph near-invisible and then rushes it in at the very end. Opt-in on purpose: this
    /// is a reveal decision, not an app-wide one.
    var fadeIn: Animation = .easeIn(duration: 0.3)
    @ViewBuilder var content: (Image) -> Content
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var uiImage: UIImage?
    @State private var shown = false
    @State private var failed = false
    /// A URL signed fresh on retry (see `retry`), remembered with the path it was signed for;
    /// used only while this view still shows that path, so a cell that moves on to another
    /// rendition or another photo never loads the old bytes under the new key.
    @State private var resigned: (path: String, url: URL)?
    /// The path a failed load already re-signed on its own (see `load`), so it happens once per
    /// path and a second failure shows the retry instead of looping.
    @State private var autoResignedPath: String?
    // Bumped at the start of every `load()` call and captured locally by that call. The decode
    // underneath `DiskImageCache.load`/`ImageLoader.fetch` runs on `Task.detached`, which is NOT
    // part of the tree `.task(id:)` cancels, so an old call's awaits can still resolve after a
    // newer one already started (a fast id change while a slow network fetch is in flight). Each
    // of the three writes below that follow an `await` checks its own captured generation is
    // still current before touching state, so only the load the view actually wants can win.
    @State private var loadGeneration = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            if let uiImage {
                content(Image(uiImage: uiImage)).opacity(shown ? 1 : 0)
            } else if failed {
                // Graceful failure instead of shimmering forever, tap to retry.
                Button { Task { await retry() } } label: {
                    Rectangle().fill((AppInfo.is17 ? FlimTheme.well : Color.white.opacity(0.04)))
                        .overlay {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .medium))
                                // The desk's own ink: white at half strength vanished on Paper.
                                .foregroundStyle(AppInfo.is17 ? FlimTheme.textSecondary : .white.opacity(0.5))
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Photo didn't load. Retry")
            } else {
                placeholder()
            }
        }
        // Re-run when the URL resolves (nil → signed) too, not just when the stable key changes.
        //
        // `maxPixel` is in here because it is no longer always a literal. The Darkroom rack now
        // derives it from a MEASURED width, and a measured value can change while the view stays
        // mounted, whereas SwiftUI keeps a child's `@State` across a body re-evaluation that only
        // changes a non-identity parameter. Without this the first decode would be kept and the
        // view would go on showing a photograph rendered for a different size: not the wrong
        // photograph, but the wrong resolution, and it would never self-correct until the cell
        // was scrolled out of the lazy stack's mounted range and rebuilt. `Int` because that is
        // exactly what the cache keys are truncated to, so this can never re-run for a change
        // too small to produce a different cache entry.
        .task(id: "\(cacheKey ?? "")|\(url?.absoluteString ?? "")|\(Int(maxPixel))") { await load() }
    }

    /// Retry after a failure. The URL this view was given may be the reason it failed: a
    /// signed link that expired while the screen stayed open. `ImageLoader` already drops such
    /// a link from the shared store on 401/403, but that does not change the URL this view
    /// holds, so a plain reload would fail the same way until the parent refreshed. When the
    /// cache key is a storage path (every grid and cover passes one), sign it again here and
    /// load from that. One bounded step, no loop: a second failure shows the retry again.
    private func retry() async {
        if let path = cacheKey, path.contains("/"), !path.hasPrefix("http") {
            let fresh = try? await supabase.storage.from("photos")
                .createSignedURL(path: path, expiresIn: Int(SignedURLStore.ttl))
            // The view may have moved to another path while signing; then this URL is not ours.
            guard cacheKey == path else { return }
            if let fresh {
                await SignedURLStore.shared.store(fresh, for: path)
                guard cacheKey == path else { return }
                resigned = (path, fresh)
            }
        }
        await load()
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        failed = false
        // Try the caches by stable key first, this can hit before any URL is resolved.
        if let key = cacheKey {
            let memKey = "\(key)|\(Int(maxPixel))" as NSString
            if let cached = ImageCache.shared.object(forKey: memKey) {
                uiImage = cached; shown = true; onDecoded?(cached.size); return
            }
            // Disk, then this path's raw bytes downsampled locally. The raw tier matters here, not
            // just inside `fetch`: a download whose decode kept the source's size is stored ONCE,
            // as raw bytes (see `ImageLoader.needsSizedEntry`), so a cold launch that checked only
            // the sized entry would sit on the placeholder until a URL was signed.
            if let disk = await ImageLoader.peek(cacheKey: key, maxPixel: maxPixel, scale: displayScale) {
                guard generation == loadGeneration else { return }
                uiImage = disk; shown = true; onDecoded?(disk.size); return
            }
        }
        let override = (resigned?.path == cacheKey) ? resigned?.url : nil
        guard let url = override ?? url else { uiImage = nil; return }
        if cacheKey == nil {
            let memKey = "\(url.absoluteString)|\(Int(maxPixel))" as NSString
            if let cached = ImageCache.shared.object(forKey: memKey) {
                uiImage = cached; shown = true; onDecoded?(cached.size); return
            }
        }
        uiImage = nil
        shown = false
        guard let image = await ImageLoader.fetch(url: url, maxPixel: maxPixel, scale: displayScale, cacheKey: cacheKey) else {
            guard generation == loadGeneration else { return }
            // The usual reason is a link that expired while the screen stayed open: every
            // long-lived surface (feed cards, the Rolls covers, profiles, the pager) signs once and
            // keeps the URL, and after an hour in the background its unseen frames all failed
            // with "This shot didn't load" until someone tapped Retry (audit PF-1). So sign the
            // path again and try once more on our own before showing anything, unless this load
            // already used a fresh signature.
            if let key = cacheKey, key.contains("/"), !key.hasPrefix("http"),
               autoResignedPath != key, resigned?.path != key {
                autoResignedPath = key
                await retry()
                return
            }
            failed = true   // network/decode failed → show retry, not endless shimmer
            onFailure?()
            return
        }
        guard generation == loadGeneration else { return }
        uiImage = image
        onDecoded?(image.size)
        if reduceMotion {
            shown = true
        } else {
            withAnimation(fadeIn) { shown = true }
        }
    }
}

// MARK: - Image loading (shared by CachedImage + prefetch)

/// Loads a downsampled image through memory → disk → network, caching in both. Shared so a
/// prefetcher can warm the cache for cells that aren't visible yet.
enum ImageLoader {
    /// `cacheKey` (a stable storage path) keys both caches when provided, so a photo survives
    /// new signed-URL tokens AND can be found before a URL is even resolved. Falls back to the
    /// URL when nil.
    static func fetch(url: URL, maxPixel: CGFloat, scale: CGFloat, cacheKey: String? = nil) async -> UIImage? {
        if let cached = await peek(url: url, maxPixel: maxPixel, scale: scale, cacheKey: cacheKey) {
            return cached
        }
        // One download per asset at a time. A prefetch and the cell that just scrolled into view
        // used to fetch the same bytes side by side; now the second waits on the first's task.
        let memKeyStr = cacheKey.map { "\($0)|\(Int(maxPixel))" } ?? "\(url.absoluteString)|\(Int(maxPixel))"
        return await InFlightLoads.shared.run(key: memKeyStr) {
            await download(url: url, maxPixel: maxPixel, scale: scale, cacheKey: cacheKey)
        }
    }

    /// The loader's own session, with no `URLCache`. The shared session filed every image response
    /// in the system URL cache too, a third copy on disk beside the sized and raw entries, and one
    /// keyed by a signed URL whose token changes every session, so it was never read back.
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    /// Whether a decode needs its own sized entry on disk beside the raw bytes.
    ///
    /// Every download used to be stored twice: the raw bytes under `raw|path`, and the downsampled
    /// decode re-encoded at q0.9 under `path|size`. When the decode is no smaller than the source
    /// (a 500px thumbnail rendition asked for at 400pt x 3), that second file is the same pixels
    /// again, and half the cache went to duplicates. Then the raw bytes are the only copy, and
    /// `peek` downsamples them on a hit. Nothing is keyed differently: `raw|path` still holds
    /// exactly what `path` returned, and `path|size` is either written as before or not at all.
    ///
    /// Without raw bytes (no stable path) or a known source size, the sized entry is the only way
    /// back to this image, so it is always written.
    static func needsSizedEntry(decodedLongEdge: Int, sourceLongEdge: Int?, hasRaw: Bool) -> Bool {
        guard hasRaw, let sourceLongEdge, sourceLongEdge > 0 else { return true }
        return decodedLongEdge < sourceLongEdge
    }

    private static func download(url: URL, maxPixel: CGFloat, scale: CGFloat, cacheKey: String?) async -> UIImage? {
        guard let (data, response) = try? await session.data(from: url) else { return nil }
        if let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
            // The signature expired or was revoked. Forget it so the next request signs a fresh
            // one, instead of every retry reusing a URL the server has already refused.
            if let cacheKey { await SignedURLStore.shared.invalidate(cacheKey) }
            return nil
        }
        guard let decoded = await downsample(data: data, maxPixel: maxPixel, scale: scale) else { return nil }
        let image = decoded.image
        let memKey = (cacheKey.map { "\($0)|\(Int(maxPixel))" } ?? "\(url.absoluteString)|\(Int(maxPixel))") as NSString
        let diskKey = cacheKey.map { "\($0)|\(Int(maxPixel))" } ?? "\(url.path)|\(Int(maxPixel))"
        ImageCache.set(image, forKey: memKey)
        if let cacheKey { DiskImageCache.saveRaw(data, path: cacheKey) }
        if needsSizedEntry(decodedLongEdge: longEdge(image), sourceLongEdge: decoded.sourceLongEdge,
                           hasRaw: cacheKey != nil) {
            DiskImageCache.save(image, key: diskKey)
        }
        return image
    }

    private static func longEdge(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 0 }
        return max(cg.width, cg.height)
    }

    /// The cache-only portion of `fetch`: memory, then disk, then the same photo's raw bytes
    /// downsampled locally for a DIFFERENT size, never the network. Split out so a caller that
    /// must not spend new egress under any circumstance (compositing the roll's contact sheet
    /// from whatever the reveal or grid already downloaded this session) can ask for exactly
    /// that, while `fetch` still falls all the way through to a real download for every other
    /// caller in the app.
    static func peek(url: URL, maxPixel: CGFloat, scale: CGFloat, cacheKey: String? = nil) async -> UIImage? {
        let memKeyStr = cacheKey.map { "\($0)|\(Int(maxPixel))" } ?? "\(url.absoluteString)|\(Int(maxPixel))"
        let diskKey = cacheKey.map { "\($0)|\(Int(maxPixel))" } ?? "\(url.path)|\(Int(maxPixel))"
        return await peek(memKey: memKeyStr as NSString, diskKey: diskKey, rawPath: cacheKey,
                          maxPixel: maxPixel, scale: scale)
    }

    /// `peek` by stable path alone, for a view that has no signed URL yet. Same keys as the
    /// URL-taking form with a `cacheKey`, so both find the same entries.
    static func peek(cacheKey: String, maxPixel: CGFloat, scale: CGFloat) async -> UIImage? {
        let key = "\(cacheKey)|\(Int(maxPixel))"
        return await peek(memKey: key as NSString, diskKey: key, rawPath: cacheKey, maxPixel: maxPixel, scale: scale)
    }

    private static func peek(memKey: NSString, diskKey: String, rawPath: String?,
                             maxPixel: CGFloat, scale: CGFloat) async -> UIImage? {
        if let cached = ImageCache.shared.object(forKey: memKey) { return cached }

        if let disk = await DiskImageCache.load(diskKey) {
            ImageCache.set(disk, forKey: memKey)
            return disk
        }

        // Before giving up, check whether these exact bytes were already downloaded, for a
        // DIFFERENT size, or for this one when the decode kept the source's size and so was
        // never stored separately. Only possible with a stable path; a URL-keyed entry carries a
        // token that changes, so there'd be nothing to match on.
        if let rawPath, let raw = await DiskImageCache.loadRaw(path: rawPath),
           let decoded = await downsample(data: raw, maxPixel: maxPixel, scale: scale) {
            let image = decoded.image
            ImageCache.set(image, forKey: memKey)
            if needsSizedEntry(decodedLongEdge: longEdge(image), sourceLongEdge: decoded.sourceLongEdge, hasRaw: true) {
                DiskImageCache.save(image, key: diskKey)
            }
            return image
        }
        return nil
    }

    /// Warm the cache for upcoming cells (fire-and-forget, low priority). Pass the same cacheKey
    /// the views use, or the prefetched image won't be found.
    ///
    /// Capped at `maxConcurrent` in flight. This used to spawn one detached task per item with no
    /// limit, so warming a 75-shot roll queued 75 downloads at once; URLSession allows ~6
    /// connections per host, so the cells the user is actually looking at ended up waiting behind
    /// a queue of images they hadn't scrolled to yet, and prefetching made first paint SLOWER.
    /// The cap leaves headroom under that limit for the visible cells' own requests.
    static func prefetch(_ items: [(url: URL, cacheKey: String?)], maxPixel: CGFloat, scale: CGFloat,
                         maxConcurrent: Int = 4) {
        guard !items.isEmpty else { return }
        Task.detached(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var next = 0
                let limit = min(maxConcurrent, items.count)
                while next < limit {
                    let item = items[next]
                    group.addTask { _ = await fetch(url: item.url, maxPixel: maxPixel, scale: scale, cacheKey: item.cacheKey) }
                    next += 1
                }
                // Start the next item only as one finishes, keeping `limit` in flight.
                while await group.next() != nil, next < items.count {
                    let item = items[next]
                    group.addTask { _ = await fetch(url: item.url, maxPixel: maxPixel, scale: scale, cacheKey: item.cacheKey) }
                    next += 1
                }
            }
        }
    }

    /// Decodes `data` directly to a thumbnail no larger than `maxPixel` (× scale) on its longest
    /// edge, fast and low-memory, without ever fully decoding the original.
    /// Also reports the source's long edge in pixels, read from the header without decoding it,
    /// so the caller can tell whether the result is actually smaller (see `needsSizedEntry`).
    /// Nil when unknown, which the caller treats as "smaller", the safe side.
    private static func downsample(data: Data, maxPixel: CGFloat, scale: CGFloat) async -> (image: UIImage, sourceLongEdge: Int?)? {
        await Task.detached(priority: .userInitiated) {
            let srcOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, srcOptions) else {
                return UIImage(data: data).map { ($0, nil) }
            }
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let sourceLongEdge: Int? = {
                guard let w = props?[kCGImagePropertyPixelWidth] as? Int,
                      let h = props?[kCGImagePropertyPixelHeight] as? Int else { return nil }
                return max(w, h)
            }()
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel * scale
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return UIImage(data: data).map { ($0, nil) }
            }
            return (UIImage(cgImage: cg), sourceLongEdge)
        }.value
    }
}

// MARK: - Film grain

struct GrainOverlay: View {
    var body: some View {
        // A single pre-rendered noise tile, reused everywhere, vs a Canvas that re-drew
        // hundreds of random dots on every render (costly while scrolling a grid).
        Image(uiImage: Self.tile)
            .resizable(resizingMode: .tile)
            .allowsHitTesting(false)
            .accessibilityHidden(true)   // decorative grain
            .blendMode(.screen)
    }

    private static let tile: UIImage = {
        let side: CGFloat = 160
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        return renderer.image { ctx in
            let count = Int(side * side / 80)
            for _ in 0..<count {
                let x = CGFloat.random(in: 0...side)
                let y = CGFloat.random(in: 0...side)
                ctx.cgContext.setFillColor(UIColor.white.withAlphaComponent(CGFloat.random(in: 0.03...0.12)).cgColor)
                ctx.cgContext.fill(CGRect(x: x, y: y, width: 1.2, height: 1.2))
            }
        }
    }()
}


/// Coalesces concurrent loads of one asset into one task. Keyed by the same memory-cache key
/// `ImageLoader` files the result under, so "same asset" means "same bytes at the same size".
/// The entry is removed when the task finishes, whatever the outcome, so a failed download is
/// retried by the next caller rather than cached as a failure.
actor InFlightLoads {
    static let shared = InFlightLoads()
    private var tasks: [String: Task<UIImage?, Never>] = [:]

    func run(key: String, _ load: @escaping @Sendable () async -> UIImage?) async -> UIImage? {
        if let existing = tasks[key] { return await existing.value }
        let task = Task { await load() }
        tasks[key] = task
        let result = await task.value
        tasks[key] = nil
        return result
    }

    /// How many distinct assets are loading right now. For tests.
    var count: Int { tasks.count }
}

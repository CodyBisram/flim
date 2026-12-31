import Foundation
import Darwin

/// Notices when the main thread stops answering: the screen is frozen, taps do nothing.
///
/// Why (2026-12-20): people had the app freeze and force quit it, and all that reached us was
/// Apple's report a day later, with a stack and nothing about what was on screen. MetricKit also
/// says nothing about a freeze that clears by itself. This one is reported on the next launch at
/// the latest, with the recent events (`EventTrail`) and where the app was (`AppContext`).
///
/// How: a timer on a background queue sends the main thread a ping every `tick`, and waits for it
/// to be answered. A ping unanswered for `noteAfter` is a freeze: it goes in the recent events at
/// once, and a marker file is written, both from this queue, so they are on disk even if the app
/// never comes back. When the main thread answers, the freeze has ended: one of `reportAfter` or
/// longer is reported, and the marker is removed. A marker still there at the next launch was a
/// freeze the app was killed in (`reportUnfinished`). Either way the report has the main thread's
/// call stack from during the freeze (`FreezeStack`).
///
/// Only while the app is active: a suspended app answers nothing, and that is not a freeze. Off
/// while a debugger is attached, where every breakpoint would be one.
final class FreezeWatch: @unchecked Sendable {
    struct Config: Sendable {
        var tick: TimeInterval = 0.25
        var noteAfter: TimeInterval = 1
        var reportAfter: TimeInterval = 2
        /// What the main thread is stuck on is read at `noteAfter`, and again this far into a
        /// freeze that lasts.
        var resampleAfter: [TimeInterval] = [3, 8]
        var maxReportsPerLaunch = 5
    }

    static let shared = FreezeWatch(
        config: Config(), trail: .shared, markerURL: FreezeWatch.defaultMarkerURL,
        onReport: { duration, startedAt, stack in
            CrashReporter.shared.recordNote(
                kind: "freeze",
                detail: "freeze \(String(format: "%.1f", duration))s · after: \(AppContext.summary())"
                    + stuckIn(stack),
                occurredAt: startedAt, tree: stack?.json)
        })

    static var defaultMarkerURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("freeze-pending.json")
    }

    private let config: Config
    private let trail: EventTrail
    private let markerURL: URL
    /// On the main thread, once a freeze of `reportAfter` or longer has ended.
    private let onReport: @MainActor @Sendable (_ duration: TimeInterval, _ startedAt: Date, _ stack: FreezeStack?) -> Void

    private let queue = DispatchQueue(label: "com.flim.app.freeze-watch", qos: .userInitiated)
    // Everything below is confined to `queue`.
    private var timer: DispatchSourceTimer?
    private var pingId = 0
    /// The ping not yet answered: when it was sent, by the uptime clock and the wall clock.
    private var waiting: (id: Int, uptime: TimeInterval, date: Date)?
    private var noted = false
    private var sampler: MainThreadSampler?
    private var samples: [FreezeStack.Sample] = []
    private var reportsThisLaunch = 0

    init(config: Config, trail: EventTrail, markerURL: URL,
         onReport: @escaping @MainActor @Sendable (_ duration: TimeInterval, _ startedAt: Date, _ stack: FreezeStack?) -> Void) {
        self.config = config
        self.trail = trail
        self.markerURL = markerURL
        self.onReport = onReport
    }

    /// Starts watching (the app became active). Does nothing under a debugger.
    func resume() {
        guard !Self.debuggerAttached else { return }
        let sampler = MainThreadSampler()
        queue.async { [self] in
            guard timer == nil else { return }
            self.sampler = sampler
            samples = []
            waiting = nil
            noted = false
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + config.tick, repeating: config.tick, leeway: .milliseconds(50))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
        }
    }

    /// Stops watching (the app is leaving the front). Called on the main thread, which is
    /// therefore answering: anything pending was not a freeze that is still going on.
    func pause() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            waiting = nil
            if noted {
                noted = false
                try? FileManager.default.removeItem(at: markerURL)
            }
        }
    }

    private static func stuckIn(_ stack: FreezeStack?) -> String {
        guard let stack, !stack.summary.isEmpty else { return "" }
        return " · stuck in \(stack.summary)"
    }

    /// Called once at launch: a marker left behind means the last process was killed mid-freeze.
    @MainActor
    func reportUnfinished() {
        guard let data = try? Data(contentsOf: markerURL) else { return }
        let stack = FreezeStack.fromMarker(at: markerURL)
        try? FileManager.default.removeItem(at: markerURL)
        let note = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let startedAt = (note?["at"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)) ?? Date()
        let thermal = note?["thermal"] as? String ?? "unknown"
        CrashReporter.shared.recordNote(
            kind: "freeze", detail: "freeze never ended, the app was closed in it · thermal \(thermal)"
                + Self.stuckIn(stack),
            occurredAt: startedAt, tree: stack?.json)
    }

    /// Waits for the queue. For tests.
    func flush() { queue.sync {} }

    // MARK: - On `queue`

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if let waiting {
            let elapsed = now - waiting.uptime
            if !noted {
                guard elapsed >= config.noteAfter else { return }
                noted = true
                trail.log("freeze started", at: waiting.date)
                // First without the stack: looking addresses up can itself wait on the main thread,
                // and the app may not live that long.
                writeMarker(startedAt: waiting.date, stack: nil)
            } else {
                guard samples.count <= config.resampleAfter.count,
                      elapsed >= config.resampleAfter[samples.count - 1] else { return }
            }
            samples.append(.init(after: elapsed, addresses: sampler?.sample() ?? []))
            writeMarker(startedAt: waiting.date, stack: FreezeStack(samples))
            return
        }
        pingId += 1
        let id = pingId
        waiting = (id, now, Date())
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let answeredAt = ProcessInfo.processInfo.systemUptime
            queue.async { self.answered(id, at: answeredAt) }
        }
    }

    private func writeMarker(startedAt: Date, stack: FreezeStack?) {
        var marker: [String: Any] = ["at": startedAt.timeIntervalSince1970, "thermal": AppContext.thermalState]
        if let stack { marker.merge(stack.markerFields) { _, new in new } }
        if let data = try? JSONSerialization.data(withJSONObject: marker) {
            try? data.write(to: markerURL, options: .atomic)
        }
    }

    private func answered(_ id: Int, at answeredAt: TimeInterval) {
        guard let waiting, waiting.id == id else { return }
        self.waiting = nil
        guard noted else { return }
        noted = false
        let taken = samples
        samples = []
        try? FileManager.default.removeItem(at: markerURL)
        let duration = answeredAt - waiting.uptime
        trail.log("freeze ended \(String(format: "%.1f", duration))s")
        guard duration >= config.reportAfter, reportsThisLaunch < config.maxReportsPerLaunch else { return }
        reportsThisLaunch += 1
        let startedAt = waiting.date
        let onReport = self.onReport
        let stack = FreezeStack(taken)
        DispatchQueue.main.async { onReport(duration, startedAt, stack) }
    }

    private static var debuggerAttached: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }
}

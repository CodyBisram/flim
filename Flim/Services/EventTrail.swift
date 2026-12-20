import Foundation

/// The app's recent history, kept on disk: screens opening and closing, tab changes, the keyboard,
/// the app going to the background and back, heat, memory warnings, the camera starting and
/// stopping, freezes. Attached to every crash, hang and freeze row (`CrashReporter`), so a report
/// says what led up to it, not only where the code stopped.
///
/// Why on disk and off the main thread: the events that matter most are the ones just before the
/// app was killed, and the main thread may be the thing that is stuck. `log` can be called from
/// any thread; each event is appended to the file on this type's own queue, so it is there even if
/// the process never comes back. MetricKit hands a crash over on a later launch, up to a day later,
/// which is why two days are kept.
///
/// Names and states only, never anything a person wrote or whose photo it was.
final class EventTrail: @unchecked Sendable {
    static let shared = EventTrail(url: EventTrail.defaultURL)

    struct Event: Codable, Equatable, Sendable {
        /// Seconds since 1970.
        let t: Double
        let e: String
        var date: Date { Date(timeIntervalSince1970: t) }
    }

    /// The shape uploaded in `crash_diagnostics.recent_events`.
    struct Uploaded: Codable, Equatable, Sendable {
        let at: String
        let e: String
    }

    static let keep: TimeInterval = 48 * 3600
    static let maxEvents = 1500

    private let url: URL
    private let queue = DispatchQueue(label: "com.flim.app.event-trail", qos: .utility)
    /// Confined to `queue`.
    private var events: [Event] = []
    private var appendsSinceTrim = 0

    static var defaultURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("event-trail.jsonl")
    }

    init(url: URL) {
        self.url = url
        queue.sync {
            events = Self.read(url)
            trim(now: Date())
        }
    }

    /// Records one event. Safe from any thread, including while the main thread is stuck.
    func log(_ text: String, at date: Date = Date()) {
        let event = Event(t: date.timeIntervalSince1970, e: String(text.prefix(160)))
        queue.async { [self] in
            events.append(event)
            append(event)
            appendsSinceTrim += 1
            if appendsSinceTrim >= 200 { trim(now: Date()) }
        }
    }

    /// The events from `start` through `end`, the latest `limit` of them.
    func events(from start: Date, to end: Date, limit: Int = 80) -> [Event] {
        queue.sync {
            Array(events.filter { $0.t >= start.timeIntervalSince1970 && $0.t <= end.timeIntervalSince1970 }.suffix(limit))
        }
    }

    /// The window a report about `date` carries: the ten minutes before it and a minute after.
    func around(_ date: Date, limit: Int = 80) -> [Event] {
        events(from: date.addingTimeInterval(-600), to: date.addingTimeInterval(60), limit: limit)
    }

    /// Waits for every event logged so far to reach the file. For tests.
    func flush() { queue.sync {} }

    static func uploaded(_ events: [Event]) -> [Uploaded] {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return events.map { Uploaded(at: format.string(from: $0.date), e: $0.e) }
    }

    // MARK: - File (all on `queue`)

    private static func read(_ url: URL) -> [Event] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(Event.self, from: Data($0.utf8)) }
    }

    private func append(_ event: Event) {
        guard var line = try? JSONEncoder().encode(event) else { return }
        line.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url, options: .atomic)
        }
    }

    /// Drops what is older than `keep` or past `maxEvents`, and rewrites the file to match.
    private func trim(now: Date) {
        appendsSinceTrim = 0
        let cutoff = now.timeIntervalSince1970 - Self.keep
        var kept = events.filter { $0.t >= cutoff }
        if kept.count > Self.maxEvents { kept.removeFirst(kept.count - Self.maxEvents) }
        guard kept.count != events.count || !FileManager.default.fileExists(atPath: url.path) else { return }
        events = kept
        let encoder = JSONEncoder()
        var data = Data()
        for event in kept {
            guard let line = try? encoder.encode(event) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        try? data.write(to: url, options: .atomic)
    }
}

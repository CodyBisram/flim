import XCTest
@testable import Flim

/// The recent-events log (EventTrail) and the freeze detector (FreezeWatch), each on its own
/// files in a temporary folder, so nothing here touches the app's real ones or uploads anything.
@MainActor
final class FreezeWatchTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testEventsSurviveARelaunchAndAreReadByWindow() {
        let url = dir.appendingPathComponent("trail.jsonl")
        let trail = EventTrail(url: url)
        let now = Date()
        trail.log("open viewer", at: now.addingTimeInterval(-900))
        trail.log("open post", at: now.addingTimeInterval(-30))
        trail.log("keyboard up", at: now.addingTimeInterval(-2))
        trail.flush()

        let reopened = EventTrail(url: url)
        XCTAssertEqual(reopened.around(now).map(\.e), ["open post", "keyboard up"],
                       "ten minutes before, never the event from fifteen")
        XCTAssertEqual(reopened.events(from: .distantPast, to: .distantFuture).count, 3)
        XCTAssertEqual(reopened.events(from: .distantPast, to: .distantFuture, limit: 1).map(\.e), ["keyboard up"])
        let uploaded = EventTrail.uploaded(reopened.around(now))
        XCTAssertEqual(uploaded.map(\.e), ["open post", "keyboard up"])
        XCTAssertTrue(uploaded[0].at.hasSuffix("Z"), uploaded[0].at)
    }

    func testEventsOlderThanTwoDaysAreDroppedOnLaunch() {
        let url = dir.appendingPathComponent("trail.jsonl")
        let trail = EventTrail(url: url)
        trail.log("old", at: Date().addingTimeInterval(-EventTrail.keep - 60))
        trail.log("new")
        trail.flush()
        XCTAssertEqual(EventTrail(url: url).events(from: .distantPast, to: .distantFuture).map(\.e), ["new"])
    }

    func testABlockedMainThreadIsLoggedReportedAndCleared() {
        let trail = EventTrail(url: dir.appendingPathComponent("trail.jsonl"))
        let marker = dir.appendingPathComponent("freeze.json")
        var reported: [TimeInterval] = []
        let watch = FreezeWatch(
            config: .init(tick: 0.05, noteAfter: 0.3, reportAfter: 0.6, resampleAfter: [], maxReportsPerLaunch: 5),
            trail: trail, markerURL: marker,
            onReport: { duration, _, _ in reported.append(duration) })
        watch.resume()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))   // a few answered pings first

        Thread.sleep(forTimeInterval: 0.9)                         // the freeze
        watch.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "no marker written during the freeze")

        let ended = expectation(description: "reported")
        func poll() {
            if !reported.isEmpty { ended.fulfill() } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
            }
        }
        poll()
        wait(for: [ended], timeout: 3)
        watch.pause()
        watch.flush()
        trail.flush()

        XCTAssertEqual(reported.count, 1)
        XCTAssertGreaterThanOrEqual(reported[0], 0.6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "marker outlived the freeze")
        let events = trail.events(from: .distantPast, to: .distantFuture).map(\.e)
        XCTAssertTrue(events.contains("freeze started"), "\(events)")
        XCTAssertTrue(events.contains { $0.hasPrefix("freeze ended ") }, "\(events)")
    }

    func testAShortStallIsNotReported() {
        let trail = EventTrail(url: dir.appendingPathComponent("trail.jsonl"))
        var reported = 0
        let watch = FreezeWatch(
            config: .init(tick: 0.05, noteAfter: 0.3, reportAfter: 0.6, resampleAfter: [], maxReportsPerLaunch: 5),
            trail: trail, markerURL: dir.appendingPathComponent("freeze.json"),
            onReport: { _, _, _ in reported += 1 })
        watch.resume()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        Thread.sleep(forTimeInterval: 0.1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        watch.pause()
        watch.flush()
        trail.flush()
        XCTAssertEqual(reported, 0)
        XCTAssertFalse(trail.events(from: .distantPast, to: .distantFuture).contains { $0.e.hasPrefix("freeze") })
    }

    // MARK: - What the main thread was stuck on

    private struct Frame { let binary, uuid, symbol: String; let offset: Int }

    /// Innermost call first, one list per sample.
    private func samples(_ json: String) throws -> [(after: Double, frames: [Frame])] {
        let tree = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let stacks = try XCTUnwrap(tree["callStacks"] as? [[String: Any]], json)
        return stacks.map { stack in
            var frames: [Frame] = []
            var next = (stack["callStackRootFrames"] as? [[String: Any]])?.first
            while let frame = next {
                frames.append(Frame(binary: frame["binaryName"] as? String ?? "",
                                    uuid: frame["binaryUUID"] as? String ?? "",
                                    symbol: frame["symbol"] as? String ?? "",
                                    offset: frame["offsetIntoBinaryTextSegment"] as? Int ?? -1))
                next = (frame["subFrames"] as? [[String: Any]])?.first
            }
            return (stack["sampledAfter"] as? Double ?? -1, frames)
        }
    }

    func testAFreezeReportNamesTheCodeTheMainThreadWasIn() throws {
        var stack: FreezeStack?
        var done = false
        let watch = FreezeWatch(
            config: .init(tick: 0.05, noteAfter: 0.2, reportAfter: 0.4, resampleAfter: [0.6], maxReportsPerLaunch: 5),
            trail: EventTrail(url: dir.appendingPathComponent("trail.jsonl")),
            markerURL: dir.appendingPathComponent("freeze.json"),
            onReport: { _, _, reported in stack = reported; done = true })
        watch.resume()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        holdTheMainThreadForTheFreezeTest(1)
        let limit = Date().addingTimeInterval(3)
        while !done, Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        watch.pause()
        watch.flush()

        let taken = try samples(try XCTUnwrap(stack, "no stack in the report").json)
        XCTAssertEqual(taken.count, 2, "one when the freeze is noticed, one more while it goes on")
        XCTAssertLessThan(taken[0].after, 0.6)
        XCTAssertGreaterThanOrEqual(taken.last?.after ?? 0, 0.6)
        for sample in taken {
            let mine = try XCTUnwrap(sample.frames.firstIndex { $0.symbol.contains("holdTheMainThread") },
                                     "\(sample.frames.map(\.symbol))")
            XCTAssertEqual(sample.frames[mine].binary, "FlimTests")
            XCTAssertNotNil(UUID(uuidString: sample.frames[mine].uuid), "needed to pick the dSYM")
            XCTAssertGreaterThan(sample.frames[mine].offset, 0)
            XCTAssertGreaterThan(mine, 0, "the sleep it is waiting in comes first")
            XCTAssertGreaterThan(sample.frames.count, mine + 1, "and what called it comes after")
        }
        XCTAssertTrue(stack?.summary.contains("FlimTests") ?? false, stack?.summary ?? "")
    }

    func testAFreezeTheAppIsKilledInLeavesItsStackOnDisk() throws {
        let marker = dir.appendingPathComponent("freeze.json")
        let watch = FreezeWatch(
            config: .init(tick: 0.05, noteAfter: 0.2, reportAfter: 5, resampleAfter: [], maxReportsPerLaunch: 5),
            trail: EventTrail(url: dir.appendingPathComponent("trail.jsonl")), markerURL: marker,
            onReport: { _, _, _ in })
        watch.resume()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        holdTheMainThreadForTheFreezeTest(0.7)
        watch.flush()   // still frozen as far as the watch knows: this is what the next launch finds
        let stack = try XCTUnwrap(FreezeStack.fromMarker(at: marker), "no stack in the marker")
        watch.pause()
        watch.flush()
        XCTAssertTrue(try samples(stack.json)[0].frames.contains {
            $0.symbol.contains("holdTheMainThread")
        })
    }

    func testTheSummaryStopsAtTheAppsOwnCode() {
        XCTAssertEqual(
            FreezeStack.summarize(["libsystem_kernel.dylib", "libsystem_kernel.dylib", "AVFCapture", "Flim", "SwiftUI"],
                                  own: ["Flim"]),
            "libsystem_kernel.dylib < AVFCapture < Flim")
        XCTAssertEqual(FreezeStack.summarize(["a", "b", "c", "d", "e", "f", "g"], own: ["Flim"]), "a < b < c < d < e < f")
    }

    /// Sampling stops the main thread for an instant. Many times over, while it is allocating (and
    /// so holding the locks a careless sampler would deadlock on), nothing hangs or goes wrong.
    func testSamplingABusyMainThreadIsSafe() {
        let sampler = MainThreadSampler()
        let finished = expectation(description: "sampled")
        let counts = SampleCounts()
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<2000 { counts.add(sampler.sample().count) }
            finished.fulfill()
        }
        var made = 0
        while counts.total < 2000 {
            made += (0..<50).map { "photo \($0) \(UUID().uuidString)" }.joined().count
        }
        wait(for: [finished], timeout: 10)
        XCTAssertGreaterThan(made, 0)
        XCTAssertEqual(counts.empty, 0)
    }
}

private final class SampleCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var all = 0, none = 0
    func add(_ frames: Int) { lock.withLock { all += 1; if frames == 0 { none += 1 } } }
    var total: Int { lock.withLock { all } }
    var empty: Int { lock.withLock { none } }
}

/// Not private, so its name is in the binary for the stack to find. Swift shortens words it has
/// already used in a mangled name, which is why the tests look for the first half only.
@inline(never)
func holdTheMainThreadForTheFreezeTest(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
    withExtendedLifetime(seconds) {}   // keeps the sleep from being a tail call
}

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
            config: .init(tick: 0.05, noteAfter: 0.3, reportAfter: 0.6, maxReportsPerLaunch: 5),
            trail: trail, markerURL: marker,
            onReport: { duration, _ in reported.append(duration) })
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
            config: .init(tick: 0.05, noteAfter: 0.3, reportAfter: 0.6, maxReportsPerLaunch: 5),
            trail: trail, markerURL: dir.appendingPathComponent("freeze.json"),
            onReport: { _, _ in reported += 1 })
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
}

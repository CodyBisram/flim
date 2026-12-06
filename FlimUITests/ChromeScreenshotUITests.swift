import XCTest

/// Walks the chrome harnesses (`-chromePreviewDemo`, `-pagerPreviewDemo`; no account, no
/// network) and keeps one screenshot per surface: the Feed header, the tab bar mid-scroll,
/// the Rolls header, the camera controls and both viewer headers. Not an assertion suite; it
/// exists so a change to the floating buttons or the tab bar can be looked at on a simulator,
/// before and after. Export with `xcrun xcresulttool export attachments`.
final class ChromeScreenshotUITests: XCTestCase {
    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        return app
    }

    func testFeedHeaderAndTabBarMidScroll() {
        let app = launch(["-chromePreviewDemo", "-tabFeed"])
        // 1.7's Feed header: "Find" (1.6's glass "Find friends" circle is gone).
        XCTAssertTrue(app.buttons["Find"].waitForExistence(timeout: 15), "the Feed header never appeared")
        sleep(2)
        keep("feed-header")
        // Two swipes up, then the screenshot while the list is still gliding.
        app.swipeUp(velocity: .slow)
        app.swipeUp(velocity: .fast)
        keep("feed-tabbar-mid-scroll")
    }

    func testRollsHeader() {
        let app = launch(["-chromePreviewDemo", "-seedRoll"])
        // 1.7's Rolls header: separate "Start a roll" and join controls, not 1.6's combined menu.
        XCTAssertTrue(app.buttons["Start a roll"].waitForExistence(timeout: 15),
                      "the Rolls header never appeared")
        sleep(2)
        keep("rolls-header")
    }

    func testCameraControls() {
        let app = launch(["-chromePreviewDemo"])
        XCTAssertTrue(app.buttons["Self timer"].waitForExistence(timeout: 15), "the camera never appeared")
        sleep(3)
        keep("camera-controls")
    }

    func testViewerHeaders() {
        var app = launch(["-pagerPreviewDemo"])
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 15), "the viewer never appeared")
        sleep(2)
        keep("pager-plain-header")
        app.terminate()
        app = launch(["-pagerPreviewDemo", "-pagerNight"])
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 15), "the night rack never appeared")
        sleep(2)
        keep("pager-night-header")
    }

    /// The weeks sheet: every week's rule should read in full ("THE WEEK OF SEPTEMBER 28").
    func testSpotlightWeeksSheet() {
        let app = launch(["-spotlightPreviewDemo"])
        let strip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Spotlight, the week of")).firstMatch
        // The strip sits in the feed at its publish time (this morning), under the fixture's
        // own "today" posts, which are dated relative to now: late in the day it is a few
        // screens down, so scroll to it rather than expect it on the first screen.
        XCTAssertTrue(app.buttons["Find"].waitForExistence(timeout: 15), "the feed never appeared")
        for _ in 0..<8 where !(strip.exists && strip.isHittable) {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(strip.waitForExistence(timeout: 5), "the Spotlight strip never appeared")
        strip.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 10), "the weeks sheet never opened")
        sleep(2)
        keep("spotlight-weeks-sheet")
    }
}

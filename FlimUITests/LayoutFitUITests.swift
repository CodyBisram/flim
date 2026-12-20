import XCTest

/// Layout checks on the real screens, through the demo harnesses (no account, no network): the
/// camera's top bar stays off the viewfinder, the Darkroom viewer keeps its header and Post row
/// on screen, and Post shows the caption and Tag friends above its button. Run on the sizes
/// that broke them: an iPhone SE, a 6.1 to 6.3 inch phone, a Pro Max and the iPhone Duo closed.
/// The arithmetic behind each is pinned in FlimTests' LayoutFitTests.
final class LayoutFitUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        // The camera asks on first launch; the alert would cover everything measured below.
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        return app
    }

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// KP's bug (2026-11-28): the Personal pill and timer sat on the frame's top edge. Smallest
    /// text, the default, and the largest non-accessibility size, since the pill grows with it.
    func testCameraTopBarClearsTheViewfinder() {
        for size in ["UICTContentSizeCategoryXS", "UICTContentSizeCategoryL", "UICTContentSizeCategoryXXXL"] {
            let app = launch(["-chromePreviewDemo", "-UIPreferredContentSizeCategoryName", size])
            let bar = app.otherElements["cameraTopBar"]
            let finder = app.otherElements["cameraViewfinder"]
            XCTAssertTrue(bar.waitForExistence(timeout: 15), "the camera's top bar never appeared (\(size))")
            XCTAssertTrue(finder.waitForExistence(timeout: 5), "the viewfinder never appeared (\(size))")
            sleep(2) // the band is sized from the bar's measured frame, one layout pass later
            keep("camera-\(size)")
            XCTAssertLessThanOrEqual(bar.frame.maxY, finder.frame.minY,
                                     "top bar \(bar.frame) overlaps the viewfinder \(finder.frame) at \(size)")
            // Only its top edge: the element's frame is the union of everything drawn over the
            // frame, and the zoom dial's track runs wider than the screen. A union starts no
            // lower than the frame does, so this can only err towards failing.
            XCTAssertGreaterThan(finder.frame.height, 200, "the viewfinder collapsed at \(size)")
            app.terminate()
        }
    }

    /// The Duo's outer display put the header off the top and the strip off the bottom.
    func testDarkroomViewerKeepsHeaderAndPostRowOnScreen() {
        let app = launch(["-pagerPreviewDemo", "-pagerNight"])
        let close = app.buttons["Close"].firstMatch
        let post = app.buttons.matching(NSPredicate(format: "label == 'Post' OR label == 'Posted'")).firstMatch
        let photo = app.otherElements.matching(NSPredicate(format: "label BEGINSWITH 'Photo ' AND label CONTAINS ' of '")).firstMatch
        let strip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Photo, '")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 15), "the viewer never appeared")
        XCTAssertTrue(post.waitForExistence(timeout: 5), "the Post row never appeared")
        sleep(2)
        keep("viewer-night")
        let screen = app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(close.frame.minY, screen.minY, "Close is off the top: \(close.frame)")
        XCTAssertLessThanOrEqual(post.frame.maxY, screen.maxY, "the Post row is off the bottom: \(post.frame)")
        XCTAssertTrue(photo.exists, "the photo never appeared")
        XCTAssertGreaterThanOrEqual(photo.frame.minY, close.frame.maxY, "the photo runs under the header")
        XCTAssertTrue(strip.exists, "the strip never appeared")
        XCTAssertGreaterThanOrEqual(strip.frame.minY, photo.frame.maxY, "the strip runs under the photo")
        XCTAssertLessThanOrEqual(strip.frame.maxY, post.frame.minY, "the strip runs under the Post row")
        XCTAssertGreaterThanOrEqual(photo.frame.minX, screen.minX, "the photo runs off the left edge")
        XCTAssertLessThanOrEqual(photo.frame.maxX, screen.maxX, "the photo runs off the right edge")
    }

    /// The SE and the Duo's outer display started the caption and Tag friends below the fold.
    func testPostShowsCaptionAndTagsAboveTheButton() {
        let app = launch(["-pagerPreviewDemo", "-deskPost"])
        let caption = app.descendants(matching: .any)["postCaption"].firstMatch
        let tags = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Tag friends'")).firstMatch
        let post = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Post'")).firstMatch
        XCTAssertTrue(post.waitForExistence(timeout: 15), "Post never appeared")
        XCTAssertTrue(caption.waitForExistence(timeout: 5), "the caption field never appeared")
        XCTAssertTrue(tags.waitForExistence(timeout: 5), "Tag friends never appeared")
        sleep(2)
        keep("post")
        XCTAssertLessThanOrEqual(caption.frame.maxY, post.frame.minY, "the caption is under the Post button")
        XCTAssertLessThanOrEqual(tags.frame.maxY, post.frame.minY, "Tag friends is under the Post button")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(tags.frame), "Tag friends is off screen")
    }

    /// Tayo (2026-12-19, 1.7.13): the app froze while adding a caption before posting. Types a
    /// caption long enough to wrap to four lines and back, which re-measures what sits under the
    /// photo on every line break, and requires each keystroke to land.
    func testPostCaptionTypingStaysResponsive() {
        let app = launch(["-pagerPreviewDemo", "-deskPost"])
        let caption = app.descendants(matching: .any)["postCaption"].firstMatch
        XCTAssertTrue(caption.waitForExistence(timeout: 15), "the caption field never appeared")
        caption.tap()
        let text = "Golden hour on the roof with everyone before dinner, the light was doing something"
            + " unreal and nobody wanted to go back inside yet"
        let start = Date()
        caption.typeText(text)
        keep("post-caption-typed")
        XCTAssertLessThan(Date().timeIntervalSince(start), 30, "typing the caption took too long")
        XCTAssertEqual(caption.value as? String, text, "not every keystroke landed")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Tag friends'")).firstMatch.tap()
    }

    /// The same, reached the way the app reaches it: Post from the Darkroom viewer, so the
    /// caption's keyboard comes up over the viewer as well as over Post.
    func testPostCaptionFromViewerStaysResponsive() {
        let app = launch(["-pagerPreviewDemo", "-pagerNight"])
        let post = app.buttons.matching(NSPredicate(format: "label == 'Post'")).firstMatch
        XCTAssertTrue(post.waitForExistence(timeout: 15), "the viewer's Post never appeared")
        post.tap()
        let caption = app.descendants(matching: .any)["postCaption"].firstMatch
        XCTAssertTrue(caption.waitForExistence(timeout: 10), "Post's caption field never appeared")
        caption.tap()
        let text = "Golden hour on the roof with everyone before dinner, the light was doing something"
            + " unreal and nobody wanted to go back inside yet"
        let start = Date()
        caption.typeText(text)
        keep("viewer-post-caption-typed")
        XCTAssertLessThan(Date().timeIntervalSince(start), 30, "typing the caption took too long")
        XCTAssertEqual(caption.value as? String, text, "not every keystroke landed")
    }
}

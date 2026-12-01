import XCTest
@testable import Flim

/// The sizing arithmetic that keeps the camera, the Darkroom viewer, Post and the month box on screen at every
/// size FLIM runs at: iPhone SE (375x667), 13 mini (375x812), 16 Pro (402x874), Pro Max
/// (440x956), and the Duo's outer display (466x678). Each of these once put something off
/// screen or under something else on one of them; the screens themselves are covered by
/// FlimUITests' LayoutFitUITests.
final class LayoutFitTests: XCTestCase {
    private let phones: [CGSize] = [
        CGSize(width: 375, height: 667), CGSize(width: 375, height: 812),
        CGSize(width: 402, height: 874), CGSize(width: 440, height: 956),
    ]
    private let duoClosed = CGSize(width: 466, height: 678)

    // MARK: Camera

    func testCameraTopBandClearsTheMeasuredTopBar() {
        // KP's phone: the bar ends 120pt down; the band must reach past it, plus the gap.
        XCTAssertEqual(CameraView.deskTopBandFloor(topBarBottom: 120, bandTop: 0), 130)
        // A bigger text size grows the bar, and the band follows it.
        XCTAssertEqual(CameraView.deskTopBandFloor(topBarBottom: 150, bandTop: 0), 160)
    }

    func testCameraTopBandKeepsItsFloorBeforeTheBarIsMeasured() {
        XCTAssertEqual(CameraView.deskTopBandFloor(topBarBottom: 0, bandTop: 0), 60)
    }

    func testCameraTopBandIsMeasuredFromTheBandsOwnTop() {
        // The trap: measured from a frame 62pt down (the safe area), the same bar only asked
        // for 68pt and the pill sat on the frame again.
        XCTAssertEqual(CameraView.deskTopBandFloor(topBarBottom: 120, bandTop: 62), 68)
        XCTAssertLessThan(CameraView.deskTopBandFloor(topBarBottom: 120, bandTop: 62),
                          CameraView.deskTopBandFloor(topBarBottom: 120, bandTop: 0))
    }

    // MARK: Darkroom viewer

    func testViewerPhotoIsFullWidthOnEveryPhoneFromTheMiniUp() {
        for size in phones where size.height >= 812 {
            let height = PhotoPagerView.nightRackPhotoHeight(width: size.width, containerHeight: size.height, docked: false)
            XCTAssertEqual(height, (size.width - 32) * 4 / 3, accuracy: 0.01, "\(size)")
        }
    }

    func testViewerFitsTheSEAndTheClosedDuo() {
        for size in [phones[0], duoClosed] {
            let height = PhotoPagerView.nightRackPhotoHeight(width: size.width, containerHeight: size.height, docked: false)
            // Header, strip and status row all keep their room: nothing goes off screen.
            XCTAssertLessThanOrEqual(height + PhotoPagerView.fullScreenChromeHeight, size.height, "\(size)")
            XCTAssertLessThan(height, (size.width - 32) * 4 / 3, "\(size) should have given up height")
        }
        // The closed Duo's box was 579pt tall before; it is 442 now.
        XCTAssertEqual(PhotoPagerView.nightRackPhotoHeight(width: 466, containerHeight: 678, docked: false), 442)
    }

    func testViewerPhotoNeverOverflowsTheWidth() {
        for size in phones + [duoClosed] {
            let height = PhotoPagerView.nightRackPhotoHeight(width: size.width, containerHeight: size.height, docked: false)
            XCTAssertLessThanOrEqual(height * 3 / 4, size.width - 32 + 0.01, "\(size)")
        }
    }

    func testViewerIsWidthBoundUntilMeasured() {
        // Full screen: a phone never paints a small box and then grows it.
        XCTAssertEqual(PhotoPagerView.nightRackPhotoHeight(width: 402, containerHeight: nil, docked: false),
                       370 * 4 / 3, accuracy: 0.01)
        // Docked: the old 600pt first guess.
        XCTAssertEqual(PhotoPagerView.nightRackPhotoHeight(width: 400, containerHeight: nil, docked: true),
                       600 - PhotoPagerView.dockedChromeHeight)
    }

    // MARK: Post

    /// Strip, caption and Tag friends with their spacing, at the default text size.
    private let rowsUnderPhoto: CGFloat = 177

    func testPostPhotoIsFullWidthWhenThereIsRoom() {
        let height = DeskPostView.photoHeight(scrollSize: CGSize(width: 440, height: 760), belowPhotoHeight: rowsUnderPhoto)
        XCTAssertEqual(height, 392 * 4 / 3, accuracy: 0.01)
    }

    func testPostRowsFitOnTheSEAndTheClosedDuo() {
        // The scroll area left once the status bar, header and Post button have theirs.
        for scroll in [CGSize(width: 375, height: 523), CGSize(width: 466, height: 520)] {
            let height = DeskPostView.photoHeight(scrollSize: scroll, belowPhotoHeight: rowsUnderPhoto)
            XCTAssertLessThanOrEqual(height + rowsUnderPhoto + 34, scroll.height + 0.01, "\(scroll)")
            XCTAssertGreaterThanOrEqual(height, DeskPostView.minPhotoHeight)
        }
    }

    // MARK: Month box (recap)

    /// The title and Play rows at the default text size.
    private let boxRows: CGFloat = 91

    func testMonthCoverIsFullWidthOnEveryPhoneAndTheClosedDuo() {
        for (column, viewport) in [(327.0, 560.0), (354.0, 700.0), (392.0, 790.0), (418.0, 560.0)] {
            XCTAssertEqual(ChapterRecapView.boxCoverWidth(columnWidth: column, viewportHeight: viewport, rowsAround: boxRows),
                           column, "\(column)x\(viewport)")
        }
    }

    func testMonthCoverLeavesPlayOnScreenOnTheOpenDuoSideways() {
        // Someone else's month, full screen on the open display held sideways.
        let width = ChapterRecapView.boxCoverWidth(columnWidth: 842, viewportHeight: 506, rowsAround: boxRows)
        XCTAssertLessThan(width, 842)
        XCTAssertLessThanOrEqual(width * 2 / 3 + boxRows + ChapterRecapView.boxCoverSpacing, 506 + 0.01)
    }

    func testMonthCoverKeepsAFloorUnderVeryLargeText() {
        let width = ChapterRecapView.boxCoverWidth(columnWidth: 842, viewportHeight: 400, rowsAround: 300)
        XCTAssertEqual(width, ChapterRecapView.minBoxCoverWidth)
    }

    func testPostPhotoKeepsAFloorAndScrollsUnderVeryLargeText() {
        let height = DeskPostView.photoHeight(scrollSize: CGSize(width: 375, height: 400), belowPhotoHeight: 320)
        XCTAssertEqual(height, DeskPostView.minPhotoHeight)
    }
}

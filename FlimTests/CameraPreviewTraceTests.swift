import XCTest
@testable import Flim

/// The viewfinder build note (CameraPreviewTrace) has to be on disk WHILE a build runs, because a
/// build that never returns is only ever reported from that note on the next launch, and gone once
/// it returns, or every launch would report a freeze that did not happen.
@MainActor
final class CameraPreviewTraceTests: XCTestCase {
    func testNoteIsOnDiskDuringABuildAndGoneAfter() throws {
        let url = CameraPreviewTrace.pendingURL
        try? FileManager.default.removeItem(at: url)
        var during: [String: Any]?
        let value = CameraPreviewTrace.measure(site: "test") { () -> Int in
            during = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            return 7
        }
        XCTAssertEqual(value, 7)
        let context = try XCTUnwrap(during?["context"] as? String, "no note on disk while the build ran")
        XCTAssertTrue(context.hasPrefix("site test · build "), context)
        for part in ["tab ", "keyboard ", "thermal ", "presented "] {
            XCTAssertTrue(context.contains(part), "\(part) missing from \(context)")
        }
        XCTAssertNotNil(during?["at"] as? TimeInterval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the note outlived its build")
    }
}

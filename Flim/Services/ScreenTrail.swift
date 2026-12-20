import SwiftUI

/// The named screens open right now, outermost first: "viewer > post" while Post is up over the
/// photo viewer. Read by the diagnostics (`CameraPreviewTrace`), because to UIKit every SwiftUI
/// full-screen cover and sheet is the same `PresentationHostingController`, so the presented
/// controllers alone cannot tell Post from the viewer, the sort deck or a reveal.
///
/// A screen joins with `.traceScreen(_:)` on its own body, so it is named however it was opened.
/// Names only, never anything about whose screen or which photo.
@MainActor
enum ScreenTrail {
    private(set) static var open: [String] = []

    static func opened(_ name: String) {
        open.append(name)
        EventTrail.shared.log("open \(name)")
    }

    /// The latest one by that name: two of the same screen can be open at once (a viewer over a
    /// viewer), and the one closing is the one on top.
    static func closed(_ name: String) {
        if let index = open.lastIndex(of: name) { open.remove(at: index) }
        EventTrail.shared.log("close \(name)")
    }

    static var summary: String { open.isEmpty ? "none" : open.joined(separator: " > ") }
}

extension View {
    /// Names this screen in `ScreenTrail` while it is on screen.
    func traceScreen(_ name: String) -> some View {
        onAppear { ScreenTrail.opened(name) }
            .onDisappear { ScreenTrail.closed(name) }
    }
}

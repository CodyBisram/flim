import Foundation
import UIKit

/// Notes what was on screen each time a camera viewfinder is built, and how long the build took.
///
/// Why (2026-12-20): two watchdog kills, one on 1.7.12 and one on 1.7.13, have the main thread
/// stuck inside AVFoundation under `CameraPreview.makeUIView`, waiting on the camera service.
/// The 1.7.13 one came from someone adding a caption on Post, where no camera is on screen, and
/// what builds a viewfinder there is not known. A MetricKit stack cannot say which screen was up,
/// so this does:
/// - a build that takes `slowThreshold` or longer is reported as a breadcrumb once it returns;
/// - a build that never returns leaves its note on disk, written before the build starts, and the
///   next launch reports it (`reportUnfinished`), so a freeze that ends in a force quit still
///   says where it was.
/// Nothing personal goes in a note: the tab, flags, the presented screens' type names, the
/// thermal state.
@MainActor
enum CameraPreviewTrace {
    /// The 1.7 tab that is selected, kept by `MainTabView`. -1 until it says.
    static var selectedTab = -1
    /// A build at least this long is felt as a freeze.
    static let slowThreshold: TimeInterval = 0.5

    private static var buildsThisLaunch = 0
    private static let launchedAt = Date()

    /// Internal for tests.
    static let pendingURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("camera-preview-pending.json")
    }()

    /// Runs one viewfinder build, noting it before it starts and timing it.
    static func measure<T>(site: String, _ build: () -> T) -> T {
        buildsThisLaunch += 1
        let context = describe(site: site)
        let startedAt = Date()
        // Written synchronously: a build that never returns has to have left this behind.
        if let data = try? JSONSerialization.data(withJSONObject: ["at": startedAt.timeIntervalSince1970,
                                                                   "context": context]) {
            try? data.write(to: pendingURL, options: .atomic)
        }
        let result = build()
        let elapsed = Date().timeIntervalSince(startedAt)
        try? FileManager.default.removeItem(at: pendingURL)
        if elapsed >= slowThreshold {
            CrashReporter.shared.recordBreadcrumb(
                "cameraPreview slow \(String(format: "%.1f", elapsed))s · \(context)", occurredAt: startedAt)
        }
        return result
    }

    /// Called once at launch: a note still on disk means the last process died inside a build.
    static func reportUnfinished() {
        _ = launchedAt  // starts the launch clock the notes count from
        guard let data = try? Data(contentsOf: pendingURL) else { return }
        try? FileManager.default.removeItem(at: pendingURL)
        let note = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let at = (note?["at"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)) ?? .now
        let context = note?["context"] as? String ?? "unknown"
        CrashReporter.shared.recordBreadcrumb("cameraPreview never finished · \(context)", occurredAt: at)
    }

    private static func describe(site: String) -> String {
        let chrome = DeskChrome.shared
        return [
            "site \(site)",
            "build \(buildsThisLaunch)",
            "tab \(tabName(selectedTab))",
            "keyboard \(chrome.keyboardUp ? "up" : "down")",
            "selecting \(chrome.selecting)",
            "app \(appState)",
            "thermal \(thermalState)",
            "launch+\(Int(Date().timeIntervalSince(launchedAt)))s",
            "screens \(ScreenTrail.summary)",
            "presented \(presentedChain)",
        ].joined(separator: " · ")
    }

    private static func tabName(_ tab: Int) -> String {
        switch tab {
        case DeskTabBar.camera: "camera"
        case DeskTabBar.darkroom: "darkroom"
        case DeskTabBar.rolls: "rolls"
        case DeskTabBar.feed: "feed"
        case DeskTabBar.you: "you"
        default: "\(tab)"
        }
    }

    private static var appState: String {
        switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }

    private static var thermalState: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    /// The view controllers presented over the window's root, outermost first, by type name
    /// with generics cut off: "none", or e.g. "PresentationHostingController > UIActivityViewController".
    private static var presentedChain: String {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        var names: [String] = []
        var next = window?.rootViewController?.presentedViewController
        while let controller = next, names.count < 6 {
            let name = String(describing: type(of: controller))
            names.append(String(name.prefix(while: { $0 != "<" })))
            next = controller.presentedViewController
        }
        return names.isEmpty ? "none" : names.joined(separator: " > ")
    }
}

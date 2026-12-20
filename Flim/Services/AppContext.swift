import UIKit

/// One line saying where the app is, for diagnostics: the tab, the named screens open over it
/// (`ScreenTrail`), the keyboard, whether the app is in front, the phone's heat, how long since
/// launch, and the view controllers presented over the window. Read by the camera viewfinder
/// note (`CameraPreviewTrace`) and the freeze detector (`FreezeWatch`).
///
/// Nothing personal: names and states only.
@MainActor
enum AppContext {
    /// The 1.7 tab that is selected, kept by `MainTabView`. -1 until it says.
    static var selectedTab = -1
    static let launchedAt = Date()

    static func summary() -> String {
        let chrome = DeskChrome.shared
        return [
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

    static func tabName(_ tab: Int) -> String {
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

    /// Safe off the main thread too: `ProcessInfo` is thread-safe.
    nonisolated static var thermalState: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    /// The view controllers presented over the window's root, outermost first, by type name with
    /// generics cut off. Every SwiftUI cover reads the same here, which is why `ScreenTrail` exists.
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

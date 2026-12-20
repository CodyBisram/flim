import UIKit

/// Starts everything that tells us about crashes and freezes, once per launch, from `FlimApp`:
/// MetricKit's reports (`CrashReporter`), anything the last launch was killed in the middle of (a
/// camera viewfinder build, a freeze), the recent-events log (`EventTrail`) and the freeze
/// detector (`FreezeWatch`).
@MainActor
enum Diagnostics {
    private static var observers: [NSObjectProtocol] = []

    static func start() {
        guard observers.isEmpty else { return }
        _ = AppContext.launchedAt  // the clock "launch+Ns" counts from

        CrashReporter.shared.start()
        CameraPreviewTrace.reportUnfinished()
        FreezeWatch.shared.reportUnfinished()

        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        EventTrail.shared.log("launch \(version) (\(build)) · thermal \(AppContext.thermalState)")

        // Debug builds talk to the production database too, and a simulator stalls on things a
        // phone never would; freezes are only reported from TestFlight and App Store builds unless
        // a run asks for it.
        #if DEBUG
        let watchesFreezes = ProcessInfo.processInfo.arguments.contains("-freezeWatch")
        #else
        let watchesFreezes = true
        #endif

        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ handle: @escaping @MainActor @Sendable () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handle() }
            })
        }
        on(UIApplication.didBecomeActiveNotification) {
            EventTrail.shared.log("app active")
            if watchesFreezes { FreezeWatch.shared.resume() }
        }
        on(UIApplication.willResignActiveNotification) {
            EventTrail.shared.log("app inactive")
            FreezeWatch.shared.pause()
        }
        on(UIApplication.didEnterBackgroundNotification) { EventTrail.shared.log("app background") }
        on(UIApplication.willEnterForegroundNotification) { EventTrail.shared.log("app foreground") }
        on(UIApplication.didReceiveMemoryWarningNotification) { EventTrail.shared.log("memory warning") }
        on(ProcessInfo.thermalStateDidChangeNotification) {
            EventTrail.shared.log("thermal \(AppContext.thermalState)")
        }
    }
}

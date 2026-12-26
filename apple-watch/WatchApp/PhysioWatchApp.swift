import SwiftUI
import WatchKit

@main
struct PhysioWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            WatchContentView()
                .environmentObject(WatchModel.shared)
        }
    }
}

final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        WatchModel.shared.updateBackgroundCollection()
        #if CI_SELFTEST
        if CISelfTest.requested { Task { await CISelfTest.run() } }
        #endif
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            if let refresh = task as? WKApplicationRefreshBackgroundTask {
                Task { @MainActor in
                    if WatchModel.shared.pairedStore.isPaired {
                        Self.scheduleRefresh()
                        await WatchModel.shared.sync(reason: "bg-refresh")
                    }
                    refresh.setTaskCompletedWithSnapshot(false)
                }
            } else {
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }

    static func scheduleRefresh() {
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date(timeIntervalSinceNow: 15 * 60),
            userInfo: nil
        ) { _ in }
    }
}

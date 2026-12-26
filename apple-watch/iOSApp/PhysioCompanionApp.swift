import BackgroundTasks
import PhysioCore
import SwiftUI
import UIKit

@main
struct PhysioCompanionApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(AppModel.shared)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static let refreshTaskId = "org.example.physio.companion.refresh"

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskId, using: nil) { task in
            Self.handleRefresh(task as! BGAppRefreshTask)
        }
        AppModel.shared.updateBackgroundCollection()
        WatchLink.shared.activate()
        #if CI_SELFTEST
        if CISelfTest.requested { Task { await CISelfTest.run() } }
        #endif
        return true
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancelRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshTaskId)
    }

    private static func handleRefresh(_ task: BGAppRefreshTask) {
        let work = Task {
            // Schedules the next refresh first (only while paired), in case iOS cuts this one short.
            await AppModel.shared.updateBackgroundCollection()
            await AppModel.shared.sync(reason: "bg-refresh")
        }
        task.expirationHandler = { work.cancel() }
        Task {
            _ = await work.value
            task.setTaskCompleted(success: true)
        }
    }
}

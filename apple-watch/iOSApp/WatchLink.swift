import Foundation
import PhysioCore
import UIKit
import WatchConnectivity

/// Sends the latest status to the paired Apple Watch (latest value wins, delivered when the watch wakes).
final class WatchLink: NSObject, WCSessionDelegate {
    static let shared = WatchLink()
    private var pending: CompanionStatus?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func send(_ status: CompanionStatus) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { pending = status; return }
        guard session.isPaired, session.isWatchAppInstalled else { return }
        try? session.updateApplicationContext(status.dictionary())
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        if activationState == .activated, let status = pending {
            pending = nil
            send(status)
        }
    }

    /// The watch app shows nothing until it knows the phone is paired, so tell it as soon as it is installed.
    func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in AppModel.shared.pushToWatch() }
    }

    /// A motion segment from the watch. The system deletes the file when this returns, so move it first.
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let name = file.metadata?["name"] as? String ?? file.fileURL.lastPathComponent
        do {
            guard try AppConfig.motionInbox().receive(file.fileURL, name: name) else { return }
        } catch {
            print("motion segment could not be kept: \(error)")
            return
        }
        Task { @MainActor in
            let background = UIApplication.shared.beginBackgroundTask(withName: "motion-upload")
            await AppModel.shared.sync(reason: "motion")
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }
}

import Foundation
import PhysioCore
import WatchKit

/// Build-time configuration. The server URL comes from the DEVICE_INGEST_BASE_URL build setting
/// (Info.plist key DeviceIngestBaseURL). Empty means "do not upload", the same default as Wear OS.
enum AppConfig {
    static var baseURL: String {
        (Bundle.main.object(forInfoDictionaryKey: "DeviceIngestBaseURL") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The Apple Watch is the uploader; its vendor ID is the device identifier the server binds to a participant.
    @MainActor
    static func deviceIdentity() -> DeviceIdentity? {
        guard let vendorId = WKInterfaceDevice.current().identifierForVendor?.uuidString else { return nil }
        return DeviceIdentity(namespace: DeviceIdentity.appleVendorNamespace, value: vendorId,
                              platform: DeviceIdentity.applePlatform, model: hardwareModel())
    }

    static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return machine.isEmpty ? "AppleWatch" : machine
    }

    /// Finished motion segments wait here until they are queued for upload.
    static func motionInbox() -> MotionInbox {
        MotionInbox(directory: dataDirectory().appendingPathComponent("motion-inbox", isDirectory: true))
    }

    /// App-private storage that stays readable in the background after the first unlock.
    static func dataDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("physio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return dir
    }
}

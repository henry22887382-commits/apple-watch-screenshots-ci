import Foundation

/// The device identifier tuple sent in `deviceIdentifiers` and in the pairing start request.
/// It is a registry lookup value, not a credential. It never carries a participant ID.
public struct DeviceIdentity: Equatable, Codable, Sendable {
    /// Apple counterpart of the Wear OS `android.secure.ANDROID_ID` namespace.
    /// NOT YET CONFIRMED with the server owner (see apple-watch/README.md, "Open questions").
    public static let appleVendorNamespace = "apple.UIDevice.identifierForVendor"
    /// Wear OS sends "wearos"; this client sends "ios" because the iPhone is the uploader.
    public static let applePlatform = "ios"

    public let namespace: String
    public let value: String
    public let platform: String
    public let model: String

    public init(namespace: String, value: String, platform: String, model: String) {
        self.namespace = namespace
        self.value = value
        self.platform = platform
        self.model = model
    }

    public var isUsable: Bool {
        !namespace.trimmingCharacters(in: .whitespaces).isEmpty
            && !value.trimmingCharacters(in: .whitespaces).isEmpty
            && !model.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

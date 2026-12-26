import Foundation

public enum ManifestError: Error, Equatable {
    case invalid(String)
}

/// Device-ingest manifest. Field set and order are copied from the Wear OS `DeviceIngestManifest`
/// (docs/device-ingest-protocol.md). No participant, patient, token or credential field exists here.
public struct DeviceIngestManifest: Equatable, Sendable {
    public static let contentType = "application/octet-stream"
    public static let maxBodyBytes = 64 * 1024 * 1024

    public let chunkId: String
    public let sessionId: String
    public let device: DeviceIdentity
    public let dataFormatVersion: String
    public let startTime: String
    public let endTime: String
    public let sampleCount: Int
    public let source: String
    public let syncStatus: String
    public let byteLength: Int
    public let sha256: String

    public init(sessionId: String, device: DeviceIdentity, sequence: Int64, dataFormatVersion: String,
                startTime: String, endTime: String, sampleCount: Int, source: String, syncStatus: String,
                body: Data) throws {
        guard UUID(uuidString: sessionId) != nil else { throw ManifestError.invalid("sessionId must be a GUID") }
        guard device.isUsable else { throw ManifestError.invalid("device identity is incomplete") }
        guard !dataFormatVersion.isEmpty, dataFormatVersion.count <= 80 else {
            throw ManifestError.invalid("dataFormatVersion must be 1-80 characters")
        }
        guard !startTime.isEmpty, !endTime.isEmpty, endTime >= startTime else {
            throw ManifestError.invalid("endTime must not precede startTime")
        }
        guard sampleCount > 0 else { throw ManifestError.invalid("sampleCount must be greater than zero") }
        guard !source.isEmpty, !syncStatus.isEmpty else { throw ManifestError.invalid("source/syncStatus blank") }
        guard body.count >= 1, body.count <= Self.maxBodyBytes else {
            throw ManifestError.invalid("body must contain 1 byte to 64 MiB")
        }
        self.sessionId = sessionId.lowercased()
        self.device = device
        self.dataFormatVersion = dataFormatVersion
        self.startTime = startTime
        self.endTime = endTime
        self.sampleCount = sampleCount
        self.source = source
        self.syncStatus = syncStatus
        self.chunkId = Hashing.nameUUID("apple-device-ingest:\(self.sessionId):\(sequence)")
        self.byteLength = body.count
        self.sha256 = Hashing.sha256Hex(body)
    }

    /// Compact JSON in the same key order as Wear OS. Kept byte-stable so a retry resends the same manifest.
    public func json() -> String {
        "{"
            + "\"chunkId\":\(JSONText.quote(chunkId)),"
            + "\"sessionId\":\(JSONText.quote(sessionId)),"
            + "\"deviceIdentifiers\":[{"
            + "\"namespace\":\(JSONText.quote(device.namespace)),"
            + "\"value\":\(JSONText.quote(device.value)),"
            + "\"platform\":\(JSONText.quote(device.platform)),"
            + "\"model\":\(JSONText.quote(device.model))}],"
            + "\"contentType\":\(JSONText.quote(Self.contentType)),"
            + "\"byteLength\":\(byteLength),"
            + "\"sha256\":\(JSONText.quote(sha256)),"
            + "\"dataFormatVersion\":\(JSONText.quote(dataFormatVersion)),"
            + "\"startTime\":\(JSONText.quote(startTime)),"
            + "\"endTime\":\(JSONText.quote(endTime)),"
            + "\"sampleCount\":\(sampleCount),"
            + "\"source\":\(JSONText.quote(source)),"
            + "\"syncStatus\":\(JSONText.quote(syncStatus))"
            + "}"
    }

    /// Value of the `X-Wearable-Manifest` header.
    public func headerValue() -> String {
        Hashing.base64URL(Data(json().utf8))
    }
}

/// Paths and header names of the device-ingest contract.
public enum DeviceIngestContract {
    public static let postPath = "/api/v1/device-ingest/chunks"
    public static let receiptPathPrefix = "/api/v1/device-ingest/receipts/"
    public static let manifestHeader = "X-Wearable-Manifest"
    public static let pairingStartPath = "/api/v1/device-pairing/start"
    public static let pairingPollPath = "/api/v1/device-pairing/poll"
}

import Foundation

/// Parsed 200/202 receipt.
public struct IngestReceipt: Equatable, Sendable {
    public let statusCode: Int
    public let receiptId: String
    public let chunkId: String
    public let status: String
    public let byteLength: Int?
    public let sha256: String?
}

public enum IngestError: Error, Equatable {
    /// Any HTTP status other than 200/202, with the response text (kept for operator review).
    case server(statusCode: Int, body: String)
    /// The response was 200/202 but did not match the contract or the submitted chunk.
    case badReceipt(String)
    case localChunkMismatch
}

/// Client for `POST /api/v1/device-ingest/chunks` and `GET /api/v1/device-ingest/receipts/{id}`.
/// Port of the Wear OS `HttpDeviceIngestTransport`; it adds no credentials.
public struct DeviceIngestClient: Sendable {
    public let baseURL: String
    public let transport: HTTPTransport

    public init(baseURL: String, transport: HTTPTransport) {
        self.baseURL = baseURL
        self.transport = transport
    }

    public func postChunk(manifestHeader: String, chunkId: String, byteLength: Int, sha256: String,
                          body: Data) async throws -> IngestReceipt {
        guard body.count == byteLength, Hashing.sha256Hex(body) == sha256.lowercased() else {
            throw IngestError.localChunkMismatch
        }
        var request = URLRequest(url: try ServerURL.make(base: baseURL, path: DeviceIngestContract.postPath))
        request.httpMethod = "POST"
        request.setValue(DeviceIngestManifest.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(manifestHeader, forHTTPHeaderField: DeviceIngestContract.manifestHeader)
        request.httpBody = body
        let result = try await transport.send(request)
        return try Self.parse(result, expectedChunkId: chunkId, post: true,
                              expectedByteLength: byteLength, expectedSha256: sha256)
    }

    public func getReceipt(receiptId: String, chunkId: String) async throws -> IngestReceipt {
        let trimmed = receiptId.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) else {
            throw IngestError.badReceipt("Receipt ID is missing")
        }
        var request = URLRequest(url: try ServerURL.make(base: baseURL,
                                                         path: DeviceIngestContract.receiptPathPrefix + encoded))
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let result = try await transport.send(request)
        let receipt = try Self.parse(result, expectedChunkId: chunkId, post: false,
                                     expectedByteLength: nil, expectedSha256: nil)
        guard receipt.statusCode == 200 else {
            throw IngestError.badReceipt("Server receipt lookup must return HTTP 200")
        }
        return receipt
    }

    static func parse(_ result: HTTPResult, expectedChunkId: String, post: Bool,
                      expectedByteLength: Int?, expectedSha256: String?) throws -> IngestReceipt {
        let text = String(decoding: result.body, as: UTF8.self)
        guard result.statusCode == 200 || result.statusCode == 202 else {
            throw IngestError.server(statusCode: result.statusCode, body: text)
        }
        guard let object = try? JSONSerialization.jsonObject(with: result.body) as? [String: Any] else {
            throw IngestError.badReceipt("Server receipt response is not valid JSON")
        }
        let receiptId = object["receiptId"] as? String ?? ""
        let chunkId = object["chunkId"] as? String ?? expectedChunkId
        let status = object["status"] as? String ?? ""
        let byteLength = (object["byteLength"] as? NSNumber)?.intValue
        let sha256 = object["sha256"] as? String
        guard !receiptId.trimmingCharacters(in: .whitespaces).isEmpty,
              chunkId.lowercased() == expectedChunkId.lowercased(),
              ["processing", "stored", "failed"].contains(status) else {
            throw IngestError.badReceipt("Server receipt response is missing a valid receiptId, chunkId, or status")
        }
        if post && result.statusCode == 200 {
            guard status == "stored", byteLength == expectedByteLength,
                  sha256?.lowercased() == expectedSha256?.lowercased() else {
                throw IngestError.badReceipt("Stored POST receipt does not match the submitted chunk metadata")
            }
        }
        if post && result.statusCode == 202 && status != "processing" {
            throw IngestError.badReceipt("Pending POST receipt must report processing status")
        }
        return IngestReceipt(statusCode: result.statusCode, receiptId: receiptId, chunkId: chunkId,
                             status: status, byteLength: byteLength, sha256: sha256)
    }
}

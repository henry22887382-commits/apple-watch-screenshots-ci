import Foundation

/// One pass over the upload queue. Port of the Wear OS `VitalsUploader.runOnce`.
/// Not paired means no upload. 404 `device_identity_not_bound` keeps data queued and clears the paired flag.
public struct UploadRunner {
    public enum Summary: Equatable {
        case uploadOff
        case waitingForPairing
        case pausedUnpaired
        case done(attempted: Int)
    }

    public let client: DeviceIngestClient
    public let store: PendingUploadStore
    public let pairedStore: PairedStore
    public let policy: RetryPolicy
    public let log: (String) -> Void

    public init(client: DeviceIngestClient, store: PendingUploadStore, pairedStore: PairedStore,
                policy: RetryPolicy = RetryPolicy(), log: @escaping (String) -> Void = { _ in }) {
        self.client = client
        self.store = store
        self.pairedStore = pairedStore
        self.policy = policy
        self.log = log
    }

    public func runOnce(nowMillis: Int64) async throws -> Summary {
        if client.baseURL.trimmingCharacters(in: .whitespaces).isEmpty { return .uploadOff }
        if !pairedStore.isPaired { return .waitingForPairing }
        var attempted = 0
        for entry in try store.list() {
            guard UploadDecision.isDue(status: entry.status, lastError: entry.lastError,
                                       attemptCount: entry.attemptCount,
                                       updatedAtMillis: entry.updatedAtEpochMillis,
                                       nowMillis: nowMillis, policy: policy) else { continue }
            attempted += 1
            if !(try await process(entry)) { return .pausedUnpaired }
        }
        return .done(attempted: attempted)
    }

    /// Returns false when the loop must stop because the device is not bound.
    private func process(_ entry: PendingUploadStore.Entry) async throws -> Bool {
        let chunkId = entry.chunkId
        let receiptId = entry.receiptId
        do {
            let receipt: IngestReceipt
            if !receiptId.isEmpty {
                receipt = try await client.getReceipt(receiptId: receiptId, chunkId: chunkId)
            } else {
                receipt = try await client.postChunk(manifestHeader: entry.manifestHeader, chunkId: chunkId,
                                                     byteLength: entry.byteLength, sha256: entry.sha256,
                                                     body: try store.body(of: entry))
            }
            let outcome = UploadDecision.forResponse(status: receipt.status)
            let state: QueueStatus = outcome == .stored ? .stored : outcome == .failedTerminal ? .failed : .processing
            try store.update(chunkId: chunkId, receiptId: receipt.receiptId, status: state,
                             lastError: outcome == .failedTerminal ? "Server receipt reports failed" : "",
                             countAttempt: true)
            log("\(chunkId) \(state.rawValue) receipt=\(receipt.receiptId) http=\(receipt.statusCode)")
        } catch IngestError.server(let code, let body) {
            let outcome = UploadDecision.forServerError(code: code, body: body, hasReceipt: !receiptId.isEmpty)
            let message = "HTTP \(code): \(body.prefix(500))"
            if outcome == .unpaired {
                try store.update(chunkId: chunkId, receiptId: "", status: .queued,
                                 lastError: UploadDecision.unpairedError, countAttempt: false)
                pairedStore.isPaired = false
                log("\(chunkId) queued unpaired \(message)")
                return false
            }
            let state: QueueStatus = outcome == .failedTerminal ? .failed : receiptId.isEmpty ? .queued : .processing
            try store.update(chunkId: chunkId, receiptId: receiptId, status: state, lastError: message,
                             countAttempt: true)
            log("\(chunkId) \(state.rawValue) \(message)")
        } catch StoreError.missingBody {
            try store.update(chunkId: chunkId, receiptId: receiptId, status: .failed,
                             lastError: "Local chunk file is missing", countAttempt: true)
            log("\(chunkId) failed local file missing")
        } catch IngestError.localChunkMismatch {
            try store.update(chunkId: chunkId, receiptId: receiptId, status: .failed,
                             lastError: "Local chunk differs from its manifest", countAttempt: true)
            log("\(chunkId) failed local chunk mismatch")
        } catch {
            try store.update(chunkId: chunkId, receiptId: receiptId,
                             status: receiptId.isEmpty ? .queued : .processing,
                             lastError: "IO: \(error)", countAttempt: true)
            log("\(chunkId) retry IO: \(error)")
        }
        return true
    }
}

/// Status shared from the phone to the watch over WatchConnectivity.
public struct CompanionStatus: Codable, Equatable, Sendable {
    public var paired: Bool
    public var participantLabel: String?
    public var pendingChunks: Int
    public var lastStoredAt: Date?
    public var lastMessage: String
    /// Which pairing this is. The watch stamps motion recordings with it. Missing from older phone builds.
    public var pairedAtSec: Int64?

    public init(paired: Bool, participantLabel: String?, pendingChunks: Int, lastStoredAt: Date?,
                lastMessage: String, pairedAtSec: Int64? = nil) {
        self.paired = paired
        self.participantLabel = participantLabel
        self.pendingChunks = pendingChunks
        self.lastStoredAt = lastStoredAt
        self.lastMessage = lastMessage
        self.pairedAtSec = pairedAtSec
    }

    public func dictionary() -> [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return ["status": data]
    }

    public static func from(_ dictionary: [String: Any]) -> CompanionStatus? {
        guard let data = dictionary["status"] as? Data else { return nil }
        return try? JSONDecoder().decode(CompanionStatus.self, from: data)
    }
}

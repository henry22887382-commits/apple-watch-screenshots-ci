import Foundation
@testable import PhysioCore

/// Records requests and answers them from a queue of canned responses.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    enum Reply {
        case http(Int, String)
        case failure(Error)
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func send(_ request: URLRequest) async throws -> HTTPResult {
        let reply: Reply = lock.withLock {
            requests.append(request)
            return replies.isEmpty ? .http(599, "no canned reply") : replies.removeFirst()
        }
        switch reply {
        case .http(let code, let body): return HTTPResult(statusCode: code, body: Data(body.utf8))
        case .failure(let error): throw error
        }
    }
}

final class MemoryPairedStore: PairedStore {
    var isPaired: Bool
    init(_ paired: Bool) { isPaired = paired }
}

final class ManualClock: @unchecked Sendable {
    var millis: Int64
    init(_ millis: Int64) { self.millis = millis }
}

enum Fixtures {
    static let device = DeviceIdentity(namespace: DeviceIdentity.appleVendorNamespace,
                                       value: "6F1C2A4E-0000-4000-8000-000000000001",
                                       platform: DeviceIdentity.applePlatform, model: "iPhone16,1")
    static let base = "https://server.example.test"

    static func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("physio-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func readings(startSec: Int64) -> [VitalsReading] {
        [
            VitalsReading.heartRate(epochSec: startSec, bpm: 72, aux: "Watch7.1")!,
            VitalsReading.stepsToday(epochSec: startSec + 10, steps: 31)!,
            VitalsReading.heartRate(epochSec: startSec + 200, bpm: 75.4, aux: "Watch7.1")!,
        ]
    }

    static func storedReceipt(chunkId: String, byteLength: Int, sha: String) -> String {
        "{\"receiptId\":\"99999999-aaaa-4bbb-8ccc-dddddddddddd\",\"chunkId\":\"\(chunkId)\",\"status\":\"stored\",\"byteLength\":\(byteLength),\"sha256\":\"\(sha)\"}"
    }
}

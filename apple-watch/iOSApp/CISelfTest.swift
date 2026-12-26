#if CI_SELFTEST
import Foundation
import PhysioCore

/// CI-only upload check. Compiled only when the build sets SWIFT_ACTIVE_COMPILATION_CONDITIONS to include
/// CI_SELFTEST (see .github/workflows/apple-watch.yml), and run only when the app is launched with
/// `-ciIngestSelfTest`. Release builds do not contain it.
///
/// It drives the real pairing client, batcher, upload queue, upload runner and URLSession transport against
/// DeviceIngestBaseURL, which in the CI build is a stand-in server on 127.0.0.1. Three cases:
///   negative: a device the server never paired -> 404 device_identity_not_bound -> runner pauses as unpaired
///   motion: a segment file as the watch writes it -> phone inbox -> upload queue -> stored
///   positive: pair this simulator's vendor ID, upload one steps_today chunk, read the receipt back
/// The outcome is written to Documents/ci-selftest-result.json for the CI step to check.
enum CISelfTest {
    static var requested: Bool { ProcessInfo.processInfo.arguments.contains("-ciIngestSelfTest") }

    private final class MemoryPaired: PairedStore {
        var isPaired: Bool
        init(_ value: Bool) { isPaired = value }
    }

    private struct Failure: Error { let message: String }

    static func run() async {
        var result: [String: Any] = ["baseURL": AppConfig.baseURL, "finished": false]
        do {
            try await perform(&result)
        } catch {
            result["error"] = "\(error)"
        }
        result["finished"] = true
        write(result)
        print("CI_SELFTEST_DONE error=\(result["error"] ?? "none")")
    }

    private static func perform(_ result: inout [String: Any]) async throws {
        let base = AppConfig.baseURL
        guard !base.isEmpty else { throw Failure(message: "DeviceIngestBaseURL is empty") }
        guard let device = await AppConfig.deviceIdentity() else { throw Failure(message: "no device identity") }
        let transport = URLSessionTransport()
        let client = DeviceIngestClient(baseURL: base, transport: transport)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ci-selftest-\(UUID().uuidString)", isDirectory: true)
        let sampleSec = Int64(Date().timeIntervalSince1970) - 600

        // Negative: the app believes it is paired, the server has never bound this identity.
        let unbound = DeviceIdentity(namespace: device.namespace, value: "ci-unbound-\(UUID().uuidString)",
                                     platform: device.platform, model: device.model)
        let negPaired = MemoryPaired(true)
        let neg = try await queueAndRun(device: unbound, client: client, paired: negPaired,
                                        directory: root.appendingPathComponent("negative"), sampleSec: sampleSec)
        result["negative"] = [
            "summary": neg.summary, "pairedAfter": negPaired.isPaired,
            "queueStatus": neg.entry.status.rawValue, "lastError": neg.entry.lastError,
            "chunkId": neg.entry.chunkId,
        ] as [String: Any]

        // Positive: pair through the real endpoints, then upload.
        let pairing = PairingClient(baseURL: base, transport: transport)
        let started = try await pairing.start(device: device)
        var status = PairingClient.PollStatus.pending
        for _ in 0..<30 {
            status = try await pairing.poll(deviceCode: started.deviceCode)
            if status != .pending { break }
            try await Task.sleep(nanoseconds: UInt64(started.pollIntervalSeconds) * 1_000_000_000)
        }
        guard status == .paired else { throw Failure(message: "pairing ended as \(status)") }
        let posPaired = MemoryPaired(true)
        let pos = try await queueAndRun(device: device, client: client, paired: posPaired,
                                        directory: root.appendingPathComponent("positive"), sampleSec: sampleSec)
        var positive: [String: Any] = [
            "summary": pos.summary, "pairedAfter": posPaired.isPaired,
            "queueStatus": pos.entry.status.rawValue, "lastError": pos.entry.lastError,
            "chunkId": pos.entry.chunkId, "receiptId": pos.entry.receiptId,
        ]
        if !pos.entry.receiptId.isEmpty {
            let receipt = try await client.getReceipt(receiptId: pos.entry.receiptId, chunkId: pos.entry.chunkId)
            positive["getReceiptStatus"] = receipt.status
            positive["getReceiptHTTP"] = receipt.statusCode
        }
        result["positive"] = positive
        result["motion"] = try await motion(device: device, client: client,
                                            directory: root.appendingPathComponent("motion"))
    }

    /// Spools one steps_today reading, cuts it into a chunk, and runs the upload queue once.
    private static func queueAndRun(device: DeviceIdentity, client: DeviceIngestClient, paired: PairedStore,
                                    directory: URL, sampleSec: Int64) async throws
        -> (summary: String, entry: PendingUploadStore.Entry) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let spool = VitalsSpool(fileURL: directory.appendingPathComponent("spool.json"))
        let store = try PendingUploadStore(directory: directory.appendingPathComponent("queue", isDirectory: true))
        guard let reading = VitalsReading.stepsToday(epochSec: sampleSec, steps: 1234) else {
            throw Failure(message: "could not build a steps_today reading")
        }
        _ = try spool.append([reading])
        let queued = try VitalsBatcher(device: device).flush(spool: spool, store: store, nowSec: sampleSec + 600)
        guard queued == 1 else { throw Failure(message: "expected 1 queued chunk, got \(queued)") }
        let runner = UploadRunner(client: client, store: store, pairedStore: paired, log: { print("CI_SELFTEST \($0)") })
        let summary = try await runner.runOnce(nowMillis: Int64(Date().timeIntervalSince1970 * 1000))
        guard let entry = try store.list().first else { throw Failure(message: "queue is empty after the run") }
        let name: String
        switch summary {
        case .uploadOff: name = "uploadOff"
        case .waitingForPairing: name = "waitingForPairing"
        case .pausedUnpaired: name = "pausedUnpaired"
        case .done: name = "done"
        }
        return (name, entry)
    }

    /// Two seconds of made-up motion. The sensors and the watch-to-phone transfer need real devices.
    private static func motion(device: DeviceIdentity, client: DeviceIngestClient, directory: URL) async throws
        -> [String: Any] {
        let outbox = directory.appendingPathComponent("watch", isDirectory: true)
        let startSec = Date().timeIntervalSince1970 - 60
        let writer = try MotionSegmentWriter(directory: outbox, pairedAtSec: 1,
                                             clockOffsetNs: { Int64(startSec * 1_000_000_000) })
        for i in 0..<100 {
            let t = Double(i) / MotionFormat.sampleRateHz
            if let a = MotionSample.accelerometer(uptimeSec: t, gX: 0, gY: 0, gZ: -1) { try writer.append(a) }
            if let g = MotionSample.gyroscope(uptimeSec: t, x: 0.1, y: 0, z: 0) { try writer.append(g) }
        }
        try writer.finish()
        let inbox = MotionInbox(directory: directory.appendingPathComponent("inbox", isDirectory: true))
        for file in MotionSegmentWriter.finished(in: outbox) {
            try inbox.receive(file, name: file.lastPathComponent)
        }
        let store = try PendingUploadStore(directory: directory.appendingPathComponent("queue", isDirectory: true))
        let queued = try inbox.queueAll(store: store, device: device, pairedAtSec: 1).queued
        let runner = UploadRunner(client: client, store: store, pairedStore: MemoryPaired(true),
                                  log: { print("CI_SELFTEST motion \($0)") })
        _ = try await runner.runOnce(nowMillis: Int64(Date().timeIntervalSince1970 * 1000))
        guard let entry = try store.list().first else { throw Failure(message: "motion queue is empty") }
        return ["queued": queued, "queueStatus": entry.status.rawValue, "lastError": entry.lastError,
                "chunkId": entry.chunkId, "receiptId": entry.receiptId]
    }

    private static func write(_ result: [String: Any]) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("ci-selftest-result.json")
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
#endif

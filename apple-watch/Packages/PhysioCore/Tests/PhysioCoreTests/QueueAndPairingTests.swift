import XCTest
@testable import PhysioCore

final class QueueAndPairingTests: XCTestCase {
    private let t0: Int64 = 1_793_404_800

    private func makeQueue(clock: ManualClock) throws -> (VitalsSpool, PendingUploadStore, VitalsBatcher) {
        let dir = Fixtures.tempDir()
        let spool = VitalsSpool(fileURL: dir.appendingPathComponent("spool.json"))
        let store = try PendingUploadStore(directory: dir.appendingPathComponent("queue"), clock: { clock.millis })
        return (spool, store, VitalsBatcher(device: Fixtures.device))
    }

    func testBatcherWaitsForWindowThenQueuesDeterministically() throws {
        let clock = ManualClock(t0 * 1000)
        let (spool, store, batcher) = try makeQueue(clock: clock)
        try spool.append(Fixtures.readings(startSec: t0) + [VitalsReading.heartRate(epochSec: t0 + 400, bpm: 80, aux: "")!])
        XCTAssertNil(batcher.nextDueBatch(spool.readAll(), nowSec: t0 + 299))
        let batch = try XCTUnwrap(batcher.nextDueBatch(spool.readAll(), nowSec: t0 + 300))
        XCTAssertEqual(batch.readings.count, 3)
        XCTAssertEqual(batch, batcher.nextDueBatch(spool.readAll().reversed(), nowSec: t0 + 900))

        XCTAssertEqual(try batcher.flush(spool: spool, store: store, nowSec: t0 + 300), 1)
        XCTAssertEqual(spool.readAll().count, 1, "the reading at +400 s stays for the next window")
        let entries = try store.list()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].status, .queued)
        XCTAssertEqual(try store.body(of: entries[0]), batch.csv)
        let manifest = try batcher.manifest(batch)
        XCTAssertEqual(manifest.startTime, "2026-10-31T00:00:00Z")
        XCTAssertEqual(manifest.endTime, "2026-10-31T00:03:20Z")
        XCTAssertEqual(manifest.sampleCount, 3)
        // Saving the same batch again is a no-op.
        XCTAssertEqual(try store.save(manifest: manifest, body: batch.csv).chunkId, entries[0].chunkId)
        XCTAssertEqual(try store.list().count, 1)
    }

    func testLateSampleInSameWindowGetsNewIds() throws {
        let batcher = VitalsBatcher(device: Fixtures.device)
        let a = try XCTUnwrap(batcher.nextDueBatch(Fixtures.readings(startSec: t0), nowSec: t0 + 600))
        let late = [VitalsReading.heartRate(epochSec: t0, bpm: 90, aux: "")!]
        let b = try XCTUnwrap(batcher.nextDueBatch(late, nowSec: t0 + 600))
        XCTAssertNotEqual(a.sessionId, b.sessionId)
    }

    func testSpoolDropsDuplicates() throws {
        let spool = VitalsSpool(fileURL: Fixtures.tempDir().appendingPathComponent("s.json"))
        XCTAssertEqual(try spool.append(Fixtures.readings(startSec: t0)), 3)
        XCTAssertEqual(try spool.append(Fixtures.readings(startSec: t0)), 0)
        XCTAssertEqual(spool.readAll().count, 3)
    }

    private func queuedEntry(_ clock: ManualClock) throws -> (PendingUploadStore, PendingUploadStore.Entry) {
        let (spool, store, batcher) = try makeQueue(clock: clock)
        try spool.append(Fixtures.readings(startSec: t0))
        try batcher.flush(spool: spool, store: store, nowSec: t0 + 300)
        return (store, try XCTUnwrap(try store.list().first))
    }

    func testRunnerDoesNothingWithoutURLOrPairing() async throws {
        let clock = ManualClock(t0 * 1000)
        let (store, _) = try queuedEntry(clock)
        let fake = FakeTransport([])
        let off = UploadRunner(client: DeviceIngestClient(baseURL: "", transport: fake), store: store,
                               pairedStore: MemoryPairedStore(true))
        let offResult = try await off.runOnce(nowMillis: clock.millis)
        XCTAssertEqual(offResult, .uploadOff)
        let unpaired = UploadRunner(client: DeviceIngestClient(baseURL: Fixtures.base, transport: fake), store: store,
                                    pairedStore: MemoryPairedStore(false))
        let unpairedResult = try await unpaired.runOnce(nowMillis: clock.millis)
        XCTAssertEqual(unpairedResult, .waitingForPairing)
        XCTAssertTrue(fake.requests.isEmpty)
    }

    func testRunnerStoresThenTrimRemovesChunk() async throws {
        let clock = ManualClock(t0 * 1000)
        let (store, entry) = try queuedEntry(clock)
        let fake = FakeTransport([.http(200, Fixtures.storedReceipt(chunkId: entry.chunkId, byteLength: entry.byteLength,
                                                                    sha: entry.sha256))])
        let runner = UploadRunner(client: DeviceIngestClient(baseURL: Fixtures.base, transport: fake), store: store,
                                  pairedStore: MemoryPairedStore(true), policy: RetryPolicy(jitter: { 0 }))
        let result = try await runner.runOnce(nowMillis: clock.millis)
        XCTAssertEqual(result, .done(attempted: 1))
        XCTAssertEqual(try store.list().first?.status, .stored)
        XCTAssertEqual(try store.trim(maxPending: 10), 0)
        XCTAssertTrue(try store.list().isEmpty)
    }

    func testRunnerProcessingThenReceiptPollAfterBackoff() async throws {
        let clock = ManualClock(t0 * 1000)
        let (store, entry) = try queuedEntry(clock)
        let fake = FakeTransport([
            .http(202, "{\"receiptId\":\"r-9\",\"status\":\"processing\"}"),
            .http(200, "{\"receiptId\":\"r-9\",\"status\":\"stored\",\"createdAt\":\"x\"}"),
        ])
        let runner = UploadRunner(client: DeviceIngestClient(baseURL: Fixtures.base, transport: fake), store: store,
                                  pairedStore: MemoryPairedStore(true), policy: RetryPolicy(jitter: { 0 }))
        _ = try await runner.runOnce(nowMillis: clock.millis)
        XCTAssertEqual(try store.list().first?.status, .processing)
        XCTAssertEqual(try store.list().first?.receiptId, "r-9")
        let early = try await runner.runOnce(nowMillis: clock.millis + 1_000)
        XCTAssertEqual(early, .done(attempted: 0), "backoff not yet over")
        _ = try await runner.runOnce(nowMillis: clock.millis + 5_000)
        XCTAssertEqual(try store.list().first?.status, .stored)
        XCTAssertEqual(fake.requests.last?.url?.path, "/api/v1/device-ingest/receipts/r-9")
        XCTAssertEqual(entry.chunkId, try store.list().first?.chunkId)
    }

    func testRunnerPausesWhenDeviceNotBound() async throws {
        let clock = ManualClock(t0 * 1000)
        let (store, _) = try queuedEntry(clock)
        let paired = MemoryPairedStore(true)
        let fake = FakeTransport([.http(404, "{\"error\":\"device_identity_not_bound\"}")])
        let runner = UploadRunner(client: DeviceIngestClient(baseURL: Fixtures.base, transport: fake), store: store,
                                  pairedStore: paired)
        let result = try await runner.runOnce(nowMillis: clock.millis)
        XCTAssertEqual(result, .pausedUnpaired)
        XCTAssertFalse(paired.isPaired)
        XCTAssertEqual(try store.list().first?.status, .queued, "data is kept")
    }

    func testRunnerRetryAndTerminalFailure() async throws {
        let clock = ManualClock(t0 * 1000)
        let (store, _) = try queuedEntry(clock)
        let fake = FakeTransport([.http(502, "staging failed"), .http(400, "bad manifest")])
        let runner = UploadRunner(client: DeviceIngestClient(baseURL: Fixtures.base, transport: fake), store: store,
                                  pairedStore: MemoryPairedStore(true), policy: RetryPolicy(jitter: { 0 }))
        _ = try await runner.runOnce(nowMillis: clock.millis)
        XCTAssertEqual(try store.list().first?.status, .queued)
        XCTAssertEqual(try store.list().first?.attemptCount, 1)
        _ = try await runner.runOnce(nowMillis: clock.millis + 5_000)
        let failed = try XCTUnwrap(try store.list().first)
        XCTAssertEqual(failed.status, .failed, "kept for operator review, never silently dropped")
        XCTAssertTrue(failed.lastError.hasPrefix("HTTP 400"))
        let again = try await runner.runOnce(nowMillis: clock.millis + 600_000)
        XCTAssertEqual(again, .done(attempted: 0))
    }

    func testTrimDropsFailedFirst() throws {
        let clock = ManualClock(t0 * 1000)
        let (spool, store, batcher) = try makeQueue(clock: clock)
        for i in 0..<3 {
            clock.millis += 1
            try spool.append([VitalsReading.heartRate(epochSec: t0 + Int64(i) * 600, bpm: 70, aux: "")!])
            try batcher.flush(spool: spool, store: store, nowSec: t0 + Int64(i) * 600 + 300)
        }
        let list = try store.list()
        XCTAssertEqual(list.count, 3)
        try store.update(chunkId: list[2].chunkId, receiptId: "", status: .failed, lastError: "x", countAttempt: true)
        XCTAssertEqual(try store.trim(maxPending: 2), 1)
        XCTAssertEqual(try store.list().map(\.chunkId), [list[0].chunkId, list[1].chunkId])
    }

    func testPairingStateMachine() {
        let clock = ManualClock(1_000)
        let store = MemoryPairedStore(false)
        let sm = PairingStateMachine(store: store, now: { clock.millis })
        XCTAssertEqual(sm.currentState, .unpaired)
        XCTAssertTrue(sm.beginRequest())
        XCTAssertFalse(sm.beginRequest())
        XCTAssertTrue(sm.onStartSucceeded(deviceCode: "dc", userCode: "AB12CD34", expiresInSeconds: 60,
                                          pollIntervalSeconds: 5))
        XCTAssertEqual(sm.currentState, .waiting)
        XCTAssertTrue(sm.onPollPending())
        clock.millis += 60_000
        XCTAssertEqual(sm.currentState, .unpaired, "code expired")
        XCTAssertNil(sm.userCode)
        XCTAssertTrue(sm.beginRequest())
        XCTAssertTrue(sm.onStartSucceeded(deviceCode: "dc2", userCode: "u", expiresInSeconds: 60, pollIntervalSeconds: 5))
        XCTAssertTrue(sm.onPollPaired())
        XCTAssertTrue(store.isPaired)
        XCTAssertEqual(PairingStateMachine(store: store).currentState, .paired)
        sm.resetToUnpaired()
        XCTAssertFalse(store.isPaired)
    }

    func testPairingClientRequestsAndResponses() async throws {
        let fake = FakeTransport([
            .http(200, "{\"deviceCode\":\"dev-1\",\"userCode\":\"ab12cd34\",\"expiresInSeconds\":600,\"pollIntervalSeconds\":5}"),
            .http(200, "{\"status\":\"pending\"}"),
            .http(200, "{\"status\":\"paired\"}"),
            .http(404, "{}"),
            .http(429, "slow down"),
        ])
        let client = PairingClient(baseURL: Fixtures.base, transport: fake)
        let start = try await client.start(device: Fixtures.device)
        XCTAssertEqual(start.deviceCode, "dev-1")
        XCTAssertEqual(PairingMessages.formatUserCode(start.userCode), "AB12-CD34")
        let startRequest = fake.requests[0]
        XCTAssertEqual(startRequest.url?.path, "/api/v1/device-pairing/start")
        let startJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: startRequest.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(Set(startJSON.keys), ["identifiers", "manufacturer", "model"])
        let ids = try XCTUnwrap(startJSON["identifiers"] as? [[String: String]])
        XCTAssertEqual(ids, [["namespace": Fixtures.device.namespace, "value": Fixtures.device.value, "platform": "ios"]])

        let pending = try await client.poll(deviceCode: "dev-1")
        XCTAssertEqual(pending, .pending)
        let paired = try await client.poll(deviceCode: "dev-1")
        XCTAssertEqual(paired, .paired)
        let expired = try await client.poll(deviceCode: "dev-1")
        XCTAssertEqual(expired, .expired)
        do {
            _ = try await client.poll(deviceCode: "dev-1")
            XCTFail("expected 429")
        } catch PairingError.server(let code, _) {
            XCTAssertEqual(code, 429)
            XCTAssertEqual(PairingMessages.pollFailed(httpStatus: code), PairingMessages.e05)
        }
        XCTAssertEqual(fake.requests[1].url?.path, "/api/v1/device-pairing/poll")
    }

    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "physio-tests-\(UUID().uuidString)")!
    }

    func testPairedStoreRecordsPairingTime() {
        let defaults = freshDefaults()
        let clock = ManualClock(100)
        let store = UserDefaultsPairedStore(defaults: defaults, nowSec: { clock.millis })
        XCTAssertFalse(store.isPaired, "a missing flag means not paired")
        XCTAssertNil(store.pairedAtSec)
        store.isPaired = true
        clock.millis = 200
        store.isPaired = true
        XCTAssertEqual(store.pairedAtSec, 100, "setting it again keeps the first time")
        store.isPaired = false
        XCTAssertNil(store.pairedAtSec)
        store.isPaired = true
        XCTAssertEqual(store.pairedAtSec, 200)
    }

    func testPairedByOlderBuildHasNoPairingTime() {
        let defaults = freshDefaults()
        defaults.set(true, forKey: "device_pairing.paired")
        let store = UserDefaultsPairedStore(defaults: defaults)
        XCTAssertTrue(store.isPaired)
        XCTAssertNil(store.pairedAtSec)
    }

    func testMachineRestoresWhenFlagBecomesReadable() {
        let store = MemoryPairedStore(false)
        let sm = PairingStateMachine(store: store)
        sm.restoreFromStore()
        XCTAssertEqual(sm.currentState, .unpaired)
        store.isPaired = true
        sm.restoreFromStore()
        XCTAssertEqual(sm.currentState, .paired)
    }

    func testCollectionStateClearsOldDataOncePerPairing() throws {
        let clock = ManualClock(t0 * 1000)
        let (spool, store, batcher) = try makeQueue(clock: clock)
        var resets = 0
        let state = CollectionState(spool: spool, store: store, defaults: freshDefaults(), resetCursors: { resets += 1 })
        func fill() throws {
            try spool.append(Fixtures.readings(startSec: t0)
                             + [VitalsReading.heartRate(epochSec: t0 + 400, bpm: 80, aux: "")!])
            try batcher.flush(spool: spool, store: store, nowSec: t0 + 300)
        }
        try fill()
        XCTAssertFalse(try state.prepare(pairedAtSec: nil), "paired by an older build: queue kept")
        XCTAssertEqual(try store.list().count, 1)

        XCTAssertTrue(try state.prepare(pairedAtSec: 100))
        XCTAssertTrue(try store.list().isEmpty)
        XCTAssertTrue(spool.readAll().isEmpty)
        XCTAssertEqual(resets, 1)

        try fill()
        XCTAssertFalse(try state.prepare(pairedAtSec: 100), "same pairing keeps its data")
        XCTAssertEqual(try store.list().count, 1)

        XCTAssertTrue(try state.prepare(pairedAtSec: 200), "a new pairing never inherits data")
        XCTAssertTrue(try store.list().isEmpty)

        try fill()
        try state.clear()
        XCTAssertTrue(try store.list().isEmpty)
        XCTAssertTrue(spool.readAll().isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [])
        XCTAssertEqual(resets, 3)
    }

    func testStepsNeverReadDaysBeforePairing() {
        let today = TaipeiDay.start(of: t0)
        let now = today + 12 * 3600
        let pairedToday = TaipeiDay.stepsQueries(nowSec: now, lastFinalizedDayStart: nil, notBeforeSec: today + 3600)
        XCTAssertEqual(pairedToday, [TaipeiDay.StepsQuery(dayStart: today, sampleSec: now, isFinal: false)])
        let pairedYesterday = TaipeiDay.stepsQueries(nowSec: now, lastFinalizedDayStart: nil,
                                                     notBeforeSec: today - 3600)
        XCTAssertEqual(pairedYesterday.map(\.dayStart), [today - TaipeiDay.daySec, today])
    }

    func testCompanionStatusRoundTrip() {
        let s = CompanionStatus(paired: true, participantLabel: "P0012", pendingChunks: 3,
                                lastStoredAt: Date(timeIntervalSince1970: 1_793_404_800), lastMessage: "ok", pairedAtSec: 1_793_400_000)
        XCTAssertEqual(CompanionStatus.from(s.dictionary()), s)
    }
}

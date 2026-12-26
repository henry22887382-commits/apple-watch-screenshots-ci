import Foundation
import HealthKit
import PhysioCore

/// Does nothing unless paired: no HealthKit read, nothing stored, nothing sent.
/// HealthKit -> spool -> 5-minute chunks -> upload queue -> server.
/// Motion segments -> inbox -> their own queue -> server. Runs one pass at a time.
actor VitalsPipeline {
    let health: HealthKitVitalsSource
    private let spool: VitalsSpool
    private let store: PendingUploadStore?
    /// Separate from vitals, whose queue drops the oldest chunks when full. Motion is never dropped.
    private let motionStore: PendingUploadStore?
    private let motionInbox = AppConfig.motionInbox()
    private let pairedStore: UserDefaultsPairedStore
    private let collection: CollectionState?
    private let onUnbound: (@Sendable () async -> Void)?
    private let logURL: URL
    private var running = false
    private var rerun = false
    private var waiters: [CheckedContinuation<String, Never>] = []
    private(set) var lastSummary = "尚未同步"
    private(set) var lastStoredAt: Date?

    init(pairedStore: UserDefaultsPairedStore, onUnbound: (@Sendable () async -> Void)? = nil) {
        let dir = AppConfig.dataDirectory()
        let health = HealthKitVitalsSource()
        let spool = VitalsSpool(fileURL: dir.appendingPathComponent("vitals-spool.json"))
        let store = try? PendingUploadStore(directory: dir.appendingPathComponent("device-ingest-queue", isDirectory: true))
        self.health = health
        self.spool = spool
        self.store = store
        let motionStore = try? PendingUploadStore(directory: dir.appendingPathComponent("motion-ingest-queue", isDirectory: true))
        self.motionStore = motionStore
        self.collection = store.map {
            CollectionState(spool: spool, store: $0, motionStore: motionStore, resetCursors: { health.resetCursors() })
        }
        self.pairedStore = pairedStore
        self.onUnbound = onUnbound
        logURL = dir.appendingPathComponent("upload.log")
    }

    func pendingCount() -> Int {
        entries().filter { $0.status != .stored }.count
    }

    func failedCount() -> Int {
        entries().filter { $0.status == .failed }.count
    }

    private func entries() -> [PendingUploadStore.Entry] {
        ((try? store?.list()) ?? []) + ((try? motionStore?.list()) ?? [])
    }

    @discardableResult
    func syncNow(reason: String) async -> String {
        // Concurrent callers await the active pass and the rerun they triggered.
        if running {
            rerun = true
            return await withCheckedContinuation { waiters.append($0) }
        }
        running = true
        defer {
            running = false
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume(returning: lastSummary) }
        }
        repeat {
            rerun = false
            await pass(reason: reason)
        } while rerun && (!Task.isCancelled || !waiters.isEmpty)
        return lastSummary
    }

    @discardableResult
    private func pass(reason: String) async -> String {
        guard pairedStore.isPaired else {
            lastSummary = AppConfig.baseURL.isEmpty ? "未設定伺服器網址，無法配對（錯誤 A01）"
                : "尚未配對，還沒開始收集心率和步數"
            return lastSummary
        }
        guard let store, let motionStore, let collection else { lastSummary = "本機儲存無法使用（錯誤 A11）"; return lastSummary }
        guard let device = await AppConfig.deviceIdentity() else {
            lastSummary = "取不到裝置識別碼（錯誤 A12）"
            return lastSummary
        }
        log("sync start reason=\(reason)")
        let pairedAtSec = pairedStore.pairedAtSec
        do {
            if try collection.prepare(pairedAtSec: pairedAtSec) { log("new pairing: cleared earlier local data") }
        } catch {
            lastSummary = "同步失敗，會自動再試（錯誤 A04）"
            log("clear before new pairing failed: \(error)")
            return lastSummary
        }
        do {
            let type = HealthKitVitalsSource.heartRateType
            let (readings, anchor) = try await health.newReadings(for: type, notBeforeSec: pairedAtSec)
            let added = try spool.append(readings)
            health.saveAnchor(anchor, for: type)
            log("read heart rate samples=\(readings.count) added=\(added)")

            let nowSec = Int64(Date().timeIntervalSince1970)
            var steps: [VitalsReading] = []
            var newestFinal: Int64?
            for query in TaipeiDay.stepsQueries(nowSec: nowSec, lastFinalizedDayStart: health.lastFinalizedStepsDay,
                                                notBeforeSec: pairedAtSec) {
                if let reading = try await health.stepsToday(query) { steps.append(reading) }
                if query.isFinal { newestFinal = query.dayStart }
            }
            let addedSteps = try spool.append(steps)
            if let newestFinal { health.lastFinalizedStepsDay = newestFinal }
            log("read steps_today rows=\(steps.count) added=\(addedSteps)")
        } catch {
            // Health data may be unreadable while the watch is locked; the next pass picks it up.
            log("healthkit read skipped: \(error)")
        }
        do {
            let motion = try motionInbox.queueAll(store: motionStore, device: device, pairedAtSec: pairedAtSec)
            if motion != MotionInbox.Outcome() {
                log("motion queued=\(motion.queued) wrongPairing=\(motion.wrongPairing) rejected=\(motion.rejected)")
            }
        } catch {
            log("motion queue failed, kept for next pass: \(error)")
        }
        do {
            let nowSec = Int64(Date().timeIntervalSince1970)
            let queued = try VitalsBatcher(device: device).flush(spool: spool, store: store, nowSec: nowSec)
            let dropped = try store.trim(maxPending: VitalsBatcher.maxPendingBatches)
            log("queued=\(queued) dropped=\(dropped)")
            var summary = try await upload(store, maxPending: VitalsBatcher.maxPendingBatches)
            if case .done = summary { summary = try await upload(motionStore, maxPending: .max) }
            switch summary {
            case .uploadOff: lastSummary = "未設定伺服器網址，資料只存在手錶（錯誤 A01）"
            case .waitingForPairing: lastSummary = "尚未配對，還沒開始收集心率和步數"
            case .pausedUnpaired:
                lastSummary = "伺服器說這支手錶沒有配對，已停止收集，請找工作人員（錯誤 A02）"
                await onUnbound?()
                try collection.clear()
                try motionInbox.removeAll()
                log("unbound by server: stopped recorder and cleared local data")
            case .done:
                let failed = failedCount()
                lastSummary = failed > 0 ? "有 \(failed) 筆上傳被拒，請找工作人員（錯誤 A03）" : "同步完成"
            }
        } catch {
            lastSummary = "同步失敗，會自動再試（錯誤 A04）"
            log("sync error: \(error)")
        }
        return lastSummary
    }

    /// Runs one queue once, then deletes what the server has stored.
    private func upload(_ queue: PendingUploadStore, maxPending: Int) async throws -> UploadRunner.Summary {
        let runner = UploadRunner(client: DeviceIngestClient(baseURL: AppConfig.baseURL,
                                                             transport: URLSessionTransport()),
                                  store: queue, pairedStore: pairedStore, log: { [weak self] line in
                                      guard let self else { return }
                                      Task { await self.log(line) }
                                  })
        _ = try queue.trim(maxPending: maxPending)
        let summary = try await runner.runOnce(nowMillis: Int64(Date().timeIntervalSince1970 * 1000))
        if try queue.list().contains(where: { $0.status == .stored }) { lastStoredAt = Date() }
        _ = try queue.trim(maxPending: maxPending)
        return summary
    }

    func log(_ line: String) {
        let text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: logURL)
        }
    }
}

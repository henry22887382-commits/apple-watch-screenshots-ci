import Foundation

/// Cuts spooled readings into fixed time windows; each closed window becomes one upload chunk.
/// Port of the Wear OS `VitalsBatcher`. A window starts at the earliest spooled reading and closes once
/// `now >= start + window`. IDs derive from the device, the window start and the body hash, so rebuilding
/// a batch after a crash gives identical bytes and IDs, while a late HealthKit sample that lands in an
/// already-uploaded time range gets its own IDs instead of a 409 conflict.
public struct VitalsBatcher: Sendable {
    /// Same as Wear OS `UPLOAD_BATCH_MINUTES`.
    public static let uploadBatchMinutes = 5
    /// Same as Wear OS: 7 days at one chunk per 5 minutes.
    public static let maxPendingBatches = 2_016

    public struct Batch: Equatable, Sendable {
        public let readings: [VitalsReading]
        public let firstSec: Int64
        public let lastSec: Int64
        public let sessionId: String
        public let csv: Data
    }

    public let device: DeviceIdentity
    public let windowSec: Int64

    public init(device: DeviceIdentity, batchMinutes: Int = VitalsBatcher.uploadBatchMinutes) {
        precondition(batchMinutes > 0, "batchMinutes must be positive")
        self.device = device
        self.windowSec = Int64(batchMinutes) * 60
    }

    public func nextDueBatch(_ all: [VitalsReading], nowSec: Int64) -> Batch? {
        guard let first = all.map(\.epochSec).min(), nowSec >= first + windowSec else { return nil }
        let selected = all.filter { $0.epochSec < first + windowSec }
        let last = selected.map(\.epochSec).max() ?? first
        let csv = VitalsFormat.buildCSV(selected)
        let sessionId = Hashing.nameUUID("apple-vitals:\(device.value):\(first):\(Hashing.sha256Hex(csv))")
        return Batch(readings: VitalsFormat.sorted(selected), firstSec: first, lastSec: last,
                     sessionId: sessionId, csv: csv)
    }

    public func manifest(_ batch: Batch) throws -> DeviceIngestManifest {
        try DeviceIngestManifest(sessionId: batch.sessionId, device: device, sequence: 1,
                                 dataFormatVersion: VitalsFormat.dataFormatVersion,
                                 startTime: VitalsFormat.formatUTC(batch.firstSec),
                                 endTime: VitalsFormat.formatUTC(batch.lastSec),
                                 sampleCount: batch.readings.count, source: VitalsFormat.source,
                                 syncStatus: VitalsFormat.syncStatus, body: batch.csv)
    }

    /// Queues every closed window, then removes its rows from the spool. Returns chunks queued.
    @discardableResult
    public func flush(spool: VitalsSpool, store: PendingUploadStore, nowSec: Int64) throws -> Int {
        var all = spool.readAll()
        var queued = 0
        while let batch = nextDueBatch(all, nowSec: nowSec) {
            try store.save(manifest: manifest(batch), body: batch.csv)
            all = all.filter { $0.epochSec >= batch.firstSec + windowSec }
            try spool.replace(with: all)
            queued += 1
        }
        return queued
    }
}

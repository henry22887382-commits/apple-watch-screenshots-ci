import Foundation

/// Phone side. Holds segments received from the watch until they are in the upload queue.
public struct MotionInbox: Sendable {
    public struct Outcome: Equatable, Sendable {
        public var queued = 0
        /// Recorded under another pairing; deleted, never uploaded.
        public var wrongPairing = 0
        /// Not a valid segment; kept as `.rejected` for inspection.
        public var rejected = 0

        public init() {}
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Takes the file over. Must finish before the WatchConnectivity callback returns, because the system
    /// deletes the original afterwards. Returns false for a name that is not a motion segment.
    @discardableResult
    public func receive(_ file: URL, name: String) throws -> Bool {
        guard let segment = MotionSegmentName(fileName: name) else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(segment.fileName)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: file, to: target)
        return true
    }

    /// Moves every received segment into the upload queue. A write failure throws and keeps the file.
    public func queueAll(store: PendingUploadStore, device: DeviceIdentity, pairedAtSec: Int64?) throws -> Outcome {
        var outcome = Outcome()
        for url in MotionSegmentWriter.finished(in: directory) {
            guard let name = MotionSegmentName(fileName: url.lastPathComponent) else { continue }
            guard name.pairedAtSec == pairedAtSec else {
                try FileManager.default.removeItem(at: url)
                outcome.wrongPairing += 1
                continue
            }
            let body = try Data(contentsOf: url)
            do {
                guard let summary = MotionFormat.summarize(body) else { throw ManifestError.invalid("motion csv") }
                let manifest = try DeviceIngestManifest(
                    sessionId: name.sessionId, device: device, sequence: name.sequence,
                    dataFormatVersion: MotionFormat.dataFormatVersion, startTime: summary.startTime,
                    endTime: summary.endTime, sampleCount: summary.sampleCount, source: MotionFormat.source,
                    syncStatus: MotionFormat.syncStatus, body: body)
                try store.save(manifest: manifest, body: body)
                outcome.queued += 1
            } catch let error where error is ManifestError || (error as? StoreError) == .chunkIdConflict {
                let kept = url.appendingPathExtension("rejected")
                try? FileManager.default.removeItem(at: kept)
                try FileManager.default.moveItem(at: url, to: kept)
                outcome.rejected += 1
                continue
            }
            try FileManager.default.removeItem(at: url)
        }
        return outcome
    }

    public func removeAll() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }
}

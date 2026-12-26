import Foundation

/// Watch side. Writes one recording as one-minute files, so a crash loses about a second and each upload
/// stays small. Not thread-safe: use from one serial queue.
public final class MotionSegmentWriter {
    public static let segmentSeconds: Int64 = 60
    private static let partialSuffix = ".partial"
    private static let flushBytes = 8 * 1024

    public let sessionId: String
    private let directory: URL
    private let pairedAtSec: Int64
    private let segmentNs: Int64
    /// Wall clock minus the sensors' uptime clock, in ns.
    private let clockOffsetNs: () -> Int64
    private var offsetNs: Int64?
    private var sequence: Int64 = 0
    private var segmentStartNs: Int64 = 0
    private var handle: FileHandle?
    private var buffer = Data()

    public init(directory: URL, sessionId: String = UUID().uuidString, pairedAtSec: Int64,
                segmentSeconds: Int64 = MotionSegmentWriter.segmentSeconds,
                clockOffsetNs: @escaping () -> Int64) throws {
        self.directory = directory
        self.sessionId = sessionId.lowercased()
        self.pairedAtSec = pairedAtSec
        self.segmentNs = segmentSeconds * 1_000_000_000
        self.clockOffsetNs = clockOffsetNs
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private var currentURL: URL {
        directory.appendingPathComponent(
            MotionSegmentName(sessionId: sessionId, sequence: sequence, pairedAtSec: pairedAtSec).fileName)
    }

    /// Returns true when this sample closed a segment (a new `.csv` is ready to send).
    @discardableResult
    public func append(_ sample: MotionSample) throws -> Bool {
        var closed = false
        if handle != nil, sample.timestampNs >= segmentStartNs + segmentNs {
            try finish()
            closed = true
        }
        if handle == nil { try open(at: sample.timestampNs) }
        buffer.append(Data(MotionFormat.row(sample, epochNs: sample.timestampNs + (offsetNs ?? 0)).utf8))
        if buffer.count >= Self.flushBytes { try flush() }
        return closed
    }

    /// Closes the open segment, if any.
    public func finish() throws {
        guard let handle else { return }
        try flush()
        try handle.close()
        self.handle = nil
        let partial = currentURL.appendingPathExtension("partial")
        try FileManager.default.moveItem(at: partial, to: currentURL)
    }

    private func open(at timestampNs: Int64) throws {
        // One clock offset for the whole recording, unless the clocks have really moved apart
        // (time corrected, or the uptime clock paused).
        let now = clockOffsetNs()
        if offsetNs.map({ abs(now - $0) > 1_000_000_000 }) ?? true { offsetNs = now }
        sequence += 1
        segmentStartNs = timestampNs
        let partial = currentURL.appendingPathExtension("partial")
        try Data(MotionFormat.header.utf8).write(to: partial)
        let handle = try FileHandle(forWritingTo: partial)
        try handle.seekToEnd()
        self.handle = handle
    }

    private func flush() throws {
        guard !buffer.isEmpty else { return }
        try handle?.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    /// Finished segments, in name order.
    public static func finished(in directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { MotionSegmentName(fileName: $0.lastPathComponent) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Turns files cut off by a crash into finished segments, dropping a half-written last row.
    /// Call before recording starts. Returns how many were found.
    @discardableResult
    public static func recover(in directory: URL) -> Int {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(partialSuffix) }
        for partial in files {
            guard let data = try? Data(contentsOf: partial) else { continue }
            let whole = data.lastIndex(of: UInt8(ascii: "\n")).map { Data(data[...$0]) } ?? Data()
            if whole.count > MotionFormat.header.utf8.count {
                guard (try? whole.write(to: partial.deletingPathExtension(), options: .atomic)) != nil else { continue }
            }
            try? FileManager.default.removeItem(at: partial)
        }
        return files.count
    }

    /// Deletes finished segments recorded under any other pairing.
    public static func removeOtherPairings(in directory: URL, keep pairedAtSec: Int64) {
        for url in finished(in: directory)
        where MotionSegmentName(fileName: url.lastPathComponent)?.pairedAtSec != pairedAtSec {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

import Foundation

public enum QueueStatus: String, Codable, Sendable {
    case queued, processing, stored, failed
}

public enum StoreError: Error, Equatable {
    case chunkIdConflict
    case missingBody
}

/// Durable local upload queue: one body file plus one JSON metadata file per chunk.
/// Bytes and IDs are kept unchanged across retries; a chunk is deleted only after a verified `stored` receipt.
public final class PendingUploadStore: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let chunkId: String
        public let sessionId: String
        public let bodyFileName: String
        public let manifestJSON: String
        public let manifestHeader: String
        public let byteLength: Int
        public let sha256: String
        public let createdAtEpochMillis: Int64
        public var status: QueueStatus
        public var receiptId: String
        public var attemptCount: Int
        public var lastError: String
        public var updatedAtEpochMillis: Int64
    }

    public let directory: URL
    private let lock = NSLock()
    private let clock: @Sendable () -> Int64

    public init(directory: URL, clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) throws {
        self.directory = directory
        self.clock = clock
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func metadataURL(_ chunkId: String) -> URL {
        directory.appendingPathComponent("\(chunkId).upload.json")
    }

    public func bodyURL(_ entry: Entry) -> URL {
        directory.appendingPathComponent(entry.bodyFileName)
    }

    /// Writes body + metadata. Safe to call twice for the same chunk; a different chunk with the same ID fails.
    @discardableResult
    public func save(manifest: DeviceIngestManifest, body: Data) throws -> Entry {
        lock.lock(); defer { lock.unlock() }
        let metaURL = metadataURL(manifest.chunkId)
        let json = manifest.json()
        if let existing = try? read(metaURL) {
            guard existing.manifestJSON == json else { throw StoreError.chunkIdConflict }
            return existing
        }
        let kind = manifest.dataFormatVersion == MotionFormat.dataFormatVersion ? "motion" : "vitals"
        let bodyName = "\(kind)-\(manifest.chunkId).csv"
        try body.write(to: directory.appendingPathComponent(bodyName), options: .atomic)
        let now = clock()
        let entry = Entry(chunkId: manifest.chunkId, sessionId: manifest.sessionId, bodyFileName: bodyName,
                          manifestJSON: json, manifestHeader: manifest.headerValue(),
                          byteLength: manifest.byteLength, sha256: manifest.sha256,
                          createdAtEpochMillis: now, status: .queued, receiptId: "", attemptCount: 0,
                          lastError: "", updatedAtEpochMillis: now)
        try write(entry)
        return entry
    }

    /// Oldest first.
    public func list() throws -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names.filter { $0.hasSuffix(".upload.json") }
            .compactMap { try? read(directory.appendingPathComponent($0)) }
            .sorted { ($0.createdAtEpochMillis, $0.chunkId) < ($1.createdAtEpochMillis, $1.chunkId) }
    }

    public func body(of entry: Entry) throws -> Data {
        guard let data = try? Data(contentsOf: bodyURL(entry)) else { throw StoreError.missingBody }
        return data
    }

    public func update(chunkId: String, receiptId: String, status: QueueStatus, lastError: String,
                       countAttempt: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        var entry = try read(metadataURL(chunkId))
        entry.receiptId = receiptId
        entry.status = status
        entry.lastError = lastError
        if countAttempt { entry.attemptCount += 1 }
        entry.updatedAtEpochMillis = clock()
        try write(entry)
    }

    public func remove(chunkId: String) throws {
        lock.lock(); defer { lock.unlock() }
        let metaURL = metadataURL(chunkId)
        if let entry = try? read(metaURL) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(entry.bodyFileName))
        }
        try? FileManager.default.removeItem(at: metaURL)
    }

    /// Deletes every chunk, sent or not.
    public func removeAll() throws {
        lock.lock(); defer { lock.unlock() }
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Removes stored chunks, then the oldest excess chunks (failed ones first). Returns unsent chunks dropped.
    public func trim(maxPending: Int) throws -> Int {
        var pending: [Entry] = []
        for e in try list() {
            if e.status == .stored { try remove(chunkId: e.chunkId) } else { pending.append(e) }
        }
        var excess = pending.count - maxPending
        var dropped = 0
        for failedPass in [true, false] where excess > 0 {
            for e in pending where excess > 0 && (e.status == .failed) == failedPass {
                try remove(chunkId: e.chunkId)
                excess -= 1
                dropped += 1
            }
        }
        return dropped
    }

    private func read(_ url: URL) throws -> Entry {
        try JSONDecoder().decode(Entry.self, from: Data(contentsOf: url))
    }

    private func write(_ entry: Entry) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(entry).write(to: metadataURL(entry.chunkId), options: .atomic)
    }
}

import Foundation

/// Readings collected from HealthKit but not yet cut into a chunk. Stored as one JSON file.
public final class VitalsSpool: @unchecked Sendable {
    public static let maxRows = 20_000
    public let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func readAll() -> [VitalsReading] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    /// Adds readings, dropping exact duplicates. Keeps at most `maxRows` (newest kept). Returns rows added.
    @discardableResult
    public func append(_ readings: [VitalsReading]) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        var all = load()
        var seen = Set(all)
        var added = 0
        for r in readings where !seen.contains(r) {
            all.append(r)
            seen.insert(r)
            added += 1
        }
        if all.count > Self.maxRows {
            all = Array(VitalsFormat.sorted(all).suffix(Self.maxRows))
        }
        try save(all)
        return added
    }

    public func replace(with readings: [VitalsReading]) throws {
        lock.lock(); defer { lock.unlock() }
        try save(readings)
    }

    private func load() -> [VitalsReading] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([VitalsReading].self, from: data)) ?? []
    }

    private func save(_ readings: [VitalsReading]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(readings).write(to: fileURL, options: .atomic)
    }
}

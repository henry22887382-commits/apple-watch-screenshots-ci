import Foundation

/// One motion reading in Wear OS units: accelerometer m/s² including gravity, gyroscope rad/s.
public struct MotionSample: Equatable, Sendable {
    public enum Sensor: String, Sendable { case accelerometer, gyroscope }

    public static let standardGravity = 9.80665
    /// Core Motion reports no per-sample accuracy; -1 means "not provided" (Wear OS sends 0-3).
    public static let accuracyNotProvided = -1

    public let timestampNs: Int64
    public let sensor: Sensor
    public let x: Double
    public let y: Double
    public let z: Double

    private init?(uptimeSec: Double, sensor: Sensor, x: Double, y: Double, z: Double) {
        guard uptimeSec.isFinite, uptimeSec >= 0, x.isFinite, y.isFinite, z.isFinite else { return nil }
        timestampNs = Int64((uptimeSec * 1_000_000_000).rounded())
        self.sensor = sensor
        self.x = x
        self.y = y
        self.z = z
    }

    /// Core Motion gives g and reads -1 on z when lying face up; Android gives m/s² and reads +9.8.
    public static func accelerometer(uptimeSec: Double, gX: Double, gY: Double, gZ: Double) -> MotionSample? {
        MotionSample(uptimeSec: uptimeSec, sensor: .accelerometer,
                     x: -gX * standardGravity, y: -gY * standardGravity, z: -gZ * standardGravity)
    }

    /// Same unit and direction on both platforms.
    public static func gyroscope(uptimeSec: Double, x: Double, y: Double, z: Double) -> MotionSample? {
        MotionSample(uptimeSec: uptimeSec, sensor: .gyroscope, x: x, y: y, z: z)
    }
}

/// `sensor-csv-v2`, copied from the Wear OS app (`MainActivity`): same header, columns and manifest values.
public enum MotionFormat {
    public static let dataFormatVersion = "sensor-csv-v2"
    public static let source = "watch-app"
    public static let syncStatus = "pending"
    public static let sampleRateHz = 50.0
    public static let header = "sensor_timestamp_ns,sample_time_utc,sensor_type,accuracy,x,y,z\n"

    public static func row(_ s: MotionSample, epochNs: Int64) -> String {
        "\(s.timestampNs),\(formatUTC(epochNs: epochNs)),\(s.sensor.rawValue),\(MotionSample.accuracyNotProvided),"
            + String(format: "%.7f,%.7f,%.7f\n", s.x, s.y, s.z)
    }

    /// Always six decimals, so times also sort correctly as text.
    public static func formatUTC(epochNs: Int64) -> String {
        let micros = epochNs / 1_000
        return String(VitalsFormat.formatUTC(micros / 1_000_000).dropLast())
            + String(format: ".%06lldZ", micros % 1_000_000)
    }

    public struct Summary: Equatable, Sendable {
        public let startTime: String
        public let endTime: String
        public let sampleCount: Int
    }

    /// Checks every row with the Wear OS rules. Returns nil when the body is not valid or has no rows.
    public static func summarize(_ body: Data) -> Summary? {
        guard let text = String(data: body, encoding: .utf8), text.hasPrefix(header), text.hasSuffix("\n") else {
            return nil
        }
        var first: Substring?
        var last: Substring?
        var count = 0
        for line in text.dropFirst(header.count).split(separator: "\n") {
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count == 7, let ts = Int64(f[0]), ts >= 0, f[1].utf8.count == 27, f[1].hasSuffix("Z"),
                  MotionSample.Sensor(rawValue: String(f[2])) != nil, Int(f[3]) != nil,
                  f[4...].allSatisfy({ Double($0)?.isFinite == true }) else { return nil }
            // The two sensors arrive slightly out of order.
            if first.map({ f[1] < $0 }) ?? true { first = f[1] }
            if last.map({ f[1] > $0 }) ?? true { last = f[1] }
            count += 1
        }
        guard let first, let last else { return nil }
        return Summary(startTime: String(first), endTime: String(last), sampleCount: count)
    }
}

/// File name of one finished segment. It carries everything the phone needs besides the rows.
public struct MotionSegmentName: Equatable, Sendable {
    public let sessionId: String
    public let sequence: Int64
    /// The pairing the recording was made under; the phone refuses any other.
    public let pairedAtSec: Int64

    public init(sessionId: String, sequence: Int64, pairedAtSec: Int64) {
        self.sessionId = sessionId.lowercased()
        self.sequence = sequence
        self.pairedAtSec = pairedAtSec
    }

    public init?(fileName: String) {
        guard fileName.hasSuffix(".csv") else { return nil }
        let parts = fileName.dropLast(4).split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "motion", UUID(uuidString: String(parts[1])) != nil,
              let sequence = Int64(parts[2]), sequence > 0, let pairedAtSec = Int64(parts[3]) else { return nil }
        self.init(sessionId: String(parts[1]), sequence: sequence, pairedAtSec: pairedAtSec)
    }

    public var fileName: String { "motion_\(sessionId)_\(sequence)_\(pairedAtSec).csv" }
}

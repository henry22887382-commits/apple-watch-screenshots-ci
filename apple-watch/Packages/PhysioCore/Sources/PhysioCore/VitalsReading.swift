import Foundation

/// One long-format `vitals-csv-v1` row: `sample_time_utc,metric,value,aux`.
public struct VitalsReading: Equatable, Hashable, Codable, Sendable {
    /// Same metric name and range as Wear OS.
    public static let heartRate = "heart_rate_bpm"
    /// Cumulative steps since Asia/Taipei midnight up to `sample_time_utc`. The server takes the last
    /// value of each Taipei calendar day as that day's steps (ParticipantHomeCalculator, server 55d4bd8).
    /// Wear OS sends `steps_since_boot` instead; HealthKit has no boot counter.
    public static let stepsToday = "steps_today"
    public static let minHeartRate: Int64 = 30
    public static let maxHeartRate: Int64 = 220
    public static let maxAuxLength = 40

    public let epochSec: Int64
    public let metric: String
    public let value: Int64
    public let aux: String

    private init(epochSec: Int64, metric: String, value: Int64, aux: String) {
        self.epochSec = epochSec
        self.metric = metric
        self.value = value
        self.aux = aux
    }

    /// Heart rate 30-220 bpm only; anything else is "not read" and returns nil (never a fake value).
    public static func heartRate(epochSec: Int64, bpm: Double, aux: String) -> VitalsReading? {
        guard bpm.isFinite else { return nil }
        let rounded = Int64(bpm.rounded())
        guard epochSec > 0, rounded >= minHeartRate, rounded <= maxHeartRate else { return nil }
        return VitalsReading(epochSec: epochSec, metric: heartRate, value: rounded, aux: cleanAux(aux))
    }

    /// Steps since Taipei midnight; aux is empty (server contract).
    public static func stepsToday(epochSec: Int64, steps: Double) -> VitalsReading? {
        guard steps.isFinite else { return nil }
        let rounded = Int64(steps.rounded())
        guard epochSec > 0, rounded >= 0 else { return nil }
        return VitalsReading(epochSec: epochSec, metric: stepsToday, value: rounded, aux: "")
    }

    /// Removes commas, quotes and control characters, then truncates to 40 characters (as Wear OS).
    static func cleanAux(_ aux: String) -> String {
        var out = ""
        for ch in aux {
            if out.count >= maxAuxLength { break }
            if ch == "," || ch == "\"" || ch == "'" { continue }
            if ch.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) { continue }
            out.append(ch)
        }
        return out
    }
}

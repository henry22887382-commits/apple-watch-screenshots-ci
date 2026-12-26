import Foundation

/// `vitals-csv-v1` body: UTF-8, LF line ends, header then rows sorted by time then metric.
public enum VitalsFormat {
    public static let dataFormatVersion = "vitals-csv-v1"
    /// Wear OS uses "wear-os-vitals".
    public static let source = "apple-watch-vitals"
    public static let syncStatus = "complete"
    public static let header = "sample_time_utc,metric,value,aux\n"

    public static func sorted(_ readings: [VitalsReading]) -> [VitalsReading] {
        readings.sorted {
            if $0.epochSec != $1.epochSec { return $0.epochSec < $1.epochSec }
            if $0.metric != $1.metric { return $0.metric < $1.metric }
            if $0.value != $1.value { return $0.value < $1.value }
            return $0.aux < $1.aux
        }
    }

    public static func buildCSV(_ readings: [VitalsReading]) -> Data {
        var csv = header
        for r in sorted(readings) {
            csv += "\(formatUTC(r.epochSec)),\(r.metric),\(r.value),\(r.aux)\n"
        }
        return Data(csv.utf8)
    }

    /// Seconds since 1970 to "yyyy-MM-ddTHH:mm:ssZ" (civil-from-days, no locale or calendar settings).
    public static func formatUTC(_ epochSec: Int64) -> String {
        func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { let q = a / b; return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q }
        let days = floorDiv(epochSec, 86_400)
        let secOfDay = epochSec - days * 86_400
        let z = days + 719_468
        let era = floorDiv(z, 146_097)
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        var year = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        if month <= 2 { year += 1 }
        return String(format: "%04lld-%02lld-%02lldT%02lld:%02lld:%02lldZ", year, month, day,
                      secOfDay / 3_600, (secOfDay % 3_600) / 60, secOfDay % 60)
    }
}

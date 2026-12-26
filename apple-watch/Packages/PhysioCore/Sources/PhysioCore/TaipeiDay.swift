import Foundation

/// Asia/Taipei calendar days (UTC+8, no daylight saving), computed from UTC seconds only, so the
/// result does not depend on the phone's time zone.
public enum TaipeiDay {
    public static let offsetSec: Int64 = 8 * 3600
    public static let daySec: Int64 = 86_400

    /// UTC epoch second of the Taipei midnight that starts the day containing `epochSec`.
    public static func start(of epochSec: Int64) -> Int64 {
        let local = epochSec + offsetSec
        let q = local / daySec
        let floored = (local % daySec != 0 && local < 0) ? q - 1 : q
        return floored * daySec - offsetSec
    }

    /// One `steps_today` reading to take: cumulative steps over [dayStart, sampleSec].
    public struct StepsQuery: Equatable, Sendable {
        public let dayStart: Int64
        public let sampleSec: Int64
        /// True for the closing row of a past day (sampled at 23:59:59 Taipei).
        public let isFinal: Bool
    }

    /// The watch syncs to the phone with some delay, so a past day is closed only after this grace time.
    public static let finalizeGraceSec: Int64 = 3 * 3600
    /// On the first run, close at most this many past days.
    public static let maxBackfillDays: Int64 = 7

    /// Queries for one sync pass.
    /// - lastFinalizedDayStart: start of the newest day already closed, or nil on the first run.
    /// - notBeforeSec: when pairing completed; days before that day are never read.
    /// Returns the queries; the caller saves the newest `isFinal` dayStart after the rows are spooled.
    public static func stepsQueries(nowSec: Int64, lastFinalizedDayStart: Int64?,
                                    notBeforeSec: Int64? = nil) -> [StepsQuery] {
        let today = start(of: nowSec)
        var queries: [StepsQuery] = []
        var day = lastFinalizedDayStart.map { $0 + daySec } ?? (today - maxBackfillDays * daySec)
        day = max(day, today - maxBackfillDays * daySec)
        if let notBeforeSec { day = max(day, start(of: notBeforeSec)) }
        while day < today {
            let end = day + daySec
            guard nowSec >= end + finalizeGraceSec else { break }
            queries.append(StepsQuery(dayStart: day, sampleSec: end - 1, isFinal: true))
            day += daySec
        }
        queries.append(StepsQuery(dayStart: today, sampleSec: nowSec, isFinal: false))
        return queries
    }
}

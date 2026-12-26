import Foundation

/// Bounded exponential retry schedule: 5 s base, doubling, max 5 min, plus 0-1 s jitter (as Wear OS).
public struct RetryPolicy: Sendable {
    public static let baseDelayMillis: Int64 = 5_000
    public static let maxDelayMillis: Int64 = 5 * 60_000
    public static let maxJitterMillis: Int64 = 1_000

    private let jitter: @Sendable () -> Int64

    public init(jitter: @escaping @Sendable () -> Int64 = { Int64.random(in: 0...1_000) }) {
        self.jitter = jitter
    }

    /// attemptCount is the number of failed requests already recorded (first retry is 1).
    public func delayMillis(attemptCount: Int) -> Int64 {
        let exponent = max(0, min(attemptCount - 1, 16))
        let base = min(Self.maxDelayMillis, Self.baseDelayMillis << Int64(exponent))
        let j = max(0, min(Self.maxJitterMillis, jitter()))
        return min(Self.maxDelayMillis, base + j)
    }
}

/// Maps server responses to queue states. Port of the Wear OS `UploadDecision`.
public enum UploadDecision {
    public enum Outcome: Equatable { case stored, receiptPending, unpaired, failedTerminal, retry }

    public static let unpairedError = "Device identity is not paired"

    public static func forResponse(status: String) -> Outcome {
        switch status {
        case "stored": return .stored
        case "failed": return .failedTerminal
        default: return .receiptPending
        }
    }

    public static func forServerError(code: Int, body: String, hasReceipt: Bool) -> Outcome {
        if code == 404 && !hasReceipt && body.contains("device_identity_not_bound") { return .unpaired }
        if code == 408 || code == 429 || (500...599).contains(code) { return .retry }
        return .failedTerminal
    }

    public static func isRetryableError(_ error: String) -> Bool {
        if error.hasPrefix("IO: ") { return true }
        guard error.hasPrefix("HTTP "), let colon = error.firstIndex(of: ":") else { return false }
        let start = error.index(error.startIndex, offsetBy: 5)
        guard start <= colon, let code = Int(error[start..<colon]) else { return false }
        return forServerError(code: code, body: "", hasReceipt: false) == .retry
    }

    /// True when an entry may be attempted now (backoff since its last attempt).
    public static func isDue(status: QueueStatus, lastError: String, attemptCount: Int, updatedAtMillis: Int64,
                             nowMillis: Int64, policy: RetryPolicy) -> Bool {
        if status == .stored || status == .failed { return false }
        let waiting = status == .processing || isRetryableError(lastError)
        if !waiting { return true }
        return nowMillis >= updatedAtMillis + policy.delayMillis(attemptCount: max(1, attemptCount))
    }
}

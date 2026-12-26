import XCTest
@testable import PhysioCore

final class HashingAndFormatTests: XCTestCase {
    func testSha256MatchesRepoFixture() {
        // fixtures/request-body.txt and fixtures/request-manifest.json at the repo root.
        XCTAssertEqual(Hashing.sha256Hex(Data("wearable-fixture-v1\n".utf8)),
                       "c6f7acb3fd28ae9a712cd778f707a5ea3d06c65daac3114d7bfa43476538aea6")
    }

    func testNameUUIDMatchesJavaNameUUIDFromBytes() {
        // Java: UUID.nameUUIDFromBytes("wearos-device-ingest:11111111-2222-4333-8444-555555555555:1")
        XCTAssertEqual(Hashing.nameUUID("wearos-device-ingest:11111111-2222-4333-8444-555555555555:1"),
                       "ff1089d4-52bd-3b11-8e8e-f133c0fde20a")
    }

    func testBase64URLHasNoPaddingAndRoundTrips() {
        let value = Hashing.base64URL(Data("{\"a\":1}".utf8))
        XCTAssertEqual(value, "eyJhIjoxfQ")
        XCTAssertEqual(Hashing.decodeBase64URL(value), Data("{\"a\":1}".utf8))
        let binary = Data([0xfb, 0xff, 0xfe])
        XCTAssertFalse(Hashing.base64URL(binary).contains("+"))
        XCTAssertFalse(Hashing.base64URL(binary).contains("/"))
        XCTAssertEqual(Hashing.decodeBase64URL(Hashing.base64URL(binary)), binary)
    }

    func testFormatUTC() {
        XCTAssertEqual(VitalsFormat.formatUTC(0), "1970-01-01T00:00:00Z")
        XCTAssertEqual(VitalsFormat.formatUTC(1_793_404_800), "2026-10-31T00:00:00Z")
        XCTAssertEqual(VitalsFormat.formatUTC(951_782_400), "2000-02-29T00:00:00Z")
        XCTAssertEqual(VitalsFormat.formatUTC(-1), "1969-12-31T23:59:59Z")
        XCTAssertEqual(VitalsFormat.formatUTC(1_798_419_723), "2026-12-28T01:02:03Z")
    }

    func testCSVHeaderOrderAndLineEnds() {
        let csv = String(decoding: VitalsFormat.buildCSV(Fixtures.readings(startSec: 1_793_404_800).reversed()),
                         as: UTF8.self)
        XCTAssertEqual(csv, """
        sample_time_utc,metric,value,aux
        2026-10-31T00:00:00Z,heart_rate_bpm,72,Watch7.1
        2026-10-31T00:00:10Z,steps_today,31,
        2026-10-31T00:03:20Z,heart_rate_bpm,75,Watch7.1

        """)
        XCTAssertFalse(csv.contains("\r"))
    }

    func testHeartRateRangeAndAuxCleaning() {
        XCTAssertNil(VitalsReading.heartRate(epochSec: 100, bpm: 0, aux: ""))
        XCTAssertNil(VitalsReading.heartRate(epochSec: 100, bpm: 29.4, aux: ""))
        XCTAssertNil(VitalsReading.heartRate(epochSec: 100, bpm: 221, aux: ""))
        XCTAssertNil(VitalsReading.heartRate(epochSec: 0, bpm: 70, aux: ""))
        XCTAssertNil(VitalsReading.heartRate(epochSec: 100, bpm: .nan, aux: ""))
        XCTAssertEqual(VitalsReading.heartRate(epochSec: 100, bpm: 220, aux: "")?.value, 220)
        let aux = VitalsReading.heartRate(epochSec: 100, bpm: 70, aux: "a,b\"c'd\ne" + String(repeating: "x", count: 60))!.aux
        XCTAssertEqual(aux.count, 40)
        XCTAssertTrue(aux.hasPrefix("abcde"))
        XCTAssertNil(VitalsReading.stepsToday(epochSec: 100, steps: -1))
        XCTAssertEqual(VitalsReading.stepsToday(epochSec: 100, steps: 0)?.aux, "")
        XCTAssertEqual(VitalsReading.stepsToday(epochSec: 100, steps: 1234.4)?.value, 1234)
    }

    func testMetricNamesMatchServerPattern() {
        // Server VitalsCsv: ^[a-z][a-z0-9_]{0,39}$
        let pattern = try! NSRegularExpression(pattern: "^[a-z][a-z0-9_]{0,39}$")
        for m in [VitalsReading.heartRate, VitalsReading.stepsToday] {
            XCTAssertNotNil(pattern.firstMatch(in: m, range: NSRange(m.startIndex..., in: m)), m)
        }
        XCTAssertEqual(VitalsFormat.dataFormatVersion, "vitals-csv-v1")
        XCTAssertEqual(VitalsFormat.header, "sample_time_utc,metric,value,aux\n")
    }

    func testTaipeiDayStart() {
        // 2026-10-31T00:00:00Z is 08:00 Taipei; that Taipei day starts 2026-10-30T16:00:00Z.
        XCTAssertEqual(TaipeiDay.start(of: 1_793_404_800), 1_793_404_800 - 8 * 3600)
        // 2026-10-30T15:59:59Z is 23:59:59 Taipei on 10-30; its day starts 2026-10-29T16:00:00Z.
        XCTAssertEqual(TaipeiDay.start(of: 1_793_404_800 - 8 * 3600 - 1), 1_793_404_800 - 8 * 3600 - 86_400)
        XCTAssertEqual(TaipeiDay.start(of: 1_793_404_800 - 8 * 3600), 1_793_404_800 - 8 * 3600)
    }

    func testStepsQueries() {
        let dayStart: Int64 = 1_793_404_800 - 8 * 3600   // Taipei 2026-10-31 00:00
        // 01:00 Taipei: yesterday not closed yet (3 h grace), only today.
        let early = TaipeiDay.stepsQueries(nowSec: dayStart + 3600, lastFinalizedDayStart: dayStart - 2 * 86_400)
        XCTAssertEqual(early, [.init(dayStart: dayStart, sampleSec: dayStart + 3600, isFinal: false)])
        // 04:00 Taipei: yesterday closes at 23:59:59.
        let later = TaipeiDay.stepsQueries(nowSec: dayStart + 4 * 3600, lastFinalizedDayStart: dayStart - 2 * 86_400)
        XCTAssertEqual(later, [
            .init(dayStart: dayStart - 86_400, sampleSec: dayStart - 1, isFinal: true),
            .init(dayStart: dayStart, sampleSec: dayStart + 4 * 3600, isFinal: false),
        ])
        // Already closed: nothing repeated.
        XCTAssertEqual(TaipeiDay.stepsQueries(nowSec: dayStart + 4 * 3600, lastFinalizedDayStart: dayStart - 86_400).count, 1)
        // First run: at most 7 past days.
        let first = TaipeiDay.stepsQueries(nowSec: dayStart + 4 * 3600, lastFinalizedDayStart: nil)
        XCTAssertEqual(first.filter(\.isFinal).count, 7)
        XCTAssertEqual(first.first?.dayStart, dayStart - 7 * 86_400)
        XCTAssertEqual(VitalsFormat.formatUTC(later[0].sampleSec), "2026-10-30T15:59:59Z")
    }

    func testParticipantLabel() {
        XCTAssertEqual(ParticipantLabel.normalize(" p0012 "), "P0012")
        XCTAssertEqual(ParticipantLabel.normalize("P9999"), "P9999")
        XCTAssertNil(ParticipantLabel.normalize("P012"))
        XCTAssertNil(ParticipantLabel.normalize("P00123"))
        XCTAssertNil(ParticipantLabel.normalize("X0012"))
        XCTAssertNil(ParticipantLabel.normalize("P00١2"))
        XCTAssertNil(ParticipantLabel.normalize(""))
    }

    func testRetryPolicyBackoff() {
        let p = RetryPolicy(jitter: { 0 })
        XCTAssertEqual(p.delayMillis(attemptCount: 1), 5_000)
        XCTAssertEqual(p.delayMillis(attemptCount: 2), 10_000)
        XCTAssertEqual(p.delayMillis(attemptCount: 7), 300_000)
        XCTAssertEqual(p.delayMillis(attemptCount: 100), 300_000)
        XCTAssertEqual(RetryPolicy(jitter: { 5_000 }).delayMillis(attemptCount: 1), 6_000)
    }

    func testUploadDecision() {
        XCTAssertEqual(UploadDecision.forServerError(code: 404, body: "{\"error\":\"device_identity_not_bound\"}", hasReceipt: false), .unpaired)
        XCTAssertEqual(UploadDecision.forServerError(code: 404, body: "device_identity_not_bound", hasReceipt: true), .failedTerminal)
        XCTAssertEqual(UploadDecision.forServerError(code: 502, body: "", hasReceipt: false), .retry)
        XCTAssertEqual(UploadDecision.forServerError(code: 429, body: "", hasReceipt: false), .retry)
        XCTAssertEqual(UploadDecision.forServerError(code: 409, body: "", hasReceipt: false), .failedTerminal)
        XCTAssertTrue(UploadDecision.isRetryableError("HTTP 503: x"))
        XCTAssertTrue(UploadDecision.isRetryableError("IO: timeout"))
        XCTAssertFalse(UploadDecision.isRetryableError("HTTP 400: x"))
        XCTAssertFalse(UploadDecision.isRetryableError(""))
    }
}

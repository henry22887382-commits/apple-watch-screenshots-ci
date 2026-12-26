import XCTest
@testable import PhysioCore

final class MotionTests: XCTestCase {
    private let session = "6f1c2a4e-0000-4000-8000-0000000000aa"
    private let epochNs: Int64 = 1_793_404_800_000_000_000

    private func sample(_ sec: Double) -> MotionSample {
        MotionSample.accelerometer(uptimeSec: sec, gX: 0, gY: 0, gZ: -1)!
    }

    private func writer(_ dir: URL, pairedAtSec: Int64 = 100, offset: @escaping () -> Int64) throws -> MotionSegmentWriter {
        try MotionSegmentWriter(directory: dir, sessionId: session, pairedAtSec: pairedAtSec, clockOffsetNs: offset)
    }

    func testRowMatchesWearFormatUnitsAndSign() {
        // Face up at rest: Apple z = -1 g, Android z = +9.80665 m/s².
        let row = MotionFormat.row(sample(1.5), epochNs: epochNs + 123_456_789)
        let time = VitalsFormat.formatUTC(epochNs / 1_000_000_000).dropLast() + ".123456Z"
        XCTAssertTrue(row.hasPrefix("1500000000,\(time),accelerometer,-1,"), row)
        XCTAssertTrue(row.hasSuffix(",9.8066500\n"), row)
        let gyro = MotionSample.gyroscope(uptimeSec: 0, x: 0.5, y: -1, z: 2)!
        XCTAssertTrue(MotionFormat.row(gyro, epochNs: epochNs).hasSuffix("gyroscope,-1,0.5000000,-1.0000000,2.0000000\n"))
        XCTAssertNil(MotionSample.gyroscope(uptimeSec: 0, x: .nan, y: 0, z: 0))
    }

    func testSummaryUsesEarliestAndLatestTimeAndRejectsBadRows() throws {
        let rows = [2.0, 1.0, 3.0].map { MotionFormat.row(sample($0), epochNs: epochNs + Int64($0 * 1e9)) }
        let body = MotionFormat.header + rows.joined()
        let summary = try XCTUnwrap(MotionFormat.summarize(Data(body.utf8)))
        XCTAssertEqual(summary.sampleCount, 3)
        XCTAssertEqual(summary.startTime, MotionFormat.formatUTC(epochNs: epochNs + 1_000_000_000))
        XCTAssertEqual(summary.endTime, MotionFormat.formatUTC(epochNs: epochNs + 3_000_000_000))
        XCTAssertNil(MotionFormat.summarize(Data(MotionFormat.header.utf8)))
        XCTAssertNil(MotionFormat.summarize(Data((body + "1,2\n").utf8)))
        XCTAssertNil(MotionFormat.summarize(Data(body.dropLast(5).utf8)))
    }

    func testFileNameRoundTrip() {
        let name = MotionSegmentName(sessionId: session.uppercased(), sequence: 7, pairedAtSec: 100)
        XCTAssertEqual(MotionSegmentName(fileName: name.fileName), name)
        XCTAssertNil(MotionSegmentName(fileName: name.fileName + ".partial"))
        XCTAssertNil(MotionSegmentName(fileName: "motion_../../x_1_100.csv"))
    }

    func testWriterCutsSegmentsWithoutLosingRowsAndKeepsOneClock() throws {
        let dir = Fixtures.tempDir()
        var offset = epochNs
        let w = try writer(dir, offset: { offset })
        var closed = 0
        for i in 0..<(50 * 130) {
            if i == 50 * 30 { offset += 400_000_000 }  // small drift: ignored
            if try w.append(sample(Double(i) / 50)) { closed += 1 }
        }
        XCTAssertEqual(closed, 2)
        try w.finish()
        let files = MotionSegmentWriter.finished(in: dir)
        XCTAssertEqual(files.compactMap { MotionSegmentName(fileName: $0.lastPathComponent)?.sequence }, [1, 2, 3])
        let summaries = try files.map { try XCTUnwrap(MotionFormat.summarize(Data(contentsOf: $0))) }
        XCTAssertEqual(summaries.map(\.sampleCount), [3000, 3000, 500])
        XCTAssertEqual(summaries[1].startTime, MotionFormat.formatUTC(epochNs: epochNs + 60_000_000_000))
    }

    func testWriterFollowsARealClockChangeAtTheNextSegment() throws {
        let dir = Fixtures.tempDir()
        var offset = epochNs
        let w = try writer(dir, offset: { offset })
        try w.append(sample(0))
        offset += 5_000_000_000
        try w.append(sample(60))
        try w.finish()
        let second = try XCTUnwrap(MotionSegmentWriter.finished(in: dir).last)
        XCTAssertEqual(MotionFormat.summarize(try Data(contentsOf: second))?.startTime,
                       MotionFormat.formatUTC(epochNs: epochNs + 65_000_000_000))
    }

    func testRecoverKeepsWholeRowsAndDropsEmptyFiles() throws {
        let dir = Fixtures.tempDir()
        let name = MotionSegmentName(sessionId: session, sequence: 1, pairedAtSec: 100).fileName
        let empty = MotionSegmentName(sessionId: session, sequence: 2, pairedAtSec: 100).fileName
        let row = MotionFormat.row(sample(1), epochNs: epochNs)
        try Data((MotionFormat.header + row + row.prefix(20)).utf8)
            .write(to: dir.appendingPathComponent(name + ".partial"))
        try Data(MotionFormat.header.utf8).write(to: dir.appendingPathComponent(empty + ".partial"))
        XCTAssertEqual(MotionSegmentWriter.recover(in: dir), 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [name])
        XCTAssertEqual(MotionFormat.summarize(try Data(contentsOf: dir.appendingPathComponent(name)))?.sampleCount, 1)
    }

    func testInboxQueuesOnlyTheCurrentPairingAndIgnoresRepeats() throws {
        let watch = Fixtures.tempDir()
        let inbox = MotionInbox(directory: Fixtures.tempDir().appendingPathComponent("inbox"))
        let store = try PendingUploadStore(directory: Fixtures.tempDir().appendingPathComponent("motion"))
        func deliver(pairedAtSec: Int64) throws {
            let w = try writer(watch, pairedAtSec: pairedAtSec, offset: { self.epochNs })
            try w.append(sample(1))
            try w.finish()
            for f in MotionSegmentWriter.finished(in: watch) {
                XCTAssertTrue(try inbox.receive(f, name: f.lastPathComponent))
            }
        }
        try deliver(pairedAtSec: 100)
        XCTAssertEqual(try inbox.queueAll(store: store, device: Fixtures.device, pairedAtSec: 100).queued, 1)
        let entry = try XCTUnwrap(store.list().first)
        XCTAssertEqual(entry.sessionId, session)

        try deliver(pairedAtSec: 100)  // the watch sent the same file twice
        _ = try inbox.queueAll(store: store, device: Fixtures.device, pairedAtSec: 100)
        XCTAssertEqual(try store.list().count, 1)

        try deliver(pairedAtSec: 50)
        XCTAssertEqual(try inbox.queueAll(store: store, device: Fixtures.device, pairedAtSec: 100).wrongPairing, 1)
        XCTAssertEqual(try store.list().count, 1)
        XCTAssertTrue(MotionSegmentWriter.finished(in: inbox.directory).isEmpty)
        XCTAssertFalse(try inbox.receive(watch, name: "other.csv"))
    }

    func testInboxSetsInvalidFilesAside() throws {
        let inbox = MotionInbox(directory: Fixtures.tempDir())
        let store = try PendingUploadStore(directory: Fixtures.tempDir().appendingPathComponent("motion"))
        let name = MotionSegmentName(sessionId: session, sequence: 1, pairedAtSec: 100).fileName
        try Data("junk".utf8).write(to: inbox.directory.appendingPathComponent(name))
        XCTAssertEqual(try inbox.queueAll(store: store, device: Fixtures.device, pairedAtSec: 100).rejected, 1)
        XCTAssertEqual(try inbox.queueAll(store: store, device: Fixtures.device, pairedAtSec: 100), MotionInbox.Outcome())
        XCTAssertTrue(try store.list().isEmpty)
    }

    func testStatusFromOlderPhoneBuildStillDecodes() throws {
        let old = CompanionStatus(paired: true, participantLabel: nil, pendingChunks: 0, lastStoredAt: nil, lastMessage: "")
        XCTAssertNil(CompanionStatus.from(old.dictionary())?.pairedAtSec)
    }
}

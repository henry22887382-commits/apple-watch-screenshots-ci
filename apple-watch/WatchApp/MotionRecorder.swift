import CoreMotion
import Foundation
import HealthKit
import PhysioCore

/// Takes sensor callbacks on one serial queue and writes them to segment files.
/// All mutable state is touched only on `queue`.
private final class MotionSampler: @unchecked Sendable {
    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    private var writer: MotionSegmentWriter?
    private var accelerometerRows = 0
    private var failed = false

    var available: Bool { manager.isAccelerometerAvailable && manager.isDeviceMotionAvailable }

    func start(directory: URL, pairedAtSec: Int64, onSegment: @escaping @Sendable () -> Void,
               onRows: @escaping @Sendable (Int) -> Void, onFailure: @escaping @Sendable () -> Void) throws {
        let writer = try MotionSegmentWriter(directory: directory, pairedAtSec: pairedAtSec, clockOffsetNs: {
            Int64((Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime) * 1_000_000_000)
        })
        queue.addOperation {
            self.writer = writer
            self.accelerometerRows = 0
            self.failed = false
        }
        let write: @Sendable (MotionSample?, Bool) -> Void = { sample, isAccelerometer in
            guard let sample, let writer = self.writer, !self.failed else { return }
            do {
                if try writer.append(sample) { onSegment() }
                if isAccelerometer {
                    self.accelerometerRows += 1
                    if self.accelerometerRows % 100 == 0 { onRows(self.accelerometerRows) }
                }
            } catch {
                self.failed = true
                onFailure()
            }
        }
        let interval = 1 / MotionFormat.sampleRateHz
        manager.accelerometerUpdateInterval = interval
        manager.deviceMotionUpdateInterval = interval
        manager.startAccelerometerUpdates(to: queue) { data, _ in
            guard let data else { return }
            let a = data.acceleration
            write(.accelerometer(uptimeSec: data.timestamp, gX: a.x, gY: a.y, gZ: a.z), true)
        }
        // Bias-corrected rotation, the counterpart of Android's TYPE_GYROSCOPE.
        manager.startDeviceMotionUpdates(to: queue) { data, _ in
            guard let data else { return }
            let r = data.rotationRate
            write(.gyroscope(uptimeSec: data.timestamp, x: r.x, y: r.y, z: r.z), false)
        }
    }

    /// Stops the sensors, closes the last file, then calls back with any finish error.
    func stop(then done: @escaping @Sendable (Error?) -> Void) {
        manager.stopAccelerometerUpdates()
        manager.stopDeviceMotionUpdates()
        queue.addOperation {
            var finishError: Error?
            do {
                try self.writer?.finish()
            } catch {
                finishError = error
            }
            self.writer = nil
            done(finishError)
        }
    }
}

/// Start/stop motion recording on the watch. A workout session keeps it running with the screen off;
/// no workout is saved. Finished files move straight into the local upload inbox on the watch.
@MainActor
final class MotionRecorder: NSObject, ObservableObject {
    enum Phase { case idle, starting, recording, stopping }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var startedAt: Date?
    /// Measured accelerometer rate, to compare with the requested 50 Hz.
    @Published private(set) var measuredHz: Double?
    @Published private(set) var filesWaiting = 0
    @Published private(set) var message = ""

    var onSegmentReady: (() -> Void)?

    private let healthStore = HKHealthStore()
    private let sampler = MotionSampler()
    private var session: HKWorkoutSession?
    private var pairedAtSec: Int64?
    private var startGeneration = 0
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private let directory: URL

    override init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("motion", isDirectory: true)
        super.init()
        // Readable while the watch is locked, so recording can continue off the wrist.
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        if MotionSegmentWriter.recover(in: directory) > 0 {
            message = "上次紀錄中途斷掉，已錄到的會照常送出"
            healthStore.recoverActiveWorkoutSession { session, _ in session?.end() }
        }
        updateWaiting()
    }

    /// Called whenever pairing state changes. Nothing recorded under another pairing is kept.
    func setPairing(_ newValue: Int64?) {
        guard newValue != pairedAtSec || newValue == nil else { return }
        pairedAtSec = newValue
        startGeneration += 1
        if phase == .recording || phase == .starting {
            stop(message: "配對已變更，紀錄已停止")
        } else if phase == .idle {
            sendFinished()
        }
    }

    /// Invalidates pairing, stops any active/pending recording, and waits until the writer closes.
    func stopAndWait(message: String = "") async {
        pairedAtSec = nil
        startGeneration += 1
        if phase == .recording || phase == .stopping {
            if phase == .recording { stop(message: message) }
            await withCheckedContinuation { stopWaiters.append($0) }
        } else if phase == .starting {
            stop(message: message)
        }
        sendFinished()
    }

    func start() async {
        guard phase == .idle else { return }
        guard let pairing = pairedAtSec else {
            message = "請先完成配對"
            return
        }
        guard sampler.available else {
            message = "這支手錶讀不到加速度或陀螺儀"
            return
        }
        startGeneration += 1
        let gen = startGeneration
        phase = .starting
        message = ""
        do {
            try await healthStore.requestAuthorization(toShare: [HKObjectType.workoutType()], read: [])
            guard startGeneration == gen, phase == .starting, pairedAtSec == pairing else {
                if startGeneration == gen, phase == .starting { phase = .idle }
                return
            }
            guard healthStore.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized else {
                phase = .idle
                message = "請允許「體能訓練」權限，螢幕關掉時才能繼續紀錄"
                return
            }
            let configuration = HKWorkoutConfiguration()
            configuration.activityType = .other
            configuration.locationType = .unknown
            let session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            session.delegate = self
            let now = Date()
            try sampler.start(
                directory: directory, pairedAtSec: pairing,
                onSegment: { [weak self] in Task { @MainActor in self?.sendFinished() } },
                onRows: { [weak self] rows in Task { @MainActor in self?.updateRate(rows) } },
                onFailure: { [weak self] in Task { @MainActor in self?.stop(message: "寫入失敗，紀錄已停止（可能空間不足）") } })
            session.startActivity(with: now)
            self.session = session
            startedAt = now
            measuredHz = nil
            phase = .recording
        } catch {
            guard startGeneration == gen else { return }
            phase = .idle
            message = "無法開始紀錄，請再試一次"
        }
    }

    func stop(message: String = "") {
        guard phase == .recording || phase == .starting else { return }
        self.message = message
        guard phase == .recording else {
            startGeneration += 1
            phase = .idle
            sendFinished()
            return
        }
        phase = .stopping
        let session = self.session
        self.session = nil
        sampler.stop { [weak self] finishError in
            Task { @MainActor in
                session?.end()
                guard let self else { return }
                if finishError != nil, self.message.isEmpty {
                    self.message = "存檔失敗，紀錄可能不完整（可能空間不足）"
                }
                self.phase = .idle
                self.startedAt = nil
                self.sendFinished()
                let waiters = self.stopWaiters
                self.stopWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
    }

    /// Moves finished segments into the local upload inbox and triggers upload.
    func sendFinished() {
        guard let pairedAtSec else {
            // Not paired: nothing may leave the watch.
            MotionSegmentWriter.finished(in: directory).forEach { try? FileManager.default.removeItem(at: $0) }
            updateWaiting()
            return
        }
        MotionSegmentWriter.removeOtherPairings(in: directory, keep: pairedAtSec)
        let inbox = AppConfig.motionInbox()
        var moved = false
        for url in MotionSegmentWriter.finished(in: directory) {
            if (try? inbox.receive(url, name: url.lastPathComponent)) == true {
                moved = true
            }
        }
        updateWaiting()
        if moved { onSegmentReady?() }
    }

    private func updateWaiting() {
        filesWaiting = MotionSegmentWriter.finished(in: directory).count
    }

    private func updateRate(_ rows: Int) {
        guard phase == .recording, let startedAt else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        if elapsed > 1 { measuredHz = Double(rows) / elapsed }
    }
}

extension MotionRecorder: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState, date: Date) {
        guard toState == .ended || toState == .stopped else { return }
        Task { @MainActor in self.sessionLost(workoutSession) }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor in self.sessionLost(workoutSession) }
    }

    /// Another workout app or the system ended it. After our own stop `session` is already nil.
    private func sessionLost(_ lost: HKWorkoutSession) {
        guard session === lost else { return }
        stop(message: "紀錄被系統中斷，請重新按開始")
    }
}

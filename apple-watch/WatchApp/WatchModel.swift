import Foundation
import HealthKit
import PhysioCore
import WatchConnectivity

/// Watch side: shows the latest heart rate and today's steps from the watch's own HealthKit store,
/// plus the pairing/upload status sent by the iPhone, and owns the motion recorder. The iPhone does the uploading.
@MainActor
final class WatchModel: NSObject, ObservableObject {
    @Published private(set) var heartRate: Int?
    @Published private(set) var heartRateTime: Date?
    @Published private(set) var stepsToday: Int?
    @Published private(set) var status: CompanionStatus?
    @Published private(set) var healthMessage = ""

    let recorder = MotionRecorder()
    private let store = HKHealthStore()
    private let statusKey = "companion.status"

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: statusKey) {
            status = try? JSONDecoder().decode(CompanionStatus.self, from: data)
        }
        recorder.setPairing(pairing)
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    private var pairing: Int64? { status?.paired == true ? status?.pairedAtSec : nil }

    /// Reads nothing until the iPhone has said it is paired.
    func refresh() async {
        guard status?.paired == true else {
            heartRate = nil
            heartRateTime = nil
            stepsToday = nil
            healthMessage = ""
            return
        }
        guard HKHealthStore.isHealthDataAvailable() else {
            healthMessage = "這支手錶無法讀取健康資料"
            return
        }
        let hr = HKQuantityType(.heartRate)
        let steps = HKQuantityType(.stepCount)
        do {
            try await store.requestAuthorization(toShare: [], read: [hr, steps])
        } catch {
            healthMessage = "請允許讀取心率和步數"
            return
        }
        healthMessage = ""
        await loadLatestHeartRate(hr)
        await loadStepsToday(steps)
    }

    private func loadLatestHeartRate(_ type: HKQuantityType) async {
        let descriptor = HKSampleQueryDescriptor(predicates: [.quantitySample(type: type)],
                                                 sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
                                                 limit: 1)
        guard let sample = try? await descriptor.result(for: store).first else { return }
        let bpm = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        // Same validity range as the uploaded data.
        if let reading = VitalsReading.heartRate(epochSec: Int64(sample.endDate.timeIntervalSince1970), bpm: bpm, aux: "") {
            heartRate = Int(reading.value)
            heartRateTime = sample.endDate
        }
    }

    private func loadStepsToday(_ type: HKQuantityType) async {
        // Same day boundary as the uploaded steps_today: Asia/Taipei midnight.
        let start = Date(timeIntervalSince1970: TimeInterval(TaipeiDay.start(of: Int64(Date().timeIntervalSince1970))))
        let predicate = HKQuery.predicateForSamples(withStart: start, end: Date())
        let descriptor = HKStatisticsQueryDescriptor(predicate: .quantitySample(type: type, predicate: predicate),
                                                     options: .cumulativeSum)
        if let sum = try? await descriptor.result(for: store)?.sumQuantity() {
            stepsToday = Int(sum.doubleValue(for: .count()))
        }
    }

    fileprivate func apply(_ newStatus: CompanionStatus) {
        let pairingChanged = status?.paired != newStatus.paired
        status = newStatus
        if let data = try? JSONEncoder().encode(newStatus) {
            UserDefaults.standard.set(data, forKey: statusKey)
        }
        recorder.setPairing(pairing)
        if pairingChanged { Task { await refresh() } }
    }
}

extension WatchModel: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let status = CompanionStatus.from(session.receivedApplicationContext)
        Task { @MainActor in
            if let status { self.apply(status) }
            self.recorder.sendFinished()
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let name = fileTransfer.file.fileURL.lastPathComponent
        Task { @MainActor in self.recorder.transferFinished(name: name, succeeded: error == nil) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let status = CompanionStatus.from(applicationContext) else { return }
        Task { @MainActor in self.apply(status) }
    }
}

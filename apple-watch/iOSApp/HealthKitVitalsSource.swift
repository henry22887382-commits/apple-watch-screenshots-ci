import Foundation
import HealthKit
import PhysioCore

/// Reads heart rate and step samples that the Apple Watch syncs into the iPhone's Health store.
/// Uses anchored queries, so each sample is read once; the anchor is saved only after the spool write.
final class HealthKitVitalsSource: @unchecked Sendable {
    static let heartRateType = HKQuantityType(.heartRate)
    static let stepType = HKQuantityType(.stepCount)
    static var readTypes: Set<HKObjectType> { [heartRateType, stepType] }

    let store = HKHealthStore()
    private let defaults: UserDefaults
    private var observers: [HKObserverQuery] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    func requestAuthorization() async throws {
        try await store.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    /// Reads new samples of one type. Returns readings and the new anchor (not yet saved).
    /// Samples from before `notBeforeSec` (pairing time) are never returned, even if the watch syncs them later.
    func newReadings(for type: HKQuantityType, notBeforeSec: Int64?) async throws -> ([VitalsReading], HKQueryAnchor?) {
        let anchor = loadAnchor(type)
        let pairedAt = notBeforeSec.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        // First run: at most the last 7 days, matching the local queue's 7-day capacity.
        let earliest = anchor == nil
            ? max(pairedAt ?? .distantPast, Date(timeIntervalSinceNow: -7 * 86_400)) : pairedAt
        let predicate = earliest.map {
            HKQuery.predicateForSamples(withStart: $0, end: nil, options: .strictStartDate)
        }
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: predicate)], anchor: anchor, limit: 5_000)
        let result = try await descriptor.result(for: store)
        let readings = result.addedSamples.compactMap { Self.reading(from: $0, type: type) }
        return (readings, result.newAnchor)
    }

    static func reading(from sample: HKQuantitySample, type: HKQuantityType) -> VitalsReading? {
        guard type == heartRateType else { return nil }
        let start = Int64(sample.startDate.timeIntervalSince1970)
        // Product type such as "Watch7,1"; commas are not allowed in the CSV aux column.
        let product = (sample.sourceRevision.productType ?? "").replacingOccurrences(of: ",", with: ".")
        let bpm = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        return VitalsReading.heartRate(epochSec: start, bpm: bpm, aux: product)
    }

    /// `steps_today`: cumulative steps from Taipei midnight up to the sample time (HealthKit de-duplicates
    /// watch and phone step sources in the cumulative sum). Returns nil when the sum is unavailable.
    func stepsToday(_ query: TaipeiDay.StepsQuery) async throws -> VitalsReading? {
        let start = Date(timeIntervalSince1970: TimeInterval(query.dayStart))
        let end = Date(timeIntervalSince1970: TimeInterval(query.sampleSec + 1))
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let descriptor = HKStatisticsQueryDescriptor(
            predicate: .quantitySample(type: Self.stepType, predicate: predicate), options: .cumulativeSum)
        let steps = try await descriptor.result(for: store)?.sumQuantity()?.doubleValue(for: .count()) ?? 0
        return VitalsReading.stepsToday(epochSec: query.sampleSec, steps: steps)
    }

    var lastFinalizedStepsDay: Int64? {
        get { defaults.object(forKey: "steps.lastFinalizedDay") as? Int64 }
        set { defaults.set(newValue, forKey: "steps.lastFinalizedDay") }
    }

    func saveAnchor(_ anchor: HKQueryAnchor?, for type: HKQuantityType) {
        guard let anchor,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) else { return }
        defaults.set(data, forKey: "hk.anchor.\(type.identifier)")
    }

    /// Forgets how far each type was read, so the next pairing starts fresh.
    func resetCursors() {
        for type in [Self.heartRateType, Self.stepType] {
            defaults.removeObject(forKey: "hk.anchor.\(type.identifier)")
        }
        defaults.removeObject(forKey: "steps.lastFinalizedDay")
    }

    private func loadAnchor(_ type: HKQuantityType) -> HKQueryAnchor? {
        guard let data = defaults.data(forKey: "hk.anchor.\(type.identifier)") else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    /// Wakes the app when new samples arrive. iOS decides the real pace; steps are at most hourly.
    /// Main thread only. Call only while paired.
    func startObservers(onChange: @escaping @Sendable () async -> Void) {
        guard isAvailable, observers.isEmpty else { return }
        for type in [Self.heartRateType, Self.stepType] {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
                guard error == nil else { completion(); return }
                Task {
                    await onChange()
                    completion()
                }
            }
            store.execute(query)
            observers.append(query)
            store.enableBackgroundDelivery(for: type, frequency: type == Self.heartRateType ? .immediate : .hourly) { _, _ in }
        }
    }

    /// Main thread only. Background delivery outlives the process, so it is turned off even when this
    /// launch started no observers.
    func stopObservers() {
        observers.forEach(store.stop)
        observers = []
        guard isAvailable else { return }
        store.disableAllBackgroundDelivery { _, _ in }
    }
}

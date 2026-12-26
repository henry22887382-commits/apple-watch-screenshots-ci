import Foundation
import HealthKit
import PhysioCore
import SwiftUI

/// Standalone watchOS state: pairing, HealthKit reads/sync, and motion recording.
@MainActor
final class WatchModel: ObservableObject {
    static let shared = WatchModel()

    @Published private(set) var pairingState: PairingStateMachine.State
    @Published private(set) var userCode: String?
    @Published private(set) var remainingSeconds: Int = 0
    @Published private(set) var pairingMessage: String = ""
    @Published private(set) var syncMessage: String = "尚未同步"
    @Published private(set) var pendingChunks: Int = 0
    @Published private(set) var lastStoredAt: Date?
    @Published private(set) var healthAuthorized = false
    @Published private(set) var heartRate: Int?
    @Published private(set) var heartRateTime: Date?
    @Published private(set) var stepsToday: Int?
    @Published private(set) var healthMessage = ""

    let pairedStore = UserDefaultsPairedStore()
    let pipeline: VitalsPipeline
    let recorder = MotionRecorder()
    private let machine: PairingStateMachine
    private let store = HKHealthStore()
    private var pollTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var codeShownOnce = false
    private var pairingGeneration = 0
    private var pairingRequestGeneration = 0

    private init() {
        machine = PairingStateMachine(store: pairedStore)
        pipeline = VitalsPipeline(pairedStore: pairedStore, onUnbound: { [weak self] in
            await self?.handleUnbound()
        })
        pairingState = machine.currentState
        recorder.setPairing(pairedStore.isPaired ? pairedStore.pairedAtSec : nil)
        recorder.onSegmentReady = { [weak self] in
            Task { await self?.sync(reason: "motion-segment") }
        }
    }

    var uploadConfigured: Bool { !AppConfig.baseURL.isEmpty }
    var isPaired: Bool { pairingState == .paired && pairedStore.isPaired }

    /// Background work runs only while paired. Called at every launch and after every sync.
    func updateBackgroundCollection() {
        if pairedStore.isPaired {
            pipeline.health.startObservers { [weak self] in
                await self?.sync(reason: "hk-observer")
            }
            WatchAppDelegate.scheduleRefresh()
        } else {
            pipeline.health.stopObservers()
        }
    }

    /// Asked only once paired, because nothing is read before that.
    func requestHealthAccess() async {
        guard pairedStore.isPaired else { return }
        guard HKHealthStore.isHealthDataAvailable() else {
            healthAuthorized = false
            healthMessage = "這支手錶無法讀取健康資料"
            return
        }
        do {
            try await pipeline.health.requestAuthorization()
            healthAuthorized = true
            healthMessage = ""
        } catch {
            healthAuthorized = false
            healthMessage = "請允許讀取心率和步數"
        }
    }

    // MARK: Live display (latest heart rate and today's steps)

    func refresh() async {
        refreshPairingState()
        let gen = pairingGeneration
        guard pairedStore.isPaired else {
            heartRate = nil
            heartRateTime = nil
            stepsToday = nil
            healthMessage = ""
            recorder.setPairing(nil)
            return
        }
        let pairedAtSec = pairedStore.pairedAtSec
        recorder.setPairing(pairedAtSec)
        guard HKHealthStore.isHealthDataAvailable() else {
            healthMessage = "這支手錶無法讀取健康資料"
            return
        }
        if !healthAuthorized {
            await requestHealthAccess()
            guard pairingGeneration == gen, pairedStore.isPaired, healthAuthorized else { return }
        }
        await loadLatestHeartRate(HealthKitVitalsSource.heartRateType, notBeforeSec: pairedAtSec, generation: gen)
        guard pairingGeneration == gen, pairedStore.isPaired else { return }
        await loadStepsToday(HealthKitVitalsSource.stepType, notBeforeSec: pairedAtSec, generation: gen)
    }

    private func loadLatestHeartRate(_ type: HKQuantityType, notBeforeSec: Int64?, generation: Int) async {
        let predicate = notBeforeSec.map {
            HKQuery.predicateForSamples(withStart: Date(timeIntervalSince1970: TimeInterval($0)), end: nil, options: .strictStartDate)
        }
        let descriptor = HKSampleQueryDescriptor(predicates: [.quantitySample(type: type, predicate: predicate)],
                                                 sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
                                                 limit: 1)
        guard let sample = try? await descriptor.result(for: store).first else { return }
        guard pairingGeneration == generation, pairedStore.isPaired else { return }
        let bpm = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        if let reading = VitalsReading.heartRate(epochSec: Int64(sample.endDate.timeIntervalSince1970), bpm: bpm, aux: "") {
            heartRate = Int(reading.value)
            heartRateTime = sample.endDate
        }
    }

    private func loadStepsToday(_ type: HKQuantityType, notBeforeSec: Int64?, generation: Int) async {
        let dayStart = TaipeiDay.start(of: Int64(Date().timeIntervalSince1970))
        let startSec = notBeforeSec.map { max(dayStart, $0) } ?? dayStart
        let start = Date(timeIntervalSince1970: TimeInterval(startSec))
        let predicate = HKQuery.predicateForSamples(withStart: start, end: Date())
        let descriptor = HKStatisticsQueryDescriptor(predicate: .quantitySample(type: type, predicate: predicate),
                                                     options: .cumulativeSum)
        guard let sum = try? await descriptor.result(for: store)?.sumQuantity() else { return }
        guard pairingGeneration == generation, pairedStore.isPaired else { return }
        stepsToday = Int(sum.doubleValue(for: .count()))
    }

    // MARK: Sync

    func sync(reason: String) async {
        let message = await pipeline.syncNow(reason: reason)
        syncMessage = message
        pendingChunks = await pipeline.pendingCount()
        lastStoredAt = await pipeline.lastStoredAt ?? lastStoredAt
        refreshPairingState()
        updateBackgroundCollection()
        recorder.setPairing(pairedStore.isPaired ? pairedStore.pairedAtSec : nil)
    }

    private func handleUnbound() async {
        pairingGeneration += 1
        pairingRequestGeneration += 1
        stopPairingTasks()
        machine.resetToUnpaired()
        pairingState = machine.currentState
        heartRate = nil
        heartRateTime = nil
        stepsToday = nil
        healthMessage = ""
        await recorder.stopAndWait(message: "配對已解除，紀錄已停止")
    }

    private func refreshPairingState() {
        let before = pairingState
        if machine.currentState == .paired && !pairedStore.isPaired {
            machine.resetToUnpaired()
        }
        machine.restoreFromStore()
        pairingState = machine.currentState
        if before != pairingState && (before == .paired || pairingState == .paired) {
            pairingGeneration += 1
        }
    }

    // MARK: Pairing

    func requestPairingCode(discardingCurrent: Bool = false) {
        guard uploadConfigured else {
            pairingMessage = "未設定伺服器網址，無法配對（錯誤 A01）"
            return
        }
        if discardingCurrent { _ = machine.discardCurrentCode() }
        let renewed = codeShownOnce
        pairingRequestGeneration += 1
        let gen = pairingRequestGeneration
        stopPairingTasks()
        guard machine.beginRequest() else { pairingState = machine.currentState; return }
        pairingState = machine.currentState
        pairingMessage = PairingMessages.requesting
        guard let device = AppConfig.deviceIdentity() else {
            machine.resetToUnpaired()
            pairingState = machine.currentState
            pairingMessage = PairingMessages.e02
            return
        }
        let client = PairingClient(baseURL: AppConfig.baseURL, transport: URLSessionTransport())
        Task {
            do {
                let r = try await client.start(device: device)
                guard pairingRequestGeneration == gen else { return }
                guard machine.onStartSucceeded(deviceCode: r.deviceCode, userCode: r.userCode,
                                               expiresInSeconds: r.expiresInSeconds,
                                               pollIntervalSeconds: r.pollIntervalSeconds) else {
                    machine.resetToUnpaired()
                    pairingMessage = PairingMessages.e02
                    updatePairingUI()
                    return
                }
                codeShownOnce = true
                pairingMessage = renewed ? (discardingCurrent ? PairingMessages.e06 : PairingMessages.e04)
                    : PairingMessages.waiting
                updatePairingUI()
                startCountdown()
                schedulePoll(client: client, after: r.pollIntervalSeconds, generation: gen, deviceCode: r.deviceCode)
            } catch PairingError.server(let code, _) {
                guard pairingRequestGeneration == gen else { return }
                machine.resetToUnpaired()
                pairingMessage = PairingMessages.startFailed(httpStatus: code)
                updatePairingUI()
            } catch {
                guard pairingRequestGeneration == gen else { return }
                machine.resetToUnpaired()
                pairingMessage = PairingMessages.startFailed(httpStatus: nil)
                updatePairingUI()
            }
        }
    }

    private func schedulePoll(client: PairingClient, after seconds: Int, generation: Int, deviceCode: String) {
        pollTask?.cancel()
        pollTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(seconds, 1)) * 1_000_000_000)
            guard !Task.isCancelled, pairingRequestGeneration == generation else { return }
            await pollOnce(client: client, generation: generation, deviceCode: deviceCode)
        }
    }

    private func pollOnce(client: PairingClient, generation: Int, deviceCode: String) async {
        guard pairingRequestGeneration == generation else { return }
        guard machine.refreshExpiration() == .waiting, machine.deviceCode == deviceCode else {
            if pairingRequestGeneration == generation { requestPairingCode() }
            return
        }
        do {
            let status = try await client.poll(deviceCode: deviceCode)
            guard pairingRequestGeneration == generation, machine.deviceCode == deviceCode else { return }
            switch status {
            case .paired:
                if machine.onPollPaired() {
                    pairingGeneration += 1
                    pairingRequestGeneration += 1
                    stopPairingTasks()
                    pairingMessage = ""
                    updatePairingUI()
                    recorder.setPairing(pairedStore.pairedAtSec)
                    await requestHealthAccess()
                    await sync(reason: "paired")
                    await refresh()
                }
            case .pending:
                if machine.onPollPending() {
                    schedulePoll(client: client, after: machine.pollIntervalSeconds, generation: generation, deviceCode: deviceCode)
                } else {
                    requestPairingCode()
                }
            case .expired:
                _ = machine.onPollExpired()
                requestPairingCode()
            }
        } catch {
            guard pairingRequestGeneration == generation, machine.deviceCode == deviceCode else { return }
            var status: Int?
            if case PairingError.server(let code, _) = error { status = code }
            pairingMessage = PairingMessages.pollFailed(httpStatus: status)
            if machine.currentState == .waiting {
                schedulePoll(client: client, after: max(machine.pollIntervalSeconds, 5), generation: generation, deviceCode: deviceCode)
            }
        }
    }

    private func startCountdown() {
        countdownTask?.cancel()
        countdownTask = Task {
            while !Task.isCancelled {
                updatePairingUI()
                if machine.currentState != .waiting {
                    if pairingState == .unpaired { requestPairingCode() }
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func updatePairingUI() {
        pairingState = machine.currentState
        userCode = machine.userCode.map(PairingMessages.formatUserCode)
        remainingSeconds = Int(machine.remainingMillis / 1000)
    }

    private func stopPairingTasks() {
        pollTask?.cancel()
        countdownTask?.cancel()
    }
}

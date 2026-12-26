import Foundation
import PhysioCore
import SwiftUI

/// UI state for the phone: pairing, participant label, sync status.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var pairingState: PairingStateMachine.State
    @Published private(set) var userCode: String?
    @Published private(set) var remainingSeconds: Int = 0
    @Published private(set) var pairingMessage: String = ""
    @Published private(set) var syncMessage: String = "尚未同步"
    @Published private(set) var pendingChunks: Int = 0
    @Published private(set) var lastStoredAt: Date?
    @Published private(set) var healthAuthorized = false
    @Published var participantLabel: String?

    let pairedStore = UserDefaultsPairedStore()
    let pipeline: VitalsPipeline
    private let machine: PairingStateMachine
    private var pollTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var codeShownOnce = false
    private let labelKey = "participant.label"

    private init() {
        machine = PairingStateMachine(store: pairedStore)
        pipeline = VitalsPipeline(pairedStore: pairedStore)
        pairingState = machine.currentState
        participantLabel = UserDefaults.standard.string(forKey: labelKey)
    }

    var uploadConfigured: Bool { !AppConfig.baseURL.isEmpty }

    /// Background work runs only while paired. Called at every launch (HealthKit observers must be set up
    /// again each time, including background launches) and after every sync.
    func updateBackgroundCollection() {
        if pairedStore.isPaired {
            pipeline.health.startObservers { [weak self] in
                await self?.sync(reason: "hk-observer")
            }
            AppDelegate.scheduleRefresh()
        } else {
            pipeline.health.stopObservers()
            AppDelegate.cancelRefresh()
        }
    }

    /// Asked only once paired, because nothing is read before that.
    func requestHealthAccess() async {
        guard pairedStore.isPaired else { return }
        do {
            try await pipeline.health.requestAuthorization()
            healthAuthorized = true
        } catch {
            healthAuthorized = false
        }
    }

    // MARK: Participant label (local only, never uploaded)

    /// Returns false when the text is not P####.
    func setParticipantLabel(_ raw: String) -> Bool {
        guard let label = ParticipantLabel.normalize(raw) else { return false }
        participantLabel = label
        UserDefaults.standard.set(label, forKey: labelKey)
        pushToWatch()
        return true
    }

    func clearParticipantLabel() {
        participantLabel = nil
        UserDefaults.standard.removeObject(forKey: labelKey)
        pushToWatch()
    }

    // MARK: Sync

    func sync(reason: String) async {
        let message = await pipeline.syncNow(reason: reason)
        syncMessage = message
        pendingChunks = await pipeline.pendingCount()
        lastStoredAt = await pipeline.lastStoredAt ?? lastStoredAt
        refreshPairingState()
        updateBackgroundCollection()
        pushToWatch()
    }

    private func refreshPairingState() {
        // The upload loop may have cleared the paired flag after a 404 device_identity_not_bound.
        if machine.currentState == .paired && !pairedStore.isPaired {
            machine.resetToUnpaired()
        }
        machine.restoreFromStore()
        pairingState = machine.currentState
    }

    func pushToWatch() {
        WatchLink.shared.send(CompanionStatus(paired: pairedStore.isPaired, participantLabel: participantLabel,
                                              pendingChunks: pendingChunks, lastStoredAt: lastStoredAt,
                                              lastMessage: syncMessage, pairedAtSec: pairedStore.pairedAtSec))
    }

    // MARK: Pairing (same flow and messages as the Wear OS app)

    func requestPairingCode(discardingCurrent: Bool = false) {
        guard uploadConfigured else {
            pairingMessage = "未設定伺服器網址，無法配對（錯誤 A01）"
            return
        }
        if discardingCurrent { _ = machine.discardCurrentCode() }
        let renewed = codeShownOnce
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
                schedulePoll(client: client, after: r.pollIntervalSeconds)
            } catch PairingError.server(let code, _) {
                machine.resetToUnpaired()
                pairingMessage = PairingMessages.startFailed(httpStatus: code)
                updatePairingUI()
            } catch {
                machine.resetToUnpaired()
                pairingMessage = PairingMessages.startFailed(httpStatus: nil)
                updatePairingUI()
            }
        }
    }

    private func schedulePoll(client: PairingClient, after seconds: Int) {
        pollTask?.cancel()
        pollTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(seconds, 1)) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await pollOnce(client: client)
        }
    }

    private func pollOnce(client: PairingClient) async {
        guard machine.refreshExpiration() == .waiting, let code = machine.deviceCode else {
            requestPairingCode()
            return
        }
        do {
            switch try await client.poll(deviceCode: code) {
            case .paired:
                if machine.onPollPaired() {
                    stopPairingTasks()
                    pairingMessage = ""
                    updatePairingUI()
                    pushToWatch()
                    await requestHealthAccess()
                    await sync(reason: "paired")
                }
            case .pending:
                if machine.onPollPending() {
                    schedulePoll(client: client, after: machine.pollIntervalSeconds)
                } else {
                    requestPairingCode()
                }
            case .expired:
                _ = machine.onPollExpired()
                requestPairingCode()
            }
        } catch {
            var status: Int?
            if case PairingError.server(let code, _) = error { status = code }
            pairingMessage = PairingMessages.pollFailed(httpStatus: status)
            if machine.currentState == .waiting {
                schedulePoll(client: client, after: max(machine.pollIntervalSeconds, 5))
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

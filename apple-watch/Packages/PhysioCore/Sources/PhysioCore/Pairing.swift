import Foundation

/// Persisted "this device is paired" flag. Pairing codes are deliberately never persisted.
public protocol PairedStore: AnyObject {
    var isPaired: Bool { get set }
}

public final class UserDefaultsPairedStore: PairedStore {
    private let defaults: UserDefaults
    private let key = "device_pairing.paired"
    private let pairedAtKey = "device_pairing.pairedAtSec"
    private let nowSec: () -> Int64

    public init(defaults: UserDefaults = .standard,
                nowSec: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.defaults = defaults
        self.nowSec = nowSec
    }

    /// An unreadable flag (for example before the first unlock) reads as false: treated as not paired.
    public var isPaired: Bool {
        get { defaults.bool(forKey: key) }
        set {
            if newValue && !isPaired { defaults.set(nowSec(), forKey: pairedAtKey) }
            if !newValue { defaults.removeObject(forKey: pairedAtKey) }
            defaults.set(newValue, forKey: key)
        }
    }

    /// When this pairing completed. nil when not paired, or when paired by a build that did not record it.
    public var pairedAtSec: Int64? {
        isPaired ? defaults.object(forKey: pairedAtKey) as? Int64 : nil
    }
}

/// Device-code pairing state. Port of the Wear OS `PairingStateMachine`.
public final class PairingStateMachine {
    public enum State: Equatable { case unpaired, requesting, waiting, paired }

    private let now: () -> Int64
    private let store: PairedStore
    private var state: State
    public private(set) var deviceCode: String?
    public private(set) var userCode: String?
    private var deadlineMillis: Int64 = 0
    public private(set) var pollIntervalSeconds: Int = 0

    public init(store: PairedStore, now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.store = store
        self.now = now
        self.state = store.isPaired ? .paired : .unpaired
    }

    public var currentState: State { refreshExpiration() }

    /// Expired codes are discarded so the caller can request a fresh one.
    @discardableResult
    public func refreshExpiration() -> State {
        if state == .waiting && now() >= deadlineMillis {
            clearCodes()
            state = .unpaired
        }
        return state
    }

    public func beginRequest() -> Bool {
        guard refreshExpiration() == .unpaired else { return false }
        state = .requesting
        return true
    }

    public func onStartSucceeded(deviceCode: String, userCode: String, expiresInSeconds: Int64,
                                 pollIntervalSeconds: Int) -> Bool {
        guard state == .requesting, !deviceCode.isBlank, !userCode.isBlank,
              expiresInSeconds > 0, pollIntervalSeconds > 0 else { return false }
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.deadlineMillis = now() + expiresInSeconds * 1000
        self.pollIntervalSeconds = pollIntervalSeconds
        state = .waiting
        return true
    }

    public func onPollPending() -> Bool { refreshExpiration() == .waiting }

    public func onPollPaired() -> Bool {
        guard refreshExpiration() == .waiting else { return false }
        store.isPaired = true
        clearCodes()
        state = .paired
        return true
    }

    public func onPollExpired() -> Bool {
        guard state == .waiting else { return false }
        clearCodes()
        state = .unpaired
        return true
    }

    public func discardCurrentCode() -> Bool {
        guard state == .waiting else { return false }
        clearCodes()
        state = .unpaired
        return true
    }

    /// Start failed, or the server said the device is no longer bound.
    public func resetToUnpaired() {
        store.isPaired = false
        clearCodes()
        state = .unpaired
    }

    /// The paired flag could not be read at launch but can be now.
    public func restoreFromStore() {
        if state == .unpaired && store.isPaired { state = .paired }
    }

    public var remainingMillis: Int64 {
        refreshExpiration() == .waiting ? max(0, deadlineMillis - now()) : 0
    }

    private func clearCodes() {
        deviceCode = nil
        userCode = nil
        deadlineMillis = 0
        pollIntervalSeconds = 0
    }
}

public enum PairingError: Error, Equatable {
    case server(statusCode: Int, body: String)
    case badResponse(String)
}

/// Client for the device-code pairing endpoints used by the Wear OS app
/// (`/api/v1/device-pairing/start` and `/poll`). Request and response fields are copied from
/// the Wear OS `PairingHttpClient`.
public struct PairingClient: Sendable {
    public struct StartResponse: Equatable, Sendable {
        public let deviceCode: String
        public let userCode: String
        public let expiresInSeconds: Int64
        public let pollIntervalSeconds: Int
    }

    public enum PollStatus: Equatable, Sendable { case pending, paired, expired }

    public let baseURL: String
    public let transport: HTTPTransport

    public init(baseURL: String, transport: HTTPTransport) {
        self.baseURL = baseURL
        self.transport = transport
    }

    public static func startBody(device: DeviceIdentity) -> [String: Any] {
        [
            "identifiers": [["namespace": device.namespace, "value": device.value, "platform": device.platform]],
            "manufacturer": "Apple",
            "model": device.model,
        ]
    }

    public func start(device: DeviceIdentity) async throws -> StartResponse {
        let r = try await post(DeviceIngestContract.pairingStartPath, Self.startBody(device: device))
        let deviceCode = r["deviceCode"] as? String ?? ""
        let userCode = r["userCode"] as? String ?? ""
        let expires = (r["expiresInSeconds"] as? NSNumber)?.int64Value ?? 0
        let interval = (r["pollIntervalSeconds"] as? NSNumber)?.intValue ?? 0
        guard !deviceCode.isBlank, !userCode.isBlank, expires > 0, interval > 0 else {
            throw PairingError.badResponse("Pairing start response is missing required fields")
        }
        return StartResponse(deviceCode: deviceCode, userCode: userCode, expiresInSeconds: expires,
                             pollIntervalSeconds: interval)
    }

    public func poll(deviceCode: String) async throws -> PollStatus {
        let r: [String: Any]
        do {
            r = try await post(DeviceIngestContract.pairingPollPath, ["deviceCode": deviceCode])
        } catch PairingError.server(let code, _) where code == 404 {
            return .expired
        }
        switch r["status"] as? String {
        case "paired": return .paired
        case "pending": return .pending
        case "expired": return .expired
        default: throw PairingError.badResponse("Pairing poll response has an unknown status")
        }
    }

    private func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: try ServerURL.make(base: baseURL, path: path))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let result = try await transport.send(request)
        guard result.statusCode == 200 else {
            throw PairingError.server(statusCode: result.statusCode,
                                      body: String(decoding: result.body, as: UTF8.self))
        }
        guard let object = try? JSONSerialization.jsonObject(with: result.body) as? [String: Any] else {
            throw PairingError.badResponse("Pairing response is not valid JSON")
        }
        return object
    }
}

/// Plain-language pairing messages and codes; same codes and wording as the Wear OS app (UI_ERROR_CODES.md).
public enum PairingMessages {
    public static let e01 = "連不上伺服器。請確認手機有連網，再按下方按鈕重試。（錯誤 E01）"
    public static let e02 = "伺服器暫時有問題。請稍等一下，再按下方按鈕重試。（錯誤 E02）"
    public static let e03 = "連線暫時中斷，手機會自動再試，不需要重新輸入。（錯誤 E03）"
    public static let e04 = "配對碼過期了，已換成新的。請用新的配對碼。（錯誤 E04）"
    public static let e05 = "試太多次了，請等一分鐘，再按下方按鈕。（錯誤 E05）"
    public static let e06 = "舊的配對碼已作廢，這是新的配對碼。（錯誤 E06）"
    public static let waiting = "等待工作人員完成配對"
    public static let requesting = "正在取得配對碼…"

    /// httpStatus is nil when there was no HTTP response at all.
    public static func startFailed(httpStatus: Int?) -> String {
        guard let s = httpStatus else { return e01 }
        if s == 429 { return e05 }
        return s >= 400 ? e02 : e01
    }

    public static func pollFailed(httpStatus: Int?) -> String {
        httpStatus == 429 ? e05 : e03
    }

    /// "ab12cd34" or "AB12-CD34" -> "AB12-CD34".
    public static func formatUserCode(_ raw: String) -> String {
        let clean = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard clean.count == 8 else { return clean }
        return "\(clean.prefix(4))-\(clean.suffix(4))"
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

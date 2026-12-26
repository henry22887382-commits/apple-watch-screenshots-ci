import Foundation

/// Keeps locally held heart rate and steps tied to one pairing.
/// Data left from an earlier pairing (or collected by an older build before pairing) must never be
/// uploaded under a new one, so it is cleared before the first read of each new pairing.
public final class CollectionState {
    private let spool: VitalsSpool
    private let store: PendingUploadStore
    private let motionStore: PendingUploadStore?
    private let defaults: UserDefaults
    private let resetCursors: () -> Void
    private let key = "collection.pairedAtSec"

    /// - resetCursors: forgets how far HealthKit has been read.
    public init(spool: VitalsSpool, store: PendingUploadStore, motionStore: PendingUploadStore? = nil,
                defaults: UserDefaults = .standard,
                resetCursors: @escaping () -> Void) {
        self.spool = spool
        self.store = store
        self.motionStore = motionStore
        self.defaults = defaults
        self.resetCursors = resetCursors
    }

    /// Call while paired, before reading. Clears local data once per pairing; if clearing fails, it throws
    /// and is tried again next time. `nil` means paired by an older build: its queue is kept.
    @discardableResult
    public func prepare(pairedAtSec: Int64?) throws -> Bool {
        guard let pairedAtSec, defaults.object(forKey: key) as? Int64 != pairedAtSec else { return false }
        try clear()
        defaults.set(pairedAtSec, forKey: key)
        return true
    }

    /// Call only when the server says the device is no longer bound. A missing paired flag alone is not
    /// enough: it can be unreadable in the background.
    public func clear() throws {
        try spool.replace(with: [])
        try store.removeAll()
        try motionStore?.removeAll()
        resetCursors()
    }
}

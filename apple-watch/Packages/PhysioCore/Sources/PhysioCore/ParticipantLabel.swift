import Foundation

/// The study participant number (P####) that staff type on the phone after pairing.
///
/// It is shown on the phone and the watch so staff can check that the right watch is on the right
/// person. It is stored on the device only. It is never sent to the server: the server links the
/// device to the participant through the staff-side pairing step, and the ingest contract rejects
/// participant fields.
public enum ParticipantLabel {
    /// Accepts "P0012", "p0012", " P0012 " and returns "P0012"; anything else returns nil.
    public static func normalize(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard text.count == 5, text.first == "P" else { return nil }
        let digits = text.dropFirst()
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return text
    }
}

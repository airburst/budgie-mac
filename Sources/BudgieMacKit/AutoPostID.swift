import CryptoKit
import Foundation

/// S-072: the computed id of an auto-posted transaction (SPEC 8.9). Two
/// devices that post the same occurrence of a schedule create the same row,
/// so sync merges them into one.
public enum AutoPostID {
    /// Which transaction of an occurrence: the one on the schedule's account,
    /// or the other half of a scheduled transfer.
    public enum Leg: String, Sendable { case account, transfer }

    /// The exact text that is hashed; nil when an input is refused.
    public static func input(schedulePublicId: String, dueDate: String, leg: String) -> String? {
        guard HLC.isDeviceID(schedulePublicId), Leg(rawValue: leg) != nil,
              dueDate.utf8.count == 10, let date = Day.parse(dueDate), Day.string(date) == dueDate else { return nil }
        return "budgie:auto-post:v1:\(schedulePublicId):\(dueDate):\(leg)"
    }

    /// SHA-256 of the input, its first 16 bytes, as a version 8 UUID with the RFC 9562 variant.
    public static func id(schedulePublicId: String, dueDate: String, leg: String) -> UUID? {
        guard let input = input(schedulePublicId: schedulePublicId, dueDate: dueDate, leg: leg) else { return nil }
        var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The id of one leg of a schedule's occurrence due on `due`.
    public static func id(for schedule: ScheduledTransaction, due: Date, leg: Leg) -> UUID? {
        id(schedulePublicId: schedule.uuid.uuidString.lowercased(), dueDate: Day.string(due), leg: leg.rawValue)
    }
}

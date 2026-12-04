import Foundation

/// S-069: the hybrid logical clock that orders versions of a row (SPEC 7).
/// `<wall:15 digits>:<counter:5 digits>:<device id>`; fixed widths make plain
/// string order equal the order of (wall, counter, device id).
public struct HLC: Hashable, Comparable, Sendable, CustomStringConvertible {
    public static let maxCounter = 99_999
    public static let maxWall: Int64 = 999_999_999_999_999
    /// The server refuses a clock more than 5 minutes ahead of its own (SPEC 7.4).
    public static let driftLimitMs: Int64 = 300_000

    /// Milliseconds since the Unix epoch, UTC.
    public let wall: Int64
    public let counter: Int
    /// The stamping device's id, a lowercase UUID.
    public let deviceID: String

    public init?(wall: Int64, counter: Int, deviceID: String) {
        guard (0...Self.maxWall).contains(wall), (0...Self.maxCounter).contains(counter), Self.isDeviceID(deviceID) else { return nil }
        self.wall = wall
        self.counter = counter
        self.deviceID = deviceID
    }

    /// Parses an HLC; nil for anything that doesn't match SPEC 7.1 exactly.
    public init?(_ text: String) {
        let bytes = Array(text.utf8)
        guard bytes.count == 58, bytes[15] == UInt8(ascii: ":"), bytes[21] == UInt8(ascii: ":"),
              bytes[0..<15].allSatisfy(Self.isDigit), bytes[16..<21].allSatisfy(Self.isDigit),
              let wall = Int64(String(decoding: bytes[0..<15], as: UTF8.self)),
              let counter = Int(String(decoding: bytes[16..<21], as: UTF8.self)) else { return nil }
        self.init(wall: wall, counter: counter, deviceID: String(decoding: bytes[22...], as: UTF8.self))
    }

    public var text: String {
        let wallText = String(wall), counterText = String(counter)
        return String(repeating: "0", count: 15 - wallText.count) + wallText + ":"
            + String(repeating: "0", count: 5 - counterText.count) + counterText + ":" + deviceID
    }

    public var description: String { text }

    public static func < (a: HLC, b: HLC) -> Bool { a.text < b.text }

    /// True when `a` is newer than `b`. A missing clock is older than any clock (SPEC 7.2).
    public static func isNewer(_ a: String?, than b: String?) -> Bool {
        guard let a else { return false }
        guard let b else { return true }
        return a > b
    }

    /// The seal rule (SPEC 7.3): the larger of (edit, 0, D) and the increment of
    /// the current clock, so the result is always newer than `current`.
    /// nil when `current` or the device id is not a valid HLC part.
    public static func seal(current: String?, deviceID: String, editMs: Int64) -> HLC? {
        guard let fromEdit = HLC(wall: editMs, counter: 0, deviceID: deviceID) else { return nil }
        guard let current else { return fromEdit }
        guard let h = HLC(current) else { return nil }
        let increment = h.counter == maxCounter
            ? HLC(wall: h.wall + 1, counter: 0, deviceID: deviceID)
            : HLC(wall: h.wall, counter: h.counter + 1, deviceID: deviceID)
        guard let increment else { return nil }
        return max(fromEdit, increment)
    }

    /// The server's drift check (SPEC 7.4): more than 5 minutes ahead of its clock.
    public func isTooFarAhead(ofServerMs serverNowMs: Int64) -> Bool {
        wall > serverNowMs + Self.driftLimitMs
    }

    /// The wall time as a date (a remote delete with no `deletedAt` uses it, SPEC 5.5).
    public var wallDate: Date { Date(timeIntervalSince1970: Double(wall) / 1000) }

    public static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// A canonical lowercase UUID (SPEC 3.1).
    public static func isDeviceID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                if byte != UInt8(ascii: "-") { return false }
            } else if !(isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)) {
                return false
            }
        }
        return true
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
}

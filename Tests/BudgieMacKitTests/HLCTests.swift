import Foundation
import Testing
@testable import BudgieMacKit

/// S-069: the hybrid logical clock (SPEC 7).
@Suite("S-069: HLC")
struct HLCTests {
    static let a = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
    static let b = "9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50"
    /// 2026-11-22 10:15:30 UTC.
    static let edit: Int64 = 1_795_342_530_000

    @Test("Encodes and parses SPEC 7.1's format")
    func format() throws {
        let hlc = try #require(HLC(wall: Self.edit, counter: 7, deviceID: Self.a))
        #expect(hlc.text == "001795342530000:00007:\(Self.a)")
        #expect(hlc.text.count == 58)
        #expect(HLC(hlc.text) == hlc)
        #expect(HLC(wall: 0, counter: 0, deviceID: Self.a)?.text == "000000000000000:00000:\(Self.a)")
        #expect(HLC(wall: HLC.maxWall, counter: HLC.maxCounter, deviceID: Self.a) != nil)
    }

    @Test("Refuses anything that isn't exactly SPEC 7.1", arguments: [
        "", "001795342530000:00000", "1795342530000:00000:\(a)", "001795342530000:0000:\(a)",
        "001795342530000-00000:\(a)", "00179534253000x:00000:\(a)", "001795342530000:00000:\(a.uppercased())",
        "001795342530000:00000:\(a)0", "001795342530000:00000:3c9a1e52_7d4b_4f0e_9b6a_2e8d5c1f0a47",
        " 01795342530000:00000:\(a)", "-01795342530000:00000:\(a)",
    ])
    func refusesBadText(_ text: String) {
        #expect(HLC(text) == nil)
    }

    @Test("Refuses out-of-range parts")
    func ranges() {
        #expect(HLC(wall: -1, counter: 0, deviceID: Self.a) == nil)
        #expect(HLC(wall: HLC.maxWall + 1, counter: 0, deviceID: Self.a) == nil)
        #expect(HLC(wall: 0, counter: 100_000, deviceID: Self.a) == nil)
        #expect(HLC(wall: 0, counter: -1, deviceID: Self.a) == nil)
        #expect(HLC(wall: 0, counter: 0, deviceID: "not-a-device") == nil)
    }

    @Test("Compares as strings, which is (wall, counter, device); no clock is older than any")
    func compare() throws {
        let early = try #require(HLC("001795342530000:00001:\(Self.b)"))
        let sameWallMoreCount = try #require(HLC("001795342530000:00002:\(Self.a)"))
        let later = try #require(HLC("001795342530001:00000:\(Self.a)"))
        let tieOnDevice = try #require(HLC("001795342530000:00001:\(Self.a)"))
        #expect(early < sameWallMoreCount && sameWallMoreCount < later)
        #expect(tieOnDevice < early)
        #expect(HLC.isNewer(early.text, than: nil))
        #expect(!HLC.isNewer(nil, than: early.text))
        #expect(!HLC.isNewer(nil, than: nil))
        #expect(!HLC.isNewer(early.text, than: early.text))
        #expect(HLC.isNewer(later.text, than: early.text))
    }

    @Test("The seal rule gives SPEC 7.3's examples", arguments: [
        (nil, edit, "001795342530000:00000:\(a)"),
        ("001795342530000:00000:\(a)", edit, "001795342530000:00001:\(a)"),
        ("001795342800000:00003:\(b)", 1_795_342_560_000, "001795342800000:00004:\(a)"),
        ("001795342500000:00002:\(b)", 1_795_342_800_000, "001795342800000:00000:\(a)"),
        ("001795342530000:99999:\(a)", edit, "001795342530001:00000:\(a)"),
    ] as [(String?, Int64, String)])
    func seal(current: String?, editMs: Int64, expected: String) {
        let sealed = HLC.seal(current: current, deviceID: Self.a, editMs: editMs)
        #expect(sealed?.text == expected)
        if let current { #expect(HLC.isNewer(sealed?.text, than: current)) }
    }

    @Test("Sealing refuses a broken current clock or device id")
    func sealRefuses() {
        #expect(HLC.seal(current: "garbage", deviceID: Self.a, editMs: Self.edit) == nil)
        #expect(HLC.seal(current: nil, deviceID: "ABC", editMs: Self.edit) == nil)
    }

    @Test("The drift limit is 5 minutes ahead of the server (SPEC 7.4)")
    func drift() throws {
        let server: Int64 = 1_795_343_400_000
        #expect(try #require(HLC(wall: server + 300_000, counter: 0, deviceID: Self.a)).isTooFarAhead(ofServerMs: server) == false)
        #expect(try #require(HLC(wall: server + 300_001, counter: 0, deviceID: Self.a)).isTooFarAhead(ofServerMs: server))
        #expect(try #require(HLC(wall: server - 86_400_000, counter: 0, deviceID: Self.a)).isTooFarAhead(ofServerMs: server) == false)
    }

    @Test("A row seals from the time its edit was noticed, else from the clock, and only when unsealed")
    func sealRow() throws {
        let row = Payee(name: "Coop")
        row.syncDirty = true
        row.syncUnsealed = true
        row.syncEditedAt = Date(timeIntervalSince1970: 1_795_342_530.25)
        #expect(SyncMarks.seal(row, deviceID: Self.a, nowMs: 1_795_343_400_000)?.text == "001795342530250:00000:\(Self.a)")
        #expect(!row.syncUnsealed && row.syncDirty)
        // Already sealed: nothing to do; the clock stays.
        #expect(SyncMarks.seal(row, deviceID: Self.a, nowMs: 1_795_343_400_000) == nil)
        #expect(row.syncHLC == "001795342530250:00000:\(Self.a)")
        // Edited again in the same moment: the counter moves on.
        row.syncUnsealed = true
        #expect(SyncMarks.seal(row, deviceID: Self.a, nowMs: 1_795_343_400_000)?.text == "001795342530250:00001:\(Self.a)")
        // No edit time recorded: the clock.
        let other = Payee(name: "Bakery")
        other.syncUnsealed = true
        #expect(SyncMarks.seal(other, deviceID: Self.a, nowMs: 1_795_343_400_000)?.text == "001795343400000:00000:\(Self.a)")
    }
}

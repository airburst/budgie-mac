import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-077: removing a device, signing this Mac out, and the device code's expiry.
@MainActor
@Suite("S-077: devices", .serialized)
struct SyncDevicesTests {
    typealias Device = SyncEngineTests.Device
    private let keychain = SyncKeychain(service: "net.fairhursts.budgiemac.sync.tests.devices")
    static let phone = "9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50"

    private func connected() throws -> Device {
        let a = try Device(SyncEngineTests.macA, server: FakeSyncServer())
        a.state.consentAt = SyncEngineTests.now
        a.state.deviceName = "Mark's Mac"
        a.state.errorState = SyncStatusState.offline.rawValue
        a.state.lastSyncedAt = SyncEngineTests.now
        try a.context.save()
        try? keychain.delete()
        try keychain.save(DeviceToken("token-1"))
        return a
    }

    @Test("Removing another device revokes only it; this Mac stays connected")
    func removesOther() async throws {
        let a = try connected()
        var revoked: [String] = []
        let signedOut = try await SyncDevices.remove(Self.phone, in: a.context, tracker: a.tracker, keychain: keychain) { id throws(SyncServerError) in
            revoked.append(id)
        }
        #expect(!signedOut && revoked == [Self.phone])
        #expect(a.state.deviceID == SyncEngineTests.macA && a.state.enabled && a.state.cursor != nil)
        #expect(try keychain.load() == DeviceToken("token-1"))
    }

    @Test("Removing this Mac signs it out: revoked, then the token, device and cursor forgotten; the budget stays")
    func removesThisMac() async throws {
        let a = try connected()
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        var revoked: [String] = []
        let signedOut = try await SyncDevices.remove(SyncEngineTests.macA.uppercased(), in: a.context, tracker: a.tracker,
                                                     keychain: keychain) { id throws(SyncServerError) in revoked.append(id) }
        #expect(signedOut && revoked == [SyncEngineTests.macA])
        let state = a.state
        #expect(!state.enabled && state.deviceID == nil && state.cursor == nil && state.lastSyncedAt == nil && state.errorState == nil)
        #expect(state.consentAt != nil)
        #expect(try keychain.load() == nil)
        #expect(try a.all(Payee.self).map(\.name) == ["Coop"])
        #expect(SyncStatus.read(in: a.context).state == .off)
        // No longer tracked.
        a.context.insert(Payee(name: "Tesco"))
        try a.context.save()
        #expect(try a.all(Payee.self).first { $0.name == "Tesco" }?.syncDirty == false)
    }

    @Test("Signing out: already revoked still signs out; offline changes nothing unless forced")
    func signOutFailures() async throws {
        let a = try connected()
        await #expect(throws: SyncServerError.offline("no route")) {
            try await SyncDevices.signOut(in: a.context, tracker: a.tracker, keychain: keychain) { _ throws(SyncServerError) in
                throw .offline("no route")
            }
        }
        let kept = try keychain.load()
        #expect(a.state.deviceID == SyncEngineTests.macA && a.state.enabled && kept != nil)
        let forced = try await SyncDevices.signOut(in: a.context, tracker: a.tracker, keychain: keychain, force: true) { _ throws(SyncServerError) in
            throw .offline("no route")
        }
        let gone = try keychain.load()
        #expect(!forced && a.state.deviceID == nil && gone == nil)

        let b = try connected()
        let revoked = try await SyncDevices.signOut(in: b.context, tracker: b.tracker, keychain: keychain) { _ throws(SyncServerError) in
            throw .server(status: 401, code: "revoked", retryAfter: nil)
        }
        #expect(revoked && b.state.deviceID == nil)
    }

    @Test("The device code says when it expires; the errors are in the app's words")
    func wording() {
        let now = Date(timeIntervalSince1970: 1_795_343_400)
        let utc = TimeZone(identifier: "UTC")!
        let text = SyncDevices.expiry(now.addingTimeInterval(SyncDevices.codeLifetime), now: now, timeZone: utc)
        #expect(text.hasPrefix("Expires at ") && text.hasSuffix(", in about 10 minutes. It works once."))
        #expect(SyncDevices.expiry(now.addingTimeInterval(50), now: now, timeZone: utc).contains("in about 1 minute."))
        #expect(SyncDevices.expiry(now, now: now, timeZone: utc).hasSuffix("Make a new code."))
        #expect(SyncDevices.message(for: .server(status: 404, code: "not_found", retryAfter: nil)) == "That device was already removed.")
        #expect(SyncDevices.message(for: .server(status: 429, code: "rate_limited", retryAfter: 120)) == "Too many attempts. Try again in 2 minutes.")
    }
}

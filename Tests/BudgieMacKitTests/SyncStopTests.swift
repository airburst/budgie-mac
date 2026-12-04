import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-078: Stop Syncing, Sign Out and Delete Cloud Data (SPEC 11.4).
@MainActor
@Suite("S-078: stop syncing, sign out, delete cloud data", .serialized)
struct SyncStopTests {
    typealias Device = SyncEngineTests.Device
    private let keychain = SyncKeychain(service: "net.fairhursts.budgiemac.sync.tests.stop")

    private func controller(_ device: Device) -> SyncController {
        device.state.consentAt = SyncEngineTests.now
        return SyncController(context: device.context, tracker: device.tracker, now: { device.now }) { device.engine }
    }

    @Test("Stop Syncing keeps the data, token and cursor; changes made meanwhile go when it's turned back on, with no code")
    func stopAndResume() async throws {
        let server = FakeSyncServer()
        let a = try Device(SyncEngineTests.macA, server: server)
        let controller = controller(a)
        try? keychain.delete()
        try keychain.save(DeviceToken("token-1"))
        #expect(await controller.syncNow().state == .synced)
        let cursor = a.state.cursor
        try SyncStop.setStopped(true, in: a.context, tracker: a.tracker)
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        let before = server.requests.count
        let stopped = await controller.syncNow()
        #expect(stopped.state == .stopped && stopped.pendingCount == 1 && stopped.indicator == nil)
        #expect(server.requests.count == before && a.state.cursor == cursor && a.state.deviceID != nil)
        #expect(try keychain.load() == DeviceToken("token-1"))

        try SyncStop.setStopped(false, in: a.context, tracker: a.tracker)
        #expect(await controller.syncNow().state == .synced)
        #expect(server.stored("payees").map(\.publicId) == (try a.all(Payee.self).map(\.uuid)))
    }

    @Test("Sign Out removes this device on the server and forgets the token and cursor; local data stays")
    func signOut() async throws {
        let a = try Device(SyncEngineTests.macA, server: FakeSyncServer())
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        try? keychain.delete()
        try keychain.save(DeviceToken("token-1"))
        var revoked: [String] = []
        let done = try await SyncDevices.signOut(in: a.context, tracker: a.tracker, keychain: keychain) { id throws(SyncServerError) in
            revoked.append(id)
        }
        #expect(done && revoked == [SyncEngineTests.macA])
        #expect(a.state.deviceID == nil && a.state.cursor == nil && !a.state.enabled)
        #expect(try keychain.load() == nil && (try a.all(Payee.self)).count == 1)
    }

    @Test("Delete Cloud Data stops sync here; another device's data_reset stops it there with a notice; Set Up Again offers Start")
    func deleteCloudData() async throws {
        let server = FakeSyncServer()
        let a = try Device(SyncEngineTests.macA, server: server)
        let b = try Device(SyncEngineTests.macB, server: server)
        let controllerA = controller(a), controllerB = controller(b)
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        #expect(await controllerA.syncNow().state == .synced)

        // Offline: nothing changes.
        await #expect(throws: SyncServerError.offline("no route")) {
            try await SyncStop.deleteCloudData(in: a.context, tracker: a.tracker) { () throws(SyncServerError) in throw .offline("no route") }
        }
        #expect(a.state.errorState == nil)

        let deleted = try await SyncStop.deleteCloudData(in: a.context, tracker: a.tracker) { () throws(SyncServerError) in
            server.entries = [:]
            return SyncDataDeletion(deletedRows: 1, deletedSnapshots: 0, timeTravelRetentionDays: 7)
        }
        #expect(deleted.deletedRows == 1)
        let here = controllerA.status
        #expect(here.state == .cloudDataDeleted && here.state.stops && a.state.deviceID != nil)
        let before = server.requests.count
        #expect(await controllerA.syncNow().state == .cloudDataDeleted && server.requests.count == before)
        #expect(try a.all(Payee.self).count == 1)

        // Another device hears it as 409 data_reset.
        server.fail = { _, _ in SyncServerError.server(status: 409, code: "data_reset", retryAfter: nil) }
        let there = await controllerB.syncNow()
        #expect(there.state == .cloudDataDeleted)
        var notices = SyncNotices()
        #expect(notices.next(there) == SyncStatus.notice(.cloudDataDeleted, retryAt: nil) && notices.next(there) == nil)
        server.fail = nil

        try SyncStop.setUpAgain(in: a.context, tracker: a.tracker)
        #expect(controllerA.status.state == .notStarted && a.state.cursor == nil && a.state.errorState == nil)
    }
}

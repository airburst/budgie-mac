import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-074: Start sync from this Mac (SPEC 11.1).
@MainActor
@Suite("S-074: Start sync from this Mac")
struct SyncStartTests {
    typealias Device = SyncEngineTests.Device
    static let macA = SyncEngineTests.macA, macB = SyncEngineTests.macB

    /// A Mac connected (consent, device id, tracking on) but not started: no cursor.
    private func connected(_ id: String = macA, server: FakeSyncServer) throws -> Device {
        let device = try Device(id, server: server, cursor: nil)
        device.state.consentAt = SyncEngineTests.now
        try device.context.save()
        return device
    }

    @discardableResult
    private func start(_ device: Device, server: FakeSyncServer, hasData: Bool? = false) async throws -> SyncRoundResult {
        try await SyncStart.start(in: device.context, tracker: device.tracker, engine: device.engine,
                                  transport: server.transport(device.state.deviceID!), hasData: hasData, now: { device.now })
    }

    private func stored(_ server: FakeSyncServer) -> Set<String> {
        Set(server.entries.keys)
    }

    private func key(_ table: String, _ id: UUID) -> String { "\(table)/\(id)" }

    @Test("Start is refused when the server already holds data, whether enrol said so or the server is asked")
    func refusedWhenCloudHasData() async throws {
        let server = FakeSyncServer()
        let a = try connected(server: server)
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        await #expect(throws: SyncStartError.serverHasData) { try await start(a, server: server, hasData: true) }
        #expect(server.requests.isEmpty)

        // Another device has uploaded since: the probe finds its rows.
        let b = try Device(Self.macB, server: server)
        b.context.insert(Account(name: "Current"))
        try b.context.save()
        try await b.engine.sync()
        let before = server.requests.count
        await #expect(throws: SyncStartError.serverHasData) { try await start(a, server: server, hasData: nil) }
        #expect(server.requests.count == before + 1 && server.requests.last?.push == 0)
        #expect(a.state.cursor == nil)
        #expect(server.stored("payees").isEmpty)
    }

    @Test("Start asks the server when it doesn't know, and starts when the cloud is empty")
    func probesEmptyCloud() async throws {
        let server = FakeSyncServer()
        let a = try connected(server: server)
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        let result = try await start(a, server: server, hasData: nil)
        #expect(server.requests.first?.push == 0)
        #expect(result.pushed["payees"] == 1)
        #expect(a.state.cursor != nil && a.state.cursor != "0")
        #expect(try a.dirtyCount() == 0)
        await #expect(throws: SyncStartError.alreadyStarted) { try await start(a, server: server) }
    }

    @Test("Start sends every live row, and only the deleted rows a sent row refers to, repeated until nothing more is added")
    func sendsLiveRowsAndReferencedDeletes() async throws {
        let server = FakeSyncServer()
        // Rows made before sync was on: not tracked, no clocks.
        let a = try connected(server: server)
        a.state.enabled = false
        try a.context.save()
        let current = Account(name: "Current"), closed = Account(name: "Closed")
        let home = BudgieMacKit.Category(name: "Home")
        let garden = BudgieMacKit.Category(name: "Garden", parent: home)
        let unused = BudgieMacKit.Category(name: "Unused")
        let fence = Transaction(account: current, payee: "B&Q", amount: -80, category: garden)
        let coop = Payee(name: "Coop"), gone = Payee(name: "Gone")
        for model in [current, closed] as [any PersistentModel] { a.context.insert(model) }
        for model in [home, garden, unused] as [any PersistentModel] { a.context.insert(model) }
        a.context.insert(fence); a.context.insert(coop); a.context.insert(gone)
        try a.context.save()
        a.state.enabled = true
        // Deleted since connecting: a closed account, a whole category group
        // still used by a live transaction, an unused category, and a payee.
        closed.softDeleted = true
        home.softDeleted = true
        garden.softDeleted = true
        unused.softDeleted = true
        a.context.delete(gone)
        try a.context.save()
        #expect(try a.all(SyncDeletedRow.self).count == 1)

        let prepared = try SyncStart.prepare(in: a.context, tracker: a.tracker, now: a.now)
        // Live: current, fence, coop; referred to: garden, then its parent home.
        #expect(prepared == SyncStartPreparation(markedRows: 5, unsentDeletedRows: 3))
        #expect(a.state.cursor == "0")
        try await a.engine.sync()

        #expect(stored(server) == [key("accounts", current.uuid), key("transactions", fence.uuid), key("payees", coop.uuid),
                                   key("categories", garden.uuid), key("categories", home.uuid)])
        #expect(server.stored("categories").allSatisfy { $0.deleted })
        // The rest stay on this Mac, unsent: no clock, not dirty.
        for row in [closed, unused] as [any SyncedRow] { #expect(row.syncHLC == nil && !row.syncDirty) }
        let record = try #require(try a.all(SyncDeletedRow.self).first)
        #expect(record.syncHLC == nil && !record.syncDirty)
        #expect(try a.dirtyCount() == 0)

        // Another Mac joining gets a copy closed under references.
        let b = try Device(Self.macB, server: server)
        try await b.engine.sync()
        #expect(try b.all(Transaction.self).first?.category?.parent?.name == "Home")
    }

    @Test("After Start, a deleted row left unsent goes with the next push that refers to it")
    func laterPushSendsReferencedDelete() async throws {
        let server = FakeSyncServer()
        let a = try connected(server: server)
        let current = Account(name: "Current"), old = BudgieMacKit.Category(name: "Old")
        a.context.insert(current); a.context.insert(old)
        try a.context.save()
        old.softDeleted = true
        try a.context.save()
        try await start(a, server: server)
        #expect(server.stored("categories").isEmpty)

        let rent = ScheduledTransaction(account: current, payee: "Rent", amount: -500, rrule: "FREQ=MONTHLY")
        rent.category = old
        a.context.insert(rent)
        try a.context.save()
        let result = try await a.engine.sync()
        #expect(result.pushed == ["categories": 1, "scheduled_transactions": 1])
        #expect(server.stored("categories").map(\.publicId) == [old.uuid])
        #expect(try a.dirtyCount() == 0)
    }

    @Test("A row that can't be sent stops Start before anything is sent, names the row, and changes nothing")
    func invalidRowStopsStart() async throws {
        let server = FakeSyncServer()
        let a = try connected(server: server)
        let current = Account(name: "Current")
        let orphan = Transaction(account: current, payee: "Coop", amount: -12)
        a.context.insert(current); a.context.insert(orphan)
        try a.context.save()
        orphan.account = nil
        try a.context.save()
        let dirtyBefore = try a.dirtyCount()

        let error = await #expect(throws: SyncStartError.self) { try await start(a, server: server) }
        guard case .invalidRow(let row) = error else { Issue.record("not an invalid row: \(String(describing: error))"); return }
        #expect(row == .invalidEnvelope(table: "transactions", publicId: BudgieExport.id(orphan.uuid), reason: "accountPublicId is not a valid uuid"))
        #expect(server.requests.isEmpty)
        #expect(a.state.cursor == nil)
        #expect(try a.dirtyCount() == dirtyBefore)
    }

    @Test("A transfer half whose other half is gone is sent as an ordinary transaction; a whole transfer keeps its link")
    func unlinksLoneTransferHalves() async throws {
        let server = FakeSyncServer()
        let a = try connected(server: server)
        let joint = Account(name: "Joint"), saver = Account(name: "Saver")
        let lone = Transaction(account: saver, payee: "Transfer", amount: 16000)
        lone.transferUUID = UUID()
        let out = Transaction(account: joint, payee: "Savings", amount: -500)
        let into = Transaction(account: saver, payee: "Savings", amount: 500)
        out.transferUUID = into.uuid
        into.transferUUID = out.uuid
        for model in [joint, saver] { a.context.insert(model) }
        for model in [lone, out, into] { a.context.insert(model) }
        try a.context.save()

        try await start(a, server: server)
        #expect(lone.transferUUID == nil && lone.amount == 16000 && lone.account?.uuid == saver.uuid)
        #expect(out.transferUUID == into.uuid && into.transferUUID == out.uuid)
        let sent = try #require(server.entries[key("transactions", lone.uuid)]).envelope.payload
        #expect(sent["transferTransactionPublicId"] == .null)
        #expect(a.state.cursor != nil && a.state.cursor != "0")
    }

    @Test("Start is refused before consent, or before this Mac is connected")
    func needsConnection() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server, cursor: nil)
        await #expect(throws: SyncStartError.notConnected) { try await start(a, server: server) }
        #expect(server.requests.isEmpty)
    }

    @Test("The progress panel's words, as the web app's")
    func progressText() {
        let locale = Locale(identifier: "en_GB")
        func text(_ progress: SyncProgress?, _ operation: SyncProgressText.Operation = .start) -> (String, String, Double?) {
            let view = SyncProgressText.describe(operation, progress, locale: locale)
            return (view.title, view.detail, view.fraction)
        }
        #expect(text(nil) == ("Uploading your budget", "Getting ready…", nil))
        #expect(text(SyncProgress(sent: 500, toSend: 1545)) == ("Uploading your budget", "500 of 1,545 items sent", 500.0 / 1545))
        #expect(text(SyncProgress(sent: 1545, toSend: 1545)) == ("Uploading your budget", "All 1,545 items sent. Finishing…", 1))
        #expect(text(SyncProgress(sent: 0, toSend: 1)) == ("Uploading your budget", "0 of 1 item sent", 0))
        #expect(text(nil, .join) == ("Downloading your budget", "Connecting to the cloud…", nil))
        #expect(text(SyncProgress(received: 1200), .join) == ("Downloading your budget", "1,200 items received", nil))
    }
}

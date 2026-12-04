import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// A sync server in memory, enough for the cycle: last write wins by clock,
/// a cursor, pages, and each device's own writes left out of its pull (SPEC 9.3).
@MainActor
final class FakeSyncServer {
    struct Entry { var envelope: SyncEnvelope; var seq: Int; var device: String }
    var entries: [String: Entry] = [:]
    var seq = 0
    var pageSize = 200
    var formatVersion = SyncContract.formatVersion
    /// Every request: the device and how many envelopes it pushed.
    var requests: [(device: String, push: Int)] = []
    /// Fails a request instead of answering it.
    var fail: ((_ push: [SyncEnvelope], _ request: Int) -> (any Error)?)?
    /// Rejects a pushed envelope with this reason instead of storing it.
    var reject: ((SyncEnvelope) -> String?)?

    func transport(_ device: String) -> SyncTransport {
        { cursor, push in try self.sync(device: device, cursor: cursor, push: push) }
    }

    private func position(_ entry: Entry) -> (Int, String) { (entry.seq, "\(entry.envelope.tbl)/\(entry.envelope.publicId)") }

    func sync(device: String, cursor: String, push: [SyncEnvelope]) throws -> SyncResponse {
        requests.append((device, push.count))
        if let error = fail?(push, requests.count) { throw error }
        var rejected: [SyncRejection] = []
        if !push.isEmpty { seq += 1 }
        for envelope in push {
            let key = "\(envelope.tbl)/\(envelope.publicId)"
            let id = BudgieExport.id(envelope.publicId)
            if let reason = reject?(envelope) {
                rejected.append(SyncRejection(tbl: envelope.tbl, publicId: id, reason: reason))
            } else if let stored = entries[key], !(stored.envelope.hlc < envelope.hlc) {
                rejected.append(SyncRejection(tbl: envelope.tbl, publicId: id, reason: "stale"))
            } else {
                entries[key] = Entry(envelope: envelope, seq: seq, device: device)
            }
        }
        // The cursor is the (seq, key) of the last entry looked at.
        let parts = cursor.split(separator: "|", maxSplits: 1).map(String.init)
        let after = (Int(parts.first ?? "0") ?? 0, parts.count > 1 ? parts[1] : "")
        let later = entries.values.filter { position($0) > after }.sorted { position($0) < position($1) }
        var pull: [SyncEnvelope] = []
        var last = after
        var index = 0
        while index < later.count, pull.count < pageSize {
            if later[index].device != device { pull.append(later[index].envelope) }
            last = position(later[index])
            index += 1
        }
        return SyncResponse(formatVersion: formatVersion, cursor: "\(last.0)|\(last.1)", more: index < later.count, pull: pull, rejected: rejected)
    }

    func stored(_ table: String) -> [SyncEnvelope] { entries.values.map(\.envelope).filter { $0.tbl == table } }
}

/// S-071: the sync cycle (SPEC 10).
@MainActor
@Suite("S-071: the sync cycle")
struct SyncEngineTests {
    static let macA = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
    static let macB = "9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50"
    /// 2026-11-22 10:30:00 UTC, as the fixtures.
    static let now = Date(timeIntervalSince1970: 1_795_343_400)

    /// One Mac: a store in memory, its tracker, and sync on.
    @MainActor
    final class Device {
        final class Clock { var date = Date(timeIntervalSince1970: 1_795_343_400) }
        let container: ModelContainer
        let tracker: SyncTracker
        let engine: SyncEngine
        let clock = Clock()
        var context: ModelContext { container.mainContext }
        /// This Mac's clock, for the tracker and the engine.
        var now: Date { get { clock.date } set { clock.date = newValue } }

        init(_ deviceID: String, server: FakeSyncServer, cursor: String? = "0") throws {
            container = try BudgieSchema.inMemory()
            let context = container.mainContext
            let clock = clock
            tracker = SyncTracker(context: context, now: { clock.date })
            engine = SyncEngine(context: context, tracker: tracker, transport: server.transport(deviceID), now: { clock.date })
            let state = SyncState()
            state.enabled = true
            state.deviceID = deviceID
            state.cursor = cursor
            context.insert(state)
            try context.save()
        }

        var state: SyncState { SyncState.current(in: context)! }
        func all<T: PersistentModel>(_ type: T.Type) throws -> [T] { try context.fetch(FetchDescriptor<T>()) }
        func dirtyCount() throws -> Int {
            try all(Account.self).filter(\.syncDirty).count + all(BudgieMacKit.Category.self).filter(\.syncDirty).count
                + all(Transaction.self).filter(\.syncDirty).count + all(Payee.self).filter(\.syncDirty).count
                + all(Envelope.self).filter(\.syncDirty).count + all(BudgetAllocation.self).filter(\.syncDirty).count
                + all(SyncDeletedRow.self).filter(\.syncDirty).count
        }
    }

    // MARK: Two Macs

    @Test("A sync sends this Mac's rows; another Mac gets them clean and sealed, and sends nothing back")
    func roundTrip() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let food = BudgieMacKit.Category(name: "Food")
        let groceries = BudgieMacKit.Category(name: "Groceries", parent: food)
        let current = Account(name: "Current"), savings = Account(name: "Savings")
        a.context.insert(groceries); a.context.insert(food); a.context.insert(current); a.context.insert(savings)
        let shop = Transaction(account: current, payee: "Coop", amount: -12, category: groceries)
        let out = Transaction(account: current, payee: "Savings", amount: -50), into = Transaction(account: savings, payee: "Current", amount: 50)
        out.transferUUID = into.uuid; into.transferUUID = out.uuid
        for row in [shop, out, into] { a.context.insert(row) }
        let coop = Payee(name: "Coop")
        coop.category = groceries
        a.context.insert(coop)
        try a.context.save()

        let sent = try await a.engine.sync()
        #expect(sent.pushed == ["accounts": 2, "categories": 2, "transactions": 3, "payees": 1])
        #expect(try a.dirtyCount() == 0)

        let b = try Device(Self.macB, server: server)
        let got = try await b.engine.sync()
        #expect(got.applied == ["accounts": 2, "categories": 2, "transactions": 3, "payees": 1])
        let child = try #require(try b.all(BudgieMacKit.Category.self).first { $0.name == "Groceries" })
        #expect(child.parent?.uuid == food.uuid)
        let pair = try b.all(Transaction.self).filter { $0.transferUUID != nil }
        #expect(Set(pair.map(\.uuid)) == [out.uuid, into.uuid])
        #expect(try b.all(Transaction.self).allSatisfy { !$0.syncDirty && !$0.syncUnsealed && $0.syncHLC?.hasSuffix(Self.macA) == true })
        #expect(b.state.cursor != "0" && b.state.lastSyncedAt == Self.now && b.state.lastError == nil)

        // Saving again, or adding a row that only moves an inverse relationship,
        // doesn't make the applied rows dirty.
        let bCurrent = try #require(try b.all(Account.self).first { $0.uuid == current.uuid })
        b.context.insert(Transaction(account: bCurrent, payee: "Bakery", amount: -3))
        try b.context.save()
        #expect(bCurrent.syncDirty == false)
        let again = try await b.engine.sync()
        #expect(again.pushed == ["transactions": 1])
        #expect(server.requests.suffix(1).first?.push == 1)
    }

    @Test("A delete reaches the other Mac: the row goes, a clean deleted-row record stays; an older edit can't bring it back")
    func remoteDelete() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let current = Account(name: "Current")
        let shop = Transaction(account: current, payee: "Coop", amount: -12)
        a.context.insert(current); a.context.insert(shop)
        try a.context.save()
        try await a.engine.sync()
        let b = try Device(Self.macB, server: server)
        b.now = Self.now.addingTimeInterval(60)
        try await b.engine.sync()

        // B edits the transaction at 10:31; A deletes it at 10:32, and syncs first.
        let bShop = try #require(try b.all(Transaction.self).first)
        bShop.payee = "Co-op"
        try b.context.save()
        a.now = Self.now.addingTimeInterval(120)
        a.context.delete(shop)
        try a.context.save()
        try await a.engine.sync()
        #expect(server.stored("transactions").first?.deleted == true)

        // B pushes its older edit (refused as stale) and takes the delete.
        try await b.engine.sync()
        #expect(try b.all(Transaction.self).isEmpty)
        let record = try #require(try b.all(SyncDeletedRow.self).first)
        #expect(!record.syncDirty && !record.syncUnsealed && record.syncHLC == "001795343520000:00000:\(Self.macA)")
        #expect(server.stored("transactions").first?.deleted == true)
        #expect(try b.dirtyCount() == 0)
    }

    // MARK: Pushing

    @Test("Pushes are at most 50 rows, and both legs of a transfer travel together")
    func chunking() throws {
        let account = Account(name: "Current"), savings = Account(name: "Savings")
        var rows: [Transaction] = (0..<49).map { Transaction(account: account, payee: "P\($0)", amount: -1) }
        let out = Transaction(account: account, payee: "Savings", amount: -50), into = Transaction(account: savings, payee: "Current", amount: 50)
        out.transferUUID = into.uuid; into.transferUUID = out.uuid
        rows.insert(out, at: 10)
        rows.append(into)
        rows += (0..<60).map { Transaction(account: account, payee: "Q\($0)", amount: -1) }
        let hlc = try #require(HLC(wall: 1_795_343_400_000, counter: 0, deviceID: Self.macA))
        let envelopes = rows.map { SyncEnvelope(hlc: hlc, payload: SyncCodec.fields(of: $0)) }
        let chunks = try SyncEngine.chunks(SyncEngine.units(envelopes), maxEnvelopes: 50, maxBytes: SyncEngine.maxRequestBytes)
        #expect(chunks.map(\.count) == [50, 50, 11])
        #expect(chunks[0].contains { $0.publicId == out.uuid } && chunks[0].contains { $0.publicId == into.uuid })
        // The body cap splits too, and a row too big for any request is refused by name.
        let small = try SyncEngine.chunks(SyncEngine.units(envelopes), maxEnvelopes: 50, maxBytes: 512 + 3_000)
        #expect(small.count > 3 && small.allSatisfy { $0.count <= 50 })
        #expect(throws: SyncEngineError.self) { try SyncEngine.chunks(SyncEngine.units(envelopes), maxEnvelopes: 50, maxBytes: 600) }
    }

    @Test("Rows go in table apply order, category parents before children, deleted rows after their table")
    func pushOrder() throws {
        let hlc = "001795343400000:00000:\(Self.macA)"
        let top = BudgieMacKit.Category(name: "Top"), middle = BudgieMacKit.Category(name: "Middle", parent: top)
        let bottom = BudgieMacKit.Category(name: "Bottom", parent: middle)
        let account = Account(name: "Current")
        let payee = Payee(name: "Coop")
        let rows: [any SyncedRow] = [payee, bottom, account, middle, top]
        for row in rows { SyncMarks.seal(row, hlc: hlc) }
        let gone = Payee(name: "Gone")
        let record = SyncDeletedRow(tableName: "payees", uuid: gone.uuid, hlc: hlc, editedAt: Self.now, payload: SyncPayload.data(gone, deletedAt: Self.now))
        let envelopes = try SyncEngine.envelopes(rows: rows, records: [record])
        #expect(envelopes.map(\.publicId) == [account.uuid, top.uuid, middle.uuid, bottom.uuid, payee.uuid, gone.uuid])
        #expect(envelopes.last?.deleted == true)
        // A dirty row with no clock is a bug, refused by name.
        let unsealed = Payee(name: "Unsealed")
        #expect(throws: SyncEngineError.unsealed(table: "payees", publicId: BudgieExport.id(unsealed.uuid))) {
            try SyncEngine.envelopes(rows: [unsealed], records: [])
        }
    }

    @Test("A push the server can't finish is split in half and sent again, down to 10 rows")
    func splitting() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        for index in 0..<50 { a.context.insert(Payee(name: "Payee \(index)")) }
        try a.context.save()
        server.fail = { push, _ in push.count > 13 ? SyncServerError.server(status: 503, code: "server_error", retryAfter: nil) : nil }
        try await a.engine.sync()
        #expect(server.requests.map(\.push) == [50, 25, 13, 12, 25, 13, 12])
        #expect(server.stored("payees").count == 50)
        #expect(try a.dirtyCount() == 0)

        // A server that never answers: split down to 10, then give up.
        let b = try Device(Self.macB, server: server)
        for index in 0..<40 { b.context.insert(Payee(name: "Other \(index)")) }
        try b.context.save()
        server.requests = []
        server.fail = { _, _ in SyncServerError.offline("The network connection was lost.") }
        await #expect(throws: SyncServerError.self) { try await b.engine.sync() }
        #expect(server.requests.map(\.push) == [40, 20, 10])
        #expect(b.state.lastError?.contains("offline") == true)
        #expect(try b.dirtyCount() == 40)
    }

    @Test("Never split on a timeout or the daily limit", arguments: [
        SyncServerError.offline(SyncServerError.timedOut), .server(status: 503, code: "daily_limit", retryAfter: 3600),
    ])
    func noSplit(_ error: SyncServerError) async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        for index in 0..<30 { a.context.insert(Payee(name: "Payee \(index)")) }
        try a.context.save()
        server.fail = { _, _ in error }
        await #expect(throws: error) { try await a.engine.sync() }
        #expect(server.requests.map(\.push) == [30])
        #expect(try a.dirtyCount() == 30)
    }

    @Test("A row edited while its push is in flight stays dirty, and the cycle sends it in another round")
    func editInFlight() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let coop = Payee(name: "Coop")
        a.context.insert(coop)
        try a.context.save()
        let engine = SyncEngine(context: a.context, tracker: a.tracker, transport: { cursor, push in
            let answer = try server.sync(device: Self.macA, cursor: cursor, push: push)
            if server.requests.count == 1 {
                coop.name = "Co-op"
                try a.context.save()
            }
            return answer
        }, now: { Self.now })
        let result = try await engine.sync()
        #expect(result.rounds == 2)
        #expect(server.requests.map(\.push) == [1, 1])
        #expect(server.stored("payees").first?.payload.string("name") == "Co-op")
        #expect(!coop.syncDirty && !coop.syncUnsealed)
        #expect(coop.syncHLC == "001795343400000:00001:\(Self.macA)")
    }

    @Test("A row rejected for clock drift stays dirty; a newer format stops the round with nothing applied")
    func driftAndFormat() async throws {
        let server = FakeSyncServer()
        let b = try Device(Self.macB, server: server)
        b.context.insert(Payee(name: "Tesco"))
        try b.context.save()
        try await b.engine.sync()

        let a = try Device(Self.macA, server: server)
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        server.reject = { $0.payload.string("name") == "Coop" ? "drift" : nil }
        a.engine.maxRounds = 1
        let result = try await a.engine.sync()
        #expect(result.rejected.map(\.reason) == ["drift"])
        let coop = try #require(try a.all(Payee.self).first { $0.name == "Coop" })
        #expect(coop.syncDirty && !coop.syncUnsealed)
        #expect(try a.all(Payee.self).count == 2)

        let c = try Device("5a6b7c8d-9e0f-4a1b-8c2d-3e4f5a6b7c8d", server: server)
        server.formatVersion = 2
        await #expect(throws: SyncEngineError.formatTooNew(2)) { try await c.engine.sync() }
        #expect(try c.all(Payee.self).isEmpty)
        #expect(c.state.cursor == "0")
    }

    // MARK: Applying

    @Test("Every page is collected before anything is applied; a failure on a later page changes nothing")
    func pagesTogether() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        for index in 0..<450 { a.context.insert(Payee(name: "Payee \(index)")) }
        try a.context.save()
        a.engine.maxRounds = 1
        // Large pushes are fine for the fake server.
        try await a.engine.sync()

        server.pageSize = 200
        server.requests = []
        let b = try Device(Self.macB, server: server)
        server.fail = { _, request in request == 3 ? SyncServerError.offline("The network connection was lost.") : nil }
        await #expect(throws: SyncServerError.self) { try await b.engine.sync() }
        #expect(try b.all(Payee.self).isEmpty)
        #expect(b.state.cursor == "0")

        server.fail = nil
        server.requests = []
        var progress: [SyncProgress] = []
        b.engine.onProgress = { progress.append($0) }
        let result = try await b.engine.sync()
        #expect(server.requests.count == 3)
        #expect(progress.map(\.received) == [200, 400, 450])
        #expect(result.applied == ["payees": 450])
        #expect(try b.all(Payee.self).count == 450)
    }

    @Test("A reference that doesn't resolve fails the apply: nothing changes, the cursor stays, the seal is kept")
    func missingReference() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let tesco = Payee(name: "Tesco")
        a.context.insert(tesco)
        try a.context.save()
        let account = UUID(), transaction = UUID()
        let hlc = try #require(HLC(wall: 1_795_343_000_000, counter: 0, deviceID: Self.macB))
        let payload = try SyncCodec.fields(table: "transactions", publicId: BudgieExport.id(transaction), [
            "publicId": BudgieExport.id(transaction), "createdAt": NSNull(), "updatedAt": NSNull(), "deletedAt": NSNull(),
            "accountPublicId": BudgieExport.id(account), "categoryPublicId": NSNull(), "date": "2026-11-20", "payee": "Coop",
            "amount": -12, "notes": NSNull(), "cleared": false, "reconciled": false, "transferTransactionPublicId": NSNull(),
        ])
        let payee = try SyncCodec.fields(table: "payees", publicId: BudgieExport.id(UUID()), [
            "publicId": BudgieExport.id(UUID()), "createdAt": NSNull(), "updatedAt": NSNull(), "deletedAt": NSNull(),
            "name": "Bakery", "categoryPublicId": NSNull(), "amount": NSNull(),
        ])
        let engine = SyncEngine(context: a.context, tracker: a.tracker, transport: { _, push in
            SyncResponse(formatVersion: 1, cursor: "9|x", more: false,
                         pull: [SyncEnvelope(hlc: hlc, payload: payee), SyncEnvelope(hlc: hlc, payload: payload)],
                         rejected: [])
        }, now: { Self.now })
        await #expect(throws: SyncRowError.missingReference(table: "transactions", publicId: BudgieExport.id(transaction), field: "accountPublicId", target: "accounts")) {
            try await engine.sync()
        }
        #expect(try a.all(Payee.self).map(\.name) == ["Tesco"])
        #expect(a.state.cursor == "0")
        #expect(a.state.lastError?.contains("missing_reference") == true)
        #expect(tesco.syncDirty && !tesco.syncUnsealed && tesco.syncHLC == "001795343400000:00000:\(Self.macA)")
    }

    @Test("A category's parent may arrive after it in the same pull (second pass)")
    func parentLater() async throws {
        let parent = UUID(), child = UUID()
        func category(_ id: UUID, _ name: String, parent: UUID?) throws -> SyncFields {
            try SyncCodec.fields(table: "categories", publicId: BudgieExport.id(id), [
                "publicId": BudgieExport.id(id), "createdAt": NSNull(), "updatedAt": NSNull(), "deletedAt": NSNull(),
                "parentPublicId": parent.map(BudgieExport.id) ?? NSNull(), "name": name, "expenseType": "expense", "deleted": false,
            ])
        }
        let hlc = try #require(HLC(wall: 1_795_343_000_000, counter: 0, deviceID: Self.macB))
        let pull = [SyncEnvelope(hlc: hlc, payload: try category(child, "Groceries", parent: parent)),
                    SyncEnvelope(hlc: hlc, payload: try category(parent, "Food", parent: nil))]
        let a = try Device(Self.macA, server: FakeSyncServer())
        let engine = SyncEngine(context: a.context, tracker: a.tracker, transport: { _, _ in
            SyncResponse(formatVersion: 1, cursor: "1|x", more: false, pull: pull, rejected: [])
        }, now: { Self.now })
        try await engine.sync()
        let groceries = try #require(try a.all(BudgieMacKit.Category.self).first { $0.uuid == child })
        #expect(groceries.parent?.uuid == parent)
        #expect(!groceries.syncDirty && groceries.syncDigest == SyncPayload.digest(groceries))
    }

    @Test("An envelope deleted elsewhere takes its links and allocations with it, as deletes sent from here")
    func envelopeDelete() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let food = Envelope(name: "Food")
        a.context.insert(food)
        a.context.insert(BudgetAllocation(envelope: food, month: "2026-11", assigned: 300))
        try a.context.save()
        try await a.engine.sync()

        // Another device deletes the envelope (only a Budgie data import could).
        let deleted = try #require(server.stored("envelopes").first)
        var payload = deleted.payload
        payload.values["deletedAt"] = .timestamp(Self.now)
        let later = try #require(HLC(wall: 1_795_343_500_000, counter: 0, deviceID: Self.macB))
        server.seq += 1
        server.entries["envelopes/\(deleted.publicId)"] = .init(envelope: SyncEnvelope(hlc: later, payload: payload), seq: server.seq, device: Self.macB)

        let result = try await a.engine.sync()
        #expect(result.rounds == 2)
        #expect(try a.all(Envelope.self).isEmpty && a.all(BudgetAllocation.self).isEmpty)
        #expect(server.stored("budget_allocations").first?.deleted == true)
        #expect(try a.dirtyCount() == 0)
    }

    @Test("Sync needs sync on, a device id and a cursor")
    func notReady() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server, cursor: nil)
        await #expect(throws: SyncEngineError.notStarted) { try await a.engine.sync() }
        a.state.enabled = false
        try a.context.save()
        await #expect(throws: SyncEngineError.notConfigured) { try await a.engine.sync() }
        #expect(server.requests.isEmpty)
    }
}

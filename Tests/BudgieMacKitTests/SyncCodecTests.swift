import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// Loads fixture rows (`given`) into a store the way the contract's harness
/// says: rows as written, no local edit. Deleted rows of hard-deleted tables
/// become `SyncDeletedRow`s, as BudgieMac keeps them.
@MainActor
struct SyncFixtureStore {
    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    init(rows: [[String: Any]]) throws {
        container = try BudgieSchema.inMemory()
        let context = container.mainContext
        let refs = SyncReferences(context: context)
        let order = { (row: [String: Any]) in SyncTables.table(row["tbl"] as? String ?? "")?.applyOrder ?? 99 }
        var written: [(any SyncedRow, SyncFields, [String: Any])] = []
        // Make every row first, so references resolve whatever the order.
        for row in rows.sorted(by: { order($0) < order($1) }) {
            let tbl = try #require(row["tbl"] as? String)
            let raw = try #require(row["payload"] as? [String: Any])
            let fields = try SyncCodec.fields(table: tbl, publicId: raw["publicId"] as? String ?? "?", raw)
            let uuid = try #require(fields.publicId)
            let hlc = row["hlc"] as? String
            let dirty = row["dirty"] as? Bool ?? false, unsealed = row["unsealed"] as? Bool ?? false
            let edited = fields.timestamp("updatedAt")
            if fields.isDeleted && !SyncTables.softDeleted.contains(tbl) {
                let record = SyncDeletedRow(tableName: tbl, uuid: uuid, hlc: hlc, editedAt: edited ?? .now, payload: fields.jsonData)
                record.syncEditedAt = edited
                record.syncDirty = dirty
                record.syncUnsealed = unsealed
                context.insert(record)
                continue
            }
            let model = try #require(SyncCodec.insertRow(table: tbl, uuid: uuid, into: context))
            model.syncHLC = hlc
            model.syncDirty = dirty
            model.syncUnsealed = unsealed
            model.syncEditedAt = edited
            refs.register(model)
            written.append((model, fields, row["local"] as? [String: Any] ?? [:]))
        }
        for (model, fields, local) in written {
            try SyncCodec.write(fields, into: model, refs: refs)
            if let account = model as? Account {
                account.pendingReconcileBalance = (local["pendingReconcileBalance"] as? Double).map(BudgieImport.money)
                account.pendingReconcileDate = (local["pendingReconcileDate"] as? String).flatMap(Day.parse)
            }
        }
        try context.save()
    }

    /// Every row in the store as fixture rows report them: (tbl/publicId) → payload JSON.
    func payloads() throws -> [String: Any] {
        var result: [String: Any] = [:]
        func add<T: SyncedRow>(_ type: T.Type) throws {
            for row in try context.fetch(FetchDescriptor<T>()) {
                result["\(T.syncTable)/\(BudgieExport.id(row.uuid))"] = try JSONSerialization.jsonObject(with: SyncPayload.data(row))
            }
        }
        try add(Account.self); try add(BudgieMacKit.Category.self); try add(Envelope.self); try add(Transaction.self)
        try add(AccountReconciliation.self); try add(ScheduledTransaction.self); try add(Payee.self)
        try add(EnvelopeCategory.self); try add(BudgetAllocation.self); try add(BudgetTransfer.self)
        for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) {
            result["\(record.tableName)/\(BudgieExport.id(record.uuid))"] = try JSONSerialization.jsonObject(with: record.payload)
        }
        return result
    }
}

/// JSON values compare by value: 1500 equals 1500.0 (fixture README).
func sameJSON(_ a: Any, _ b: Any) -> Bool {
    (a as? NSObject)?.isEqual(b) ?? false
}

@MainActor
@Suite("S-069: rows to and from the server's format")
struct SyncCodecTests {
    static let device = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
    private final class Holder { var containers: [ModelContainer] = [] }
    private let holder = Holder()

    /// An empty in-memory store; the container lives as long as the test.
    private func store() throws -> ModelContext {
        let container = try BudgieSchema.inMemory()
        holder.containers.append(container)
        return container.mainContext
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("SyncTables matches the contract's tables.json field for field")
    func tablesMatchContract() throws {
        let data = try Data(contentsOf: SyncFixtures.directory.appending(path: "tables.json"))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tables = try #require(root["tables"] as? [[String: Any]])
        #expect(tables.map { $0["tbl"] as? String } == SyncTables.all.map(\.tbl))
        for table in tables {
            let mine = try #require(SyncTables.table(table["tbl"] as? String ?? ""))
            #expect(table["applyOrder"] as? Int == mine.applyOrder, "\(mine.tbl)")
            #expect(table["secondPass"] as? [String] == mine.secondPass, "\(mine.tbl)")
            let fields = try #require(table["fields"] as? [[String: Any]])
            #expect(fields.count == mine.fields.count, "\(mine.tbl)")
            for (theirs, ours) in zip(fields, mine.fields) {
                #expect(theirs["name"] as? String == ours.name, "\(mine.tbl)")
                #expect(theirs["type"] as? String == ours.kind.rawValue, "\(mine.tbl).\(ours.name)")
                #expect(theirs["nullable"] as? Bool == ours.nullable, "\(mine.tbl).\(ours.name)")
                #expect(theirs["enum"] as? [String] == ours.enumValues, "\(mine.tbl).\(ours.name)")
                #expect(theirs["references"] as? String == ours.references, "\(mine.tbl).\(ours.name)")
            }
            // Never-sent fields are BudgieMac's local-only data, and never in a payload.
            let neverSent = (table["neverSent"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            #expect(neverSent.allSatisfy { name in !mine.fields.contains { $0.name == name } })
        }
        #expect(Set(SyncTables.models.keys) == Set(SyncTables.all.map(\.tbl)))
    }

    /// Every payload in every merge fixture.
    private func fixturePayloads() throws -> [(id: String, tbl: String, payload: [String: Any])] {
        var result: [(String, String, [String: Any])] = []
        for id in SyncFixtures.ids {
            let fixture = try SyncFixtures.json(id)
            guard fixture["kind"] as? String == "merge" else { continue }
            let expect = fixture["expect"] as? [String: Any] ?? [:]
            let response = fixture["response"] as? [String: Any] ?? [:]
            let rows = (fixture["given"] as? [[String: Any]] ?? []) + (expect["rows"] as? [[String: Any]] ?? [])
                + (expect["push"] as? [[String: Any]] ?? []) + (response["pull"] as? [[String: Any]] ?? [])
                + (fixture["editsInFlight"] as? [[String: Any]] ?? [])
            for row in rows {
                result.append((id, row["tbl"] as? String ?? "?", row["payload"] as? [String: Any] ?? [:]))
            }
        }
        return result
    }

    @Test("Every payload in the shared fixtures decodes, and encodes back to the same JSON")
    func fixturePayloadsRoundTrip() throws {
        let payloads = try fixturePayloads()
        #expect(payloads.count > 100)
        for (id, tbl, payload) in payloads {
            let fields = try SyncCodec.fields(table: tbl, publicId: payload["publicId"] as? String ?? "?", payload)
            #expect(sameJSON(try json(fields.jsonData), payload), "\(id): \(tbl)")
        }
    }

    @Test("Every pulled envelope in the shared fixtures decodes, and encodes back to the same JSON")
    func fixtureEnvelopesRoundTrip() throws {
        for id in SyncFixtures.ids {
            let fixture = try SyncFixtures.json(id)
            let response = fixture["response"] as? [String: Any] ?? [:]
            let expect = fixture["expect"] as? [String: Any] ?? [:]
            for raw in (response["pull"] as? [[String: Any]] ?? []) + (expect["push"] as? [[String: Any]] ?? []) {
                let envelope = try SyncCodec.envelope(raw)
                #expect(sameJSON(try json(envelope.jsonData), raw), "\(id): \(envelope.tbl)/\(envelope.publicId)")
            }
        }
    }

    @Test("Every fixture's store loads into BudgieMac's models and reads back unchanged, deleted rows included")
    func fixtureStoresRoundTrip() throws {
        var loaded = 0
        for id in SyncFixtures.ids {
            let fixture = try SyncFixtures.json(id)
            guard fixture["kind"] as? String == "merge" else { continue }
            let expect = fixture["expect"] as? [String: Any] ?? [:]
            for rows in [fixture["given"] as? [[String: Any]] ?? [], expect["rows"] as? [[String: Any]] ?? []] {
                let store = try SyncFixtureStore(rows: rows)
                let payloads = try store.payloads()
                #expect(payloads.count == rows.count, "\(id)")
                for row in rows {
                    let payload = try #require(row["payload"] as? [String: Any])
                    let key = "\(row["tbl"] as? String ?? "?")/\(payload["publicId"] as? String ?? "?")"
                    #expect(payloads[key].map { sameJSON($0, payload) } == true, "\(id): \(key)")
                    loaded += 1
                }
            }
        }
        #expect(loaded > 50)
    }

    /// One row of every table, every field set, plus a soft-deleted account.
    private func everyTable(in context: ModelContext) -> [any SyncedRow] {
        let current = Account(name: "Current", type: .creditCard, openingBalance: Decimal(string: "1500.25")!)
        current.number = "12345678"; current.notes = "Joint"; current.interestRate = Decimal(string: "19.9")!
        current.creditLimit = 3000; current.updatedAt = Date(timeIntervalSince1970: 1_795_342_530)
        current.pendingReconcileBalance = 12; current.pendingReconcileDate = Day.parse("2026-11-21")
        let closed = Account(name: "Old card"); closed.softDeleted = true; closed.syncDeletedAt = Date(timeIntervalSince1970: 1_795_000_000)
        let savings = Account(name: "Savings", type: .bank)
        let food = BudgieMacKit.Category(name: "Food"), groceries = BudgieMacKit.Category(name: "Groceries", parent: food)
        let salary = BudgieMacKit.Category(name: "Salary", kind: .income)
        let gone = BudgieMacKit.Category(name: "Gone"); gone.softDeleted = true; gone.syncDeletedAt = Date(timeIntervalSince1970: 1_795_000_000)
        let shop = Transaction(account: current, date: Day.parse("2026-11-20")!, payee: "Corner Grocer", amount: Decimal(string: "-70.2")!, category: groceries)
        shop.notes = "Milk"; shop.cleared = true; shop.reconciled = true; shop.bankText = "CORNER GROCER 123"
        let out = Transaction(account: current, payee: "Savings", amount: -50), into = Transaction(account: savings, payee: "Current", amount: 50)
        out.transferUUID = into.uuid; into.transferUUID = out.uuid
        let reconciliation = AccountReconciliation(account: current, date: Day.parse("2026-11-30")!, balance: Decimal(string: "1979.8")!)
        reconciliation.notes = "Statement"
        let rent = ScheduledTransaction(account: current, payee: "Rent", amount: -800, rrule: "DTSTART:20261128\nFREQ=MONTHLY")
        rent.category = food; rent.nextDueDate = Day.parse("2026-12-28"); rent.autoPost = true; rent.daysInAdvance = 3
        rent.notes = "Flat"; rent.active = false; rent.transferToAccount = savings
        let payee = Payee(name: "Corner Grocer", category: groceries, amount: Decimal(string: "-70.2")!)
        let envelope = Envelope(name: "Food", sortOrder: 2); envelope.active = false
        let fun = Envelope(name: "Fun", sortOrder: -1)
        let link = EnvelopeCategory(envelope: envelope, category: groceries)
        let allocation = BudgetAllocation(envelope: envelope, month: "2026-12", assigned: Decimal(string: "300.5")!)
        let move = BudgetTransfer(from: envelope, to: fun, month: "2026-12", amount: 20); move.notes = "Treat"
        let rows: [any SyncedRow] = [current, closed, savings, food, groceries, salary, gone, envelope, fun, shop, out, into,
                                     reconciliation, rent, payee, link, allocation, move]
        for row in rows { context.insert(row) }
        return rows
    }

    @Test("Every table encodes and decodes to the same row, into a fresh store")
    func modelsRoundTrip() throws {
        let source = try store()
        let rows = everyTable(in: source)
        #expect(Set(rows.map { type(of: $0).syncTable }).count == 10)
        // Send every row, as JSON text, and read it on another store.
        let sent = try rows.map { row -> (String, Data) in
            let envelope = SyncEnvelope(hlc: try #require(HLC(wall: 1_795_342_530_000, counter: 0, deviceID: Self.device)),
                                        payload: SyncCodec.fields(of: row))
            return (type(of: row).syncTable, envelope.jsonData)
        }
        let target = try store()
        let refs = SyncReferences(context: target)
        let envelopes = try sent.map { try SyncCodec.envelope(JSONSerialization.jsonObject(with: $0.1)) }
        let made = try envelopes.map { envelope in
            let row = try #require(SyncCodec.insertRow(table: envelope.tbl, uuid: envelope.publicId, into: target))
            refs.register(row)
            return (row, envelope)
        }
        for (row, envelope) in made { try SyncCodec.write(envelope.payload, into: row, refs: refs) }
        for ((row, envelope), original) in zip(made, rows) {
            #expect(SyncCodec.fields(of: row) == SyncCodec.fields(of: original), "\(envelope.tbl)")
            #expect(envelope.deleted == original.isSoftDeletedForTest, "\(envelope.tbl)")
        }
        // Local-only data was not sent, so the receiving store has none.
        let account = try #require(made.compactMap { $0.0 as? Account }.first { $0.name == "Current" })
        #expect(account.pendingReconcileBalance == nil && account.pendingReconcileDate == nil)
        #expect(made.compactMap { $0.0 as? Transaction }.allSatisfy { $0.bankText == nil })
    }

    @Test("A deleted row's payload decodes and encodes back unchanged")
    func deletedRowRoundTrip() throws {
        let context = try store()
        for row in everyTable(in: context) {
            let deletedAt = Date(timeIntervalSince1970: 1_795_343_400)
            let data = SyncPayload.data(row, deletedAt: deletedAt)
            let fields = try SyncCodec.fields(table: type(of: row).syncTable, publicId: "?", data: data)
            #expect(fields.deletedAt == deletedAt && fields.jsonData == data)
            if SyncTables.softDeleted.contains(fields.table) { #expect(fields["deleted"] == .bool(true)) }
        }
    }

    @Test("Local-only data is never in a payload, and writing a payload leaves it alone")
    func localOnly() throws {
        let context = try store()
        let rows = everyTable(in: context)
        let account = try #require(rows.first as? Account)
        let shop = try #require(rows.compactMap { $0 as? Transaction }.first { $0.bankText != nil })
        let accountJSON = try json(SyncPayload.data(account))
        #expect(accountJSON["pendingReconcileBalance"] == nil && accountJSON["pendingReconcileDate"] == nil)
        #expect(try json(SyncPayload.data(shop))["bankText"] == nil)
        // Import rules and preferences (account order, shortcuts) aren't synced tables.
        #expect(!SyncTables.models.values.contains { $0 == ImportRule.self as Any.Type || $0 == Preferences.self as Any.Type })
        // An edit from another device keeps this Mac's pending reconciliation and bank text.
        var accountFields = SyncCodec.fields(of: account)
        accountFields.values["name"] = .string("Joint current")
        let refs = SyncReferences(context: context)
        try SyncCodec.write(accountFields, into: account, refs: refs)
        var shopFields = SyncCodec.fields(of: shop)
        shopFields.values["payee"] = .string("Corner Shop")
        try SyncCodec.write(shopFields, into: shop, refs: refs)
        #expect(account.name == "Joint current" && account.pendingReconcileBalance == 12 && account.pendingReconcileDate == Day.parse("2026-11-21"))
        #expect(shop.payee == "Corner Shop" && shop.bankText == "CORNER GROCER 123")
    }

    @Test("Fields the table doesn't list are ignored")
    func unknownFields() throws {
        var payload = try json(SyncPayload.data(Payee(name: "Coop")))
        payload["bankText"] = "COOP 123"
        payload["futureField"] = ["nested": true]
        let fields = try SyncCodec.fields(table: "payees", publicId: "?", payload)
        let back = try json(fields.jsonData)
        #expect(back["bankText"] == nil && back["futureField"] == nil && back["name"] as? String == "Coop")
    }

    /// A valid transaction payload to break one field at a time.
    private func transactionPayload() throws -> [String: Any] {
        let account = Account(name: "A")
        let row = Transaction(account: account, date: Day.parse("2026-11-20")!, payee: "Coop", amount: -12)
        row.updatedAt = Date(timeIntervalSince1970: 1_795_342_530)
        return try json(SyncPayload.data(row))
    }

    /// A JSON value to put in a payload (`Any` isn't Sendable, so test arguments can't hold it).
    enum Bad: Sendable {
        case missing, null, text(String), flag(Bool), int(Int), double(Double)
        var raw: Any? {
            switch self {
            case .missing: nil
            case .null: NSNull()
            case .text(let text): text
            case .flag(let flag): flag
            case .int(let int): int
            case .double(let double): double
            }
        }
    }

    @Test("A bad field refuses the row by table and id, naming the field", arguments: [
        ("payee", .missing), ("date", .null), ("amount", .text("12")), ("amount", .flag(true)), ("amount", .double(.infinity)),
        ("cleared", .int(1)), ("cleared", .text("true")), ("accountPublicId", .text("0B8E5D7C-1A2B-4C3D-9E8F-7A6B5C4D3E2F")),
        ("accountPublicId", .text("legacy:42")), ("categoryPublicId", .int(7)), ("updatedAt", .text("2026-11-22T10:15:30")),
        ("updatedAt", .text("2026-11-22 10:15:30.5")), ("updatedAt", .text("2026-02-31 10:00:00")), ("updatedAt", .text("2026-11-22 24:00:00")),
        ("date", .text("2026-11-31")), ("date", .text("20261120")), ("date", .text("2026-11-20 00:00:00")), ("notes", .int(3)),
    ] as [(String, Bad)])
    func badTransactionField(_ field: String, _ value: Bad) throws {
        var payload = try transactionPayload()
        payload[field] = value.raw
        let id = payload["publicId"] as? String ?? "?"
        #expect(throws: SyncRowError.self) { try SyncCodec.fields(table: "transactions", publicId: id, payload) }
        do {
            _ = try SyncCodec.fields(table: "transactions", publicId: id, payload)
        } catch {
            guard case .invalidEnvelope(let table, let publicId, let reason) = error else { Issue.record("\(error)"); return }
            #expect(table == "transactions" && publicId == id && reason.hasPrefix(field) && error.code == "invalid_envelope")
        }
    }

    @Test("Enums, integers and months are checked")
    func otherKinds() throws {
        var account = try json(SyncPayload.data(Account(name: "A")))
        account["type"] = "savings"
        #expect(throws: SyncRowError.self) { try SyncCodec.fields(table: "accounts", publicId: "?", account) }
        var envelope = try json(SyncPayload.data(Envelope(name: "E")))
        for bad: Any in [1.5, 2_147_483_648.0, "2"] {
            envelope["sortOrder"] = bad
            #expect(throws: SyncRowError.self) { try SyncCodec.fields(table: "envelopes", publicId: "?", envelope) }
        }
        envelope["sortOrder"] = -2_147_483_648
        #expect(try SyncCodec.fields(table: "envelopes", publicId: "?", envelope)["sortOrder"] == .integer(-2_147_483_648))
        var allocation = try json(SyncPayload.data(BudgetAllocation(envelope: Envelope(name: "E"), month: "2026-12", assigned: 1)))
        for bad in ["2026-13", "2026-1", "2026-12-01", "202612"] {
            allocation["month"] = bad
            #expect(throws: SyncRowError.self) { try SyncCodec.fields(table: "budget_allocations", publicId: "?", allocation) }
        }
    }

    @Test("A bad envelope is refused: unknown table, bad clock, deleted not a boolean, no payload")
    func badEnvelopes() throws {
        let hlc = try #require(HLC(wall: 1, counter: 0, deviceID: Self.device))
        let good = try json(SyncEnvelope(hlc: hlc, payload: SyncCodec.fields(of: Payee(name: "Coop"))).jsonData)
        #expect((try? SyncCodec.envelope(good)) != nil)
        for (key, value) in [("tbl", "settings"), ("hlc", "001795342530000:00000:\(Self.device.uppercased())"), ("deleted", 0),
                             ("payload", NSNull()), ("publicId", "nope")] as [(String, Any)] {
            var envelope = good
            envelope[key] = value
            #expect(throws: SyncRowError.self, "\(key)") { try SyncCodec.envelope(envelope) }
        }
        #expect(throws: SyncRowError.self) { try SyncCodec.envelope("not an object") }
    }

    @Test("The envelope's deleted flag decides the delete fields (SPEC 5.5)")
    func deleteNormalised() throws {
        let hlc = try #require(HLC(wall: 1_795_342_530_250, counter: 0, deviceID: Self.device))
        var envelope = try json(SyncEnvelope(hlc: hlc, payload: SyncCodec.fields(of: Account(name: "A"))).jsonData)
        // Deleted with no deletedAt: the clock's wall time, to the second; the account's flag follows.
        envelope["deleted"] = true
        let deleted = try SyncCodec.envelope(envelope)
        #expect(deleted.payload.deletedAt == Date(timeIntervalSince1970: 1_795_342_530))
        #expect(deleted.payload["deleted"] == .bool(true))
        // Not deleted, though the payload says so: live.
        envelope["deleted"] = false
        var payload = try #require(envelope["payload"] as? [String: Any])
        payload["deletedAt"] = "2026-11-22 10:15:30"
        payload["deleted"] = true
        envelope["payload"] = payload
        let live = try SyncCodec.envelope(envelope)
        #expect(live.payload.deletedAt == nil && live.payload["deleted"] == .bool(false) && !live.deleted)
    }

    @Test("A reference to a row that isn't there is a missing reference")
    func missingReference() throws {
        let context = try store()
        let payload = try transactionPayload()
        let fields = try SyncCodec.fields(table: "transactions", publicId: "?", payload)
        let uuid = try #require(fields.publicId)
        let row = try #require(SyncCodec.insertRow(table: "transactions", uuid: uuid, into: context))
        #expect(throws: SyncRowError.missingReference(table: "transactions", publicId: payload["publicId"] as! String,
                                                      field: "accountPublicId", target: "accounts")) {
            try SyncCodec.write(fields, into: row, refs: SyncReferences(context: context))
        }
    }
}

extension SyncedRow {
    var isSoftDeletedForTest: Bool { softDeletedAt != nil }
}

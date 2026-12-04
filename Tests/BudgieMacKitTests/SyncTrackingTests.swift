import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-067: sync fields on the models, and the save hook that marks local changes.
@MainActor
@Suite("S-067: sync tracking")
struct SyncTrackingTests {
    private final class Holder { var containers: [ModelContainer] = []; var trackers: [SyncTracker] = [] }
    private let holder = Holder()
    private let noticed = Date(timeIntervalSince1970: 1_795_342_530)

    /// A fresh store on disk, with the tracker on its main context, and sync on unless told otherwise.
    private func store(syncOn: Bool = true) throws -> ModelContext {
        let url = URL.temporaryDirectory.appending(path: "sync-\(UUID().uuidString).store")
        let container = try BudgieSchema.container(url: url)
        holder.containers.append(container)
        let context = container.mainContext
        let noticed = noticed
        holder.trackers.append(SyncTracker(context: context, now: { noticed }))
        if syncOn {
            let state = SyncState()
            state.enabled = true
            context.insert(state)
            try context.save()
        }
        return context
    }

    private func seed(_ context: ModelContext) throws -> (Account, BudgieMacKit.Category, Transaction) {
        let groceries = BudgieMacKit.Category(name: "Groceries")
        let current = Account(name: "Current")
        context.insert(groceries); context.insert(current)
        let shop = Transaction(account: current, payee: "Coop", amount: -12, category: groceries)
        context.insert(shop)
        context.insert(AccountReconciliation(account: current, date: Day.today, balance: 100))
        context.insert(ScheduledTransaction(account: current, payee: "Rent", amount: -500, rrule: "FREQ=MONTHLY"))
        try context.save()
        return (current, groceries, shop)
    }

    private var tracker: SyncTracker { holder.trackers.last! }

    /// Stands in for the sync engine: settles every row, as an engine write.
    private func settleAll(_ context: ModelContext) throws {
        try tracker.engineWrite(in: context) {
            for model in try context.fetch(FetchDescriptor<Account>()) { model.syncDirty = false; model.syncUnsealed = false }
            for model in try context.fetch(FetchDescriptor<BudgieMacKit.Category>()) { model.syncDirty = false; model.syncUnsealed = false }
            for model in try context.fetch(FetchDescriptor<Transaction>()) { model.syncDirty = false; model.syncUnsealed = false }
        }
    }

    private func records(_ context: ModelContext) throws -> [SyncDeletedRow] {
        try context.fetch(FetchDescriptor<SyncDeletedRow>())
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("A store from 1.2.4 opens with every row, and nothing dirty")
    func oldStoreOpens() throws {
        let fixture = try #require(Bundle.module.url(forResource: "BudgieMac-1.2.4", withExtension: "store", subdirectory: "Fixtures"))
        let url = URL.temporaryDirectory.appending(path: "old-\(UUID().uuidString).store")
        try FileManager.default.copyItem(at: fixture, to: url)
        let container = try BudgieSchema.container(url: url)
        let context = container.mainContext
        func count<T: PersistentModel>(_ type: T.Type) -> Int { (try? context.fetchCount(FetchDescriptor<T>())) ?? -1 }
        #expect(count(Account.self) == 3)
        #expect(count(BudgieMacKit.Category.self) == 4)
        #expect(count(Transaction.self) == 4)
        #expect(count(AccountReconciliation.self) == 1)
        #expect(count(ScheduledTransaction.self) == 1)
        #expect(count(Payee.self) == 1)
        #expect(count(Envelope.self) == 2)
        #expect(count(EnvelopeCategory.self) == 1)
        #expect(count(BudgetAllocation.self) == 1)
        #expect(count(BudgetTransfer.self) == 1)
        #expect(count(Preferences.self) == 1)
        #expect(count(ImportRule.self) == 1)
        #expect(count(SyncState.self) == 0)
        #expect(count(SyncDeletedRow.self) == 0)
        let transactions = try context.fetch(FetchDescriptor<Transaction>())
        #expect(transactions.contains { $0.bankText == "CORNER GROCER 123" && $0.category?.parent?.name == "Food" })
        #expect(try context.fetch(FetchDescriptor<Account>()).filter(\.softDeleted).map(\.name) == ["Old card"])
        let rows: [any SyncedRow] = try context.fetch(FetchDescriptor<Account>()) + context.fetch(FetchDescriptor<BudgieMacKit.Category>())
            + transactions + context.fetch(FetchDescriptor<EnvelopeCategory>()) + context.fetch(FetchDescriptor<BudgetTransfer>())
        #expect(rows.allSatisfy { !$0.syncDirty && !$0.syncUnsealed && $0.syncHLC == nil && $0.syncDigest == nil })
    }

    @Test("Nothing is marked while sync is off")
    func offTracksNothing() throws {
        let context = try store(syncOn: false)
        let (current, _, shop) = try seed(context)
        shop.amount = -13
        context.delete(current)
        try context.save()
        #expect(try context.fetch(FetchDescriptor<Transaction>()).allSatisfy { !$0.syncDirty })
        #expect(try records(context).isEmpty)
    }

    @Test("Adding a row makes it dirty and unsealed, with the time it was noticed")
    func insertMarks() throws {
        let context = try store()
        let (current, groceries, shop) = try seed(context)
        for row in [current, groceries, shop] as [any SyncedRow] {
            #expect(row.syncDirty && row.syncUnsealed)
            #expect(row.syncEditedAt == noticed)
            #expect(row.syncDigest != nil)
        }
    }

    @Test("Editing a row marks it; a row whose payload didn't change is left alone")
    func editMarks() throws {
        let context = try store()
        let (current, groceries, shop) = try seed(context)
        try settleAll(context)
        // Adding a transaction "changes" its account and category (inverse relationships).
        context.insert(Transaction(account: current, payee: "Bakery", amount: -3, category: groceries))
        // Setting a field to the value it has is reported as a change too.
        shop.payee = "Coop"
        try context.save()
        #expect(!current.syncDirty && !groceries.syncDirty && !shop.syncDirty)
        shop.amount = -13
        try context.save()
        #expect(shop.syncDirty && shop.syncUnsealed)
        #expect(!current.syncDirty)
    }

    @Test("An edit made while a push is in flight keeps the row dirty after the acknowledgement")
    func editDuringPush() throws {
        let context = try store()
        let (_, groceries, shop) = try seed(context)
        let hlc = "001795342530000:00000:3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
        // The engine seals both rows and pushes them.
        let rows: [any SyncedRow] = [shop, groceries]
        try tracker.engineWrite(in: context) { for row in rows { SyncMarks.seal(row, hlc: hlc) } }
        #expect(!shop.syncUnsealed && shop.syncDirty && shop.syncHLC == hlc)
        // While the push is in flight, the user edits the transaction.
        shop.notes = "Milk"
        try context.save()
        // The server stores both; the engine acknowledges.
        try tracker.engineWrite(in: context) { for row in rows { SyncMarks.acknowledge(row, pushedHLC: hlc) } }
        #expect(shop.syncDirty && shop.syncUnsealed)
        #expect(!groceries.syncDirty)
    }

    @Test("The engine's own writes are never taken for edits")
    func engineWritesIgnored() throws {
        let context = try store()
        let (_, _, shop) = try seed(context)
        try settleAll(context)
        // The user leaves an edit unsaved; then the engine applies a pull.
        let (other, _, _) = try seed(context)
        try tracker.engineWrite(in: context) { other.syncDirty = false; other.syncUnsealed = false }
        other.name = "Joint"
        try tracker.engineWrite(in: context) {
            shop.payee = "Co-op"
            context.insert(Payee(name: "Co-op"))
        }
        #expect(!context.hasChanges)
        let stored = ModelContext(context.container)
        #expect(try stored.fetch(FetchDescriptor<Transaction>()).first { $0.uuid == shop.uuid }?.syncDirty == false)
        #expect(try stored.fetch(FetchDescriptor<Payee>()).allSatisfy { !$0.syncDirty })
        // The user's own edit was saved first, and tracked.
        #expect(try stored.fetch(FetchDescriptor<Account>()).first { $0.uuid == other.uuid }?.syncDirty == true)
    }

    @Test("A hard delete leaves a deleted-row record with the full last payload")
    func hardDeleteRecord() throws {
        let context = try store()
        let (_, groceries, shop) = try seed(context)
        let hlc = "001795342530000:00000:3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
        shop.syncHLC = hlc
        let uuid = shop.uuid
        context.delete(shop)
        try context.save()
        let record = try #require(try records(context).first)
        #expect(record.tableName == "transactions" && record.uuid == uuid)
        #expect(record.syncHLC == hlc && record.syncDirty && record.syncUnsealed && record.syncEditedAt == noticed)
        let payload = try object(record.payload)
        #expect(payload["publicId"] as? String == uuid.uuidString.lowercased())
        #expect(payload["deletedAt"] as? String == "2026-11-22 10:15:30")
        #expect(payload["payee"] as? String == "Coop" && payload["amount"] as? Double == -12)
        #expect(payload["categoryPublicId"] as? String == groceries.uuid.uuidString.lowercased())
        #expect(payload["bankText"] == nil)
    }

    @Test("Deleting an account records it and every row the delete cascades to")
    func cascadeRecords() throws {
        let context = try store()
        let (current, _, _) = try seed(context)
        context.delete(current)
        try context.save()
        let tables = try records(context).map(\.tableName).sorted()
        #expect(tables == ["account_reconciliations", "accounts", "scheduled_transactions", "transactions"])
        let account = try #require(try records(context).first { $0.tableName == "accounts" })
        let payload = try object(account.payload)
        #expect(payload["deleted"] as? Bool == true && payload["deletedAt"] is String)
        #expect(payload["pendingReconcileBalance"] == nil && payload["pendingReconcileDate"] == nil)
        let transaction = try #require(try records(context).first { $0.tableName == "transactions" })
        #expect(try object(transaction.payload)["accountPublicId"] as? String == current.uuid.uuidString.lowercased())
    }

    @Test("A soft-deleted account or category sends deleted, with deletedAt")
    func softDelete() throws {
        let context = try store()
        let (current, groceries, _) = try seed(context)
        try settleAll(context)
        current.softDeleted = true
        groceries.softDeleted = true
        try context.save()
        #expect(current.syncDirty && groceries.syncDirty)
        #expect(try records(context).isEmpty)
        for row in [current, groceries] as [any SyncedRow] {
            let payload = try object(SyncPayload.data(row))
            #expect(payload["deleted"] as? Bool == true && payload["deletedAt"] as? String == "2026-11-22 10:15:30")
        }
        let live = try object(SyncPayload.data(Account(name: "Open")))
        #expect(live["deleted"] as? Bool == false && live["deletedAt"] is NSNull)
    }

    @Test("Undo of a delete brings the row back with the delete's clock, and drops the record")
    func undoDelete() throws {
        let context = try store()
        let (_, _, shop) = try seed(context)
        let hlc = "001795342530000:00000:3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
        shop.syncHLC = hlc
        try context.save()
        let deleted = TransactionDeletion.delete([shop], in: context)
        try context.save()
        #expect(try records(context).count == 1)
        let restored = TransactionDeletion.restore(deleted, in: context)
        try context.save()
        #expect(try records(context).isEmpty)
        let row = try #require(restored.first)
        #expect(row.syncHLC == hlc && row.syncDirty && row.syncUnsealed)
    }

    @Test("Deleting rows and adding them back in one save (Import Budgie Data) is an undelete")
    func replaceInOneSave() throws {
        let context = try store()
        let (_, _, shop) = try seed(context)
        let hlc = "001795342530000:00000:3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
        shop.syncHLC = hlc
        try context.save()
        let deleted = TransactionDeletion.delete([shop], in: context)
        let restored = TransactionDeletion.restore(deleted, in: context)
        try context.save()
        #expect(try records(context).isEmpty)
        #expect(restored.first?.syncHLC == hlc && restored.first?.syncDirty == true)
    }

    @Test("Every table's payload has the contract's fields, in order")
    func payloadFields() throws {
        let common = ["publicId", "createdAt", "updatedAt", "deletedAt"]
        let account = Account(name: "A"), category = BudgieMacKit.Category(name: "C"), envelope = Envelope(name: "E")
        let expected: [(any SyncedRow, [String])] = [
            (account, ["name", "number", "type", "balance", "currency", "notes", "interestRate", "creditLimit", "deleted"]),
            (category, ["parentPublicId", "name", "expenseType", "deleted"]),
            (envelope, ["name", "active", "sortOrder"]),
            (Transaction(account: account, payee: "P", amount: 1), ["accountPublicId", "categoryPublicId", "date", "payee", "amount", "notes", "cleared", "reconciled", "transferTransactionPublicId"]),
            (AccountReconciliation(account: account, date: Day.today, balance: 1), ["accountPublicId", "date", "balance", "notes"]),
            (ScheduledTransaction(account: account, payee: "P", amount: 1, rrule: "FREQ=MONTHLY"), ["accountPublicId", "categoryPublicId", "payee", "amount", "rrule", "nextDueDate", "autoPost", "daysInAdvance", "notes", "active", "transferToAccountPublicId"]),
            (Payee(name: "P"), ["name", "categoryPublicId", "amount"]),
            (EnvelopeCategory(envelope: envelope, category: category), ["envelopePublicId", "categoryPublicId"]),
            (BudgetAllocation(envelope: envelope, month: "2026-12", assigned: 1), ["envelopePublicId", "month", "assigned"]),
            (BudgetTransfer(from: envelope, to: envelope, month: "2026-12", amount: 1), ["fromEnvelopePublicId", "toEnvelopePublicId", "month", "amount", "notes"]),
        ]
        #expect(Set(expected.map { type(of: $0.0).syncTable }).count == 10)
        for (row, fields) in expected {
            guard case .object(let pairs) = SyncPayload.object(row) else { Issue.record("not an object"); continue }
            #expect(pairs.map(\.0) == common + fields, "\(type(of: row).syncTable)")
        }
    }

    @Test("The sync state keeps the device, server, cursor, last sync, last error and consent")
    func syncStateRoundTrip() throws {
        let url = URL.temporaryDirectory.appending(path: "state-\(UUID().uuidString).store")
        do {
            let container = try BudgieSchema.container(url: url)
            let context = container.mainContext
            let state = SyncState()
            state.enabled = true
            state.deviceID = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
            state.serverURL = "https://budgie-sync-staging.mark-fairhurst.workers.dev"
            state.cursor = "0"
            state.lastSyncedAt = noticed
            state.lastError = "offline"
            state.consentAt = noticed
            state.consentAppVersion = "1.3.0"
            context.insert(state)
            try context.save()
        }
        let container = try BudgieSchema.container(url: url)
        let state = try #require(SyncState.current(in: container.mainContext))
        #expect(state.enabled && state.deviceID == "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47" && state.cursor == "0")
        #expect(state.serverURL?.hasPrefix("https://") == true && state.lastSyncedAt == noticed && state.lastError == "offline")
        #expect(state.consentAt == noticed && state.consentAppVersion == "1.3.0")
        #expect(!Schema([SyncState.self]).entities.flatMap(\.attributes).contains { $0.name.lowercased().contains("token") })
    }
}

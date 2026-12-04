import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

// S-066 spike: how BudgieMac can notice every insert, edit and delete of the
// 10 synced models, so nothing is left out of a sync. Two ways are measured on
// a store in /tmp:
//
// A. A save hook: `ModelContext.willSave` (models still readable) and
//    `ModelContext.didSave` (identifiers only).
// B. SwiftData history: `fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())`.
//
// Each test records what a way reports and checks it. The findings are written
// up in docs/STORIES.md under S-066.

/// The synced table and uuid of a model, or nil for Mac-only models.
@MainActor
private func syncKey(_ model: any PersistentModel) -> String? {
    switch model {
    case let row as Account: "accounts/\(row.uuid)"
    case let row as BudgieMacKit.Category: "categories/\(row.uuid)"
    case let row as Transaction: "transactions/\(row.uuid)"
    case let row as AccountReconciliation: "account_reconciliations/\(row.uuid)"
    case let row as ScheduledTransaction: "scheduled_transactions/\(row.uuid)"
    case let row as Payee: "payees/\(row.uuid)"
    case let row as Envelope: "envelopes/\(row.uuid)"
    case let row as EnvelopeCategory: "envelope_categories/\(row.uuid)"
    case let row as BudgetAllocation: "budget_allocations/\(row.uuid)"
    case let row as BudgetTransfer: "budget_transfers/\(row.uuid)"
    default: nil
    }
}

/// A stand-in for a deleted row's last payload: enough to show the row was
/// still readable when the hook ran.
@MainActor
private func payload(_ model: any PersistentModel) -> String {
    switch model {
    case let row as Transaction: "\(row.payee) \(row.amount) account=\(row.account?.uuid.uuidString ?? "nil")"
    case let row as Account: row.name
    case let row as BudgieMacKit.Category: row.name
    case let row as Payee: row.name
    case let row as AccountReconciliation: "\(row.balance)"
    case let row as ScheduledTransaction: row.payee
    case let row as Envelope: row.name
    case let row as EnvelopeCategory: row.category?.name ?? "nil"
    case let row as BudgetAllocation: "\(row.month) \(row.assigned)"
    case let row as BudgetTransfer: "\(row.month) \(row.amount)"
    default: "?"
    }
}

/// Way A: records what `willSave` and `didSave` report for one context.
@MainActor
private final class SaveHook {
    var inserted: Set<String> = []
    var changed: Set<String> = []
    var deleted: Set<String> = []
    /// Payloads read from deleted models during `willSave`.
    var deletedPayloads: [String: String] = [:]
    /// Identifiers `didSave` reported as deleted.
    var didSaveDeleted = 0
    var saves = 0
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    init(_ context: ModelContext, processPendingChanges: Bool = false) {
        tokens.append(NotificationCenter.default.addObserver(
            forName: ModelContext.willSave, object: context, queue: nil
        ) { [weak self] note in
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated {
                guard let self, let context = note.object as? ModelContext else { return }
                if processPendingChanges { context.processPendingChanges() }
                self.saves += 1
                for model in context.insertedModelsArray { if let key = syncKey(model) { self.inserted.insert(key) } }
                for model in context.changedModelsArray { if let key = syncKey(model) { self.changed.insert(key) } }
                for model in context.deletedModelsArray {
                    if let key = syncKey(model) {
                        self.deleted.insert(key)
                        self.deletedPayloads[key] = payload(model)
                    }
                }
            }
        })
        tokens.append(NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: context, queue: nil
        ) { [weak self] note in
            let ids = note.userInfo?[ModelContext.NotificationKey.deletedIdentifiers.rawValue] as? [PersistentIdentifier] ?? []
            MainActor.assumeIsolated { self?.didSaveDeleted += ids.count }
        })
    }

    func reset() {
        inserted = []; changed = []; deleted = []; deletedPayloads = [:]; didSaveDeleted = 0; saves = 0
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

/// Way B: what history reports since a token, by entity name.
private struct HistoryReport {
    var inserts: [String: Int] = [:]
    var updates: [String: Int] = [:]
    var deletes: [String: Int] = [:]
    var authors: Set<String> = []
}

@MainActor
private func history(in context: ModelContext, after token: DefaultHistoryToken?) throws -> (HistoryReport, DefaultHistoryToken?) {
    var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
    if let token { descriptor.predicate = #Predicate { $0.token > token } }
    let transactions = try context.fetchHistory(descriptor)
    var report = HistoryReport()
    for transaction in transactions {
        if let author = transaction.author { report.authors.insert(author) }
        for change in transaction.changes {
            switch change {
            case .insert(let insert): report.inserts[insert.changedPersistentIdentifier.entityName, default: 0] += 1
            case .update(let update): report.updates[update.changedPersistentIdentifier.entityName, default: 0] += 1
            case .delete(let delete): report.deletes[delete.changedPersistentIdentifier.entityName, default: 0] += 1
            @unknown default: break
            }
        }
    }
    return (report, transactions.last?.token ?? token)
}

@MainActor
@Suite("S-066 spike: change tracking")
struct SyncChangeTrackingSpikeTests {
    private final class Containers { var all: [ModelContainer] = [] }
    private let containers = Containers()

    /// A fresh store on disk, as the app opens it (history needs a store file).
    private func store() throws -> ModelContext {
        let url = URL.temporaryDirectory.appending(path: "spike-\(UUID().uuidString).store")
        let container = try BudgieSchema.container(url: url)
        containers.all.append(container)
        return container.mainContext
    }

    /// An account with two transactions (one a transfer half), a reconciliation and a schedule.
    private func seed(_ context: ModelContext) throws -> (Account, Account, BudgieMacKit.Category) {
        let groceries = BudgieMacKit.Category(name: "Groceries")
        let current = Account(name: "Current")
        let savings = Account(name: "Savings")
        context.insert(groceries); context.insert(current); context.insert(savings)
        let shop = Transaction(account: current, payee: "Coop", amount: -12, category: groceries)
        let out = Transaction(account: current, payee: "Savings", amount: -50)
        let into = Transaction(account: savings, payee: "Current", amount: 50)
        out.transferUUID = into.uuid; into.transferUUID = out.uuid
        for row in [shop, out, into] { context.insert(row) }
        context.insert(AccountReconciliation(account: current, date: Day.today, balance: 100))
        context.insert(ScheduledTransaction(account: current, payee: "Rent", amount: -500, rrule: "FREQ=MONTHLY"))
        context.insert(Payee(name: "Coop", category: groceries))
        try context.save()
        return (current, savings, groceries)
    }

    @Test("Save hook: inserts and edits, with the row's uuid")
    func hookInsertsAndEdits() throws {
        let context = try store()
        let hook = SaveHook(context)
        let (current, _, _) = try seed(context)
        #expect(hook.inserted.count == 9)
        #expect(hook.inserted.contains("accounts/\(current.uuid)"))
        hook.reset()
        current.name = "Everyday"
        try context.save()
        #expect(hook.changed == ["accounts/\(current.uuid)"])
    }

    @Test("Save hook: a hard delete cascades; does willSave see the cascaded rows?")
    func hookCascade() throws {
        let context = try store()
        let hook = SaveHook(context)
        let (current, _, _) = try seed(context)
        hook.reset()
        context.delete(current)
        try context.save()
        // Recorded, not assumed: the account, its 2 transactions, its
        // reconciliation and its schedule.
        print("S-066 cascade, willSave deleted:", hook.deleted.sorted(), "didSave deleted ids:", hook.didSaveDeleted,
              "changed:", hook.changed.sorted())
        #expect(hook.deleted.contains("accounts/\(current.uuid)"))
        #expect(hook.didSaveDeleted == 5)
    }

    @Test("Save hook: processPendingChanges in willSave brings in the cascade, readable")
    func hookCascadeProcessed() throws {
        let context = try store()
        let hook = SaveHook(context, processPendingChanges: true)
        let (current, _, _) = try seed(context)
        hook.reset()
        context.delete(current)
        try context.save()
        print("S-066 cascade after processPendingChanges:", hook.deleted.sorted(), hook.deletedPayloads)
        #expect(hook.deleted.count == 5)
        #expect(hook.deletedPayloads.values.contains { $0.hasPrefix("Coop -12") })
    }

    @Test("Save hook: a nullify delete rule changes the rows that pointed at it")
    func hookNullify() throws {
        let context = try store()
        let hook = SaveHook(context, processPendingChanges: true)
        let (_, _, groceries) = try seed(context)
        hook.reset()
        context.delete(groceries)
        try context.save()
        // Payee.category has no inverse, so the payee is not changed and still
        // points at the deleted category: reading `payee.category` now traps
        // ("model instance was invalidated"). Categories must stay soft deleted.
        print("S-066 nullify, changed:", hook.changed.sorted())
        #expect(!hook.changed.contains { $0.hasPrefix("payees/") })
        #expect(hook.deleted == ["categories/\(groceries.uuid)"])
        // The transaction and the payee lost their category: they must be sent too.
        #expect(hook.changed.contains { $0.hasPrefix("transactions/") })
    }

    @Test("Save hook: a change left for autosave is reported at the next save")
    func hookAutosave() async throws {
        let context = try store()
        #expect(context.autosaveEnabled)
        let hook = SaveHook(context)
        context.insert(Payee(name: "Autosaved"))
        // Autosave does not run in a test process (it needs the app's run
        // loop), so this only shows nothing is lost: the next save reports it.
        try await Task.sleep(for: .milliseconds(500))
        print("S-066 autosave saves before an explicit save:", hook.saves)
        try context.save()
        #expect(hook.inserted.contains { $0.hasPrefix("payees/") })
    }

    @Test("Save hook: Undo of a delete re-inserts the same uuid")
    func hookUndoDelete() throws {
        let context = try store()
        let hook = SaveHook(context, processPendingChanges: true)
        let (current, _, _) = try seed(context)
        let shop = try #require(current.transactions.first { $0.payee == "Coop" })
        let uuid = shop.uuid
        hook.reset()
        let records = TransactionDeletion.delete([shop], in: context)
        try context.save()
        #expect(hook.deleted == ["transactions/\(uuid)"])
        hook.reset()
        _ = TransactionDeletion.restore(records, in: context)
        try context.save()
        // Sync must treat this as an undelete of the same row (new HLC), not a new row.
        #expect(hook.inserted == ["transactions/\(uuid)"])
    }

    @Test("Save hook: the engine's own context is told apart from the app's")
    func hookEngineContext() throws {
        let context = try store()
        let hook = SaveHook(context)
        let engine = ModelContext(context.container)
        engine.autosaveEnabled = false
        engine.insert(Payee(name: "From the server"))
        try engine.save()
        // The hook observes only the app's context.
        #expect(hook.inserted.isEmpty)
    }

    @Test("Save hook: writes made in willSave go into the same save, without a second save")
    func hookWritesInWillSave() throws {
        let url = URL.temporaryDirectory.appending(path: "spike-\(UUID().uuidString).store")
        let marked = Date(timeIntervalSince1970: 1_000_000)
        var deletedUUIDs: [UUID] = []
        do {
            let container = try BudgieSchema.container(url: url)
            let context = container.mainContext
            let (current, _, _) = try seed(context)
            var saves = 0
            let token = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: context, queue: nil) { note in
                nonisolated(unsafe) let note = note
                MainActor.assumeIsolated {
                    guard let context = note.object as? ModelContext else { return }
                    saves += 1
                    // Stand-ins for S-067: mark changed rows (updatedAt) and
                    // record each deleted row as a new model (a Payee here).
                    for case let row as Transaction in context.changedModelsArray { row.updatedAt = marked }
                    for model in context.deletedModelsArray {
                        if let key = syncKey(model) { context.insert(Payee(name: "deleted \(key)")) }
                    }
                }
            }
            defer { NotificationCenter.default.removeObserver(token) }
            let shop = try #require(current.transactions.first { $0.payee == "Coop" })
            shop.amount = -13
            let out = try #require(current.transactions.first { $0.payee == "Savings" })
            deletedUUIDs.append(out.uuid)
            context.delete(out)
            try context.save()
            #expect(saves == 1)
            #expect(!context.hasChanges)
        }
        // Reopen: the writes made during willSave were saved.
        let container = try BudgieSchema.container(url: url)
        containers.all.append(container)
        let context = container.mainContext
        let shop = try #require(try context.fetch(FetchDescriptor<Transaction>()).first { $0.payee == "Coop" })
        #expect(shop.amount == -13)
        #expect(shop.updatedAt == marked)
        let names = try context.fetch(FetchDescriptor<Payee>()).map(\.name)
        #expect(names.contains("deleted transactions/\(deletedUUIDs[0])"))
    }

    @Test("History: inserts, edits and cascaded deletes, with the author")
    func historyReport() throws {
        let context = try store()
        let (_, start) = try history(in: context, after: nil)
        let (current, _, _) = try seed(context)
        let (inserted, afterSeed) = try history(in: context, after: start)
        print("S-066 history inserts:", inserted.inserts)
        #expect(inserted.inserts.values.reduce(0, +) == 9)

        context.author = "app"
        context.delete(current)
        try context.save()
        let (deleted, _) = try history(in: context, after: afterSeed)
        print("S-066 history deletes:", deleted.deletes, "updates:", deleted.updates, "authors:", deleted.authors)
        #expect(deleted.deletes.values.reduce(0, +) == 5)
        #expect(deleted.authors == ["app"])
    }

    @Test("History: a delete keeps no field values unless marked preserveValueOnDeletion")
    func historyTombstone() throws {
        let context = try store()
        let (_, start) = try history(in: context, after: nil)
        let payee = Payee(name: "Gone")
        context.insert(payee)
        try context.save()
        context.delete(payee)
        try context.save()
        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
        if let start { descriptor.predicate = #Predicate { $0.token > start } }
        var tombstoneUUID: UUID?
        var sawDelete = false
        for transaction in try context.fetchHistory(descriptor) {
            for case .delete(let delete) in transaction.changes {
                sawDelete = true
                if let typed = delete as? DefaultHistoryDelete<Payee> {
                    tombstoneUUID = typed.tombstone[\.uuid] as? UUID
                }
            }
        }
        #expect(sawDelete)
        // No attribute is preserved today, so history alone can't say which
        // uuid was deleted, let alone the row's last payload.
        print("S-066 tombstone uuid:", tombstoneUUID as Any)
        #expect(tombstoneUUID == nil)
    }
}

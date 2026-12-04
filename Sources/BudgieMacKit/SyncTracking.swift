import CryptoKit
import Foundation
import SwiftData

// S-067: what sync remembers on this Mac (contract: ../budgie/sync-server/contract/SPEC.md).
//
// Each of the ten synced models carries its own bookkeeping (Schema.swift):
//   syncHLC       the clock of the row's current version (SPEC 7). nil = never sealed or synced.
//   syncDirty     holds a local version the server has not acknowledged (SPEC 8.3).
//   syncUnsealed  edited since syncHLC was stamped. Kept apart from syncDirty so an
//                 edit made while a push is in flight is not acknowledged away.
//   syncEditedAt  when this Mac noticed the edit: the `edit` time of the seal rule
//                 (SPEC 7.3 step 1; BudgieMac's `updatedAt` is not reliable).
//   syncDigest    a hash of the payload last recorded (marked dirty, applied or
//                 started). SwiftData reports a row as changed when only an inverse
//                 relationship moved (adding a transaction "changes" its account) or
//                 a field was set to the value it had; a change whose payload hashes
//                 the same is not an edit, and pushing it with a new clock could
//                 overwrite another device's real edit.
//
// `SyncTracker` watches the app's main context and, while sync is on, marks every
// row the user adds, edits or deletes. The sync engine writes through the same
// main context, inside `SyncTracker.engineWrite`, so its writes are never taken
// for local edits. (It can't use a context of its own: the main context does not
// pick up another context's saves, and its next save writes its stale copy of
// the sync fields back over the engine's.)
// BudgieMac hard-deletes rows; a deleted row leaves a `SyncDeletedRow` with its
// last full payload, which is what SPEC 5.5 needs to send the delete.

/// The one row of sync settings and progress. The device token is in the Keychain, never here.
@Model
public final class SyncState {
    /// Off until the user turns sync on; nothing is tracked while off.
    public var enabled: Bool = false
    public var deviceID: String?
    public var serverURL: String?
    /// nil until Start or Join sets "0" (SPEC 11.1).
    public var cursor: String?
    public var lastSyncedAt: Date?
    public var lastError: String?
    public var consentAt: Date?
    public var consentAppVersion: String?
    public var createdAt: Date = Date.now

    public init() {}

    public static func current(in context: ModelContext) -> SyncState? {
        var descriptor = FetchDescriptor<SyncState>(sortBy: [SortDescriptor(\.createdAt)])
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }
}

/// A synced row this Mac deleted: the delete still has to reach the server (SPEC 5.5).
@Model
public final class SyncDeletedRow {
    /// The SPEC `tbl` name: "transactions", "accounts", ...
    public var tableName: String = ""
    public var uuid: UUID = UUID()
    public var syncHLC: String?
    public var syncDirty: Bool = true
    public var syncUnsealed: Bool = true
    public var syncEditedAt: Date?
    /// The row's full payload as JSON text, with `deletedAt` set.
    public var payload: Data = Data()
    public var createdAt: Date = Date.now

    public init(tableName: String, uuid: UUID, hlc: String?, editedAt: Date, payload: Data) {
        self.tableName = tableName
        self.uuid = uuid
        self.syncHLC = hlc
        self.syncEditedAt = editedAt
        self.payload = payload
    }
}

/// A model that syncs: one of the ten tables of SPEC 5.3.
protocol SyncedRow: PersistentModel {
    /// The SPEC `tbl` name.
    static var syncTable: String { get }
    var uuid: UUID { get }
    var createdAt: Date { get }
    var updatedAt: Date? { get }
    var syncHLC: String? { get set }
    var syncDirty: Bool { get set }
    var syncUnsealed: Bool { get set }
    var syncEditedAt: Date? { get set }
    var syncDigest: String? { get set }
    /// Accounts and categories are soft deleted (`deleted` in their payload).
    var isSoftDeleted: Bool { get }
    /// The table's fields after the four common ones, in `tables.json` order.
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)]
}

extension SyncedRow {
    var isSoftDeleted: Bool { false }
}

enum SyncPayload {
    typealias JSON = BudgieExport.JSON

    static func ref(_ uuid: UUID?) -> JSON { uuid.map { .string(BudgieExport.id($0)) } ?? .null }
    static func day(_ date: Date?) -> JSON { date.map { .string(Day.string($0)) } ?? .null }
    static func number(_ value: Decimal?) -> JSON { value.map(JSON.number) ?? .null }
    static func text(_ value: String?) -> JSON { value.map(JSON.string) ?? .null }

    /// The row's payload (SPEC 5). A live row is deleted only if soft deleted;
    /// `deletedAt` is set exactly when it is (SPEC 5.5).
    static func object(_ row: any SyncedRow, deletedAt: Date? = nil) -> JSON {
        let deleted = deletedAt != nil || row.isSoftDeleted
        let stamp = deletedAt ?? (row.isSoftDeleted ? (row.syncEditedAt ?? row.updatedAt ?? row.createdAt) : nil)
        return .object([
            ("publicId", .string(BudgieExport.id(row.uuid))),
            ("createdAt", .string(BudgieExport.timestamp(row.createdAt))),
            ("updatedAt", row.updatedAt.map { .string(BudgieExport.timestamp($0)) } ?? .null),
            ("deletedAt", stamp.map { .string(BudgieExport.timestamp($0)) } ?? .null),
        ] + row.syncFields(deleted: deleted))
    }

    static func data(_ row: any SyncedRow, deletedAt: Date? = nil) -> Data {
        Data(object(row, deletedAt: deletedAt).text.utf8)
    }

    static func digest(_ row: any SyncedRow) -> String {
        SHA256.hash(data: data(row)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension Account: SyncedRow {
    static var syncTable: String { "accounts" }
    var isSoftDeleted: Bool { softDeleted }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("name", .string(name)), ("number", SyncPayload.text(number)), ("type", .string(typeRaw)),
         ("balance", .number(openingBalance)), ("currency", .string(currency)), ("notes", SyncPayload.text(notes)),
         ("interestRate", SyncPayload.number(interestRate)), ("creditLimit", SyncPayload.number(creditLimit)),
         ("deleted", .bool(deleted))]
    }
}

extension Category: SyncedRow {
    static var syncTable: String { "categories" }
    var isSoftDeleted: Bool { softDeleted }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("parentPublicId", SyncPayload.ref(parent?.uuid)), ("name", .string(name)), ("expenseType", .string(kindRaw)),
         ("deleted", .bool(deleted))]
    }
}

extension Envelope: SyncedRow {
    static var syncTable: String { "envelopes" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("name", .string(name)), ("active", .bool(active)), ("sortOrder", .number(Decimal(sortOrder)))]
    }
}

extension Transaction: SyncedRow {
    static var syncTable: String { "transactions" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("accountPublicId", SyncPayload.ref(account?.uuid)), ("categoryPublicId", SyncPayload.ref(category?.uuid)),
         ("date", SyncPayload.day(date)), ("payee", .string(payee)), ("amount", .number(amount)),
         ("notes", SyncPayload.text(notes)), ("cleared", .bool(cleared)), ("reconciled", .bool(reconciled)),
         ("transferTransactionPublicId", SyncPayload.ref(transferUUID))]
    }
}

extension AccountReconciliation: SyncedRow {
    static var syncTable: String { "account_reconciliations" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("accountPublicId", SyncPayload.ref(account?.uuid)), ("date", SyncPayload.day(date)),
         ("balance", .number(balance)), ("notes", SyncPayload.text(notes))]
    }
}

extension ScheduledTransaction: SyncedRow {
    static var syncTable: String { "scheduled_transactions" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("accountPublicId", SyncPayload.ref(account?.uuid)), ("categoryPublicId", SyncPayload.ref(category?.uuid)),
         ("payee", .string(payee)), ("amount", .number(amount)), ("rrule", .string(rrule)),
         ("nextDueDate", SyncPayload.day(nextDueDate)), ("autoPost", .bool(autoPost)),
         ("daysInAdvance", daysInAdvance.map { .number(Decimal($0)) } ?? .null), ("notes", SyncPayload.text(notes)),
         ("active", .bool(active)), ("transferToAccountPublicId", SyncPayload.ref(transferToAccount?.uuid))]
    }
}

extension Payee: SyncedRow {
    static var syncTable: String { "payees" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("name", .string(name)), ("categoryPublicId", SyncPayload.ref(category?.uuid)), ("amount", SyncPayload.number(amount))]
    }
}

extension EnvelopeCategory: SyncedRow {
    static var syncTable: String { "envelope_categories" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("envelopePublicId", SyncPayload.ref(envelope?.uuid)), ("categoryPublicId", SyncPayload.ref(category?.uuid))]
    }
}

extension BudgetAllocation: SyncedRow {
    static var syncTable: String { "budget_allocations" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("envelopePublicId", SyncPayload.ref(envelope?.uuid)), ("month", .string(month)), ("assigned", .number(assigned))]
    }
}

extension BudgetTransfer: SyncedRow {
    static var syncTable: String { "budget_transfers" }
    func syncFields(deleted: Bool) -> [(String, BudgieExport.JSON)] {
        [("fromEnvelopePublicId", SyncPayload.ref(fromEnvelope?.uuid)), ("toEnvelopePublicId", SyncPayload.ref(toEnvelope?.uuid)),
         ("month", .string(month)), ("amount", .number(amount)), ("notes", SyncPayload.text(notes))]
    }
}

/// Marks local changes for sync as the main context saves (S-066 chose a save hook).
/// Keep it alive as long as the context; it stops watching when released.
@MainActor
public final class SyncTracker {
    private let now: () -> Date
    private var paused = false
    nonisolated(unsafe) private var token: NSObjectProtocol?

    public init(context: ModelContext, now: @escaping () -> Date = { .now }) {
        self.now = now
        token = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: context, queue: nil) { [weak self] note in
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated {
                guard let self, let context = note.object as? ModelContext else { return }
                self.record(in: context)
            }
        }
    }

    deinit {
        if let token { NotificationCenter.default.removeObserver(token) }
    }

    /// Runs the sync engine's writes on `context` (the main context) and saves
    /// them in one save that is not tracked. Changes the user left unsaved are
    /// saved, and tracked, first. If `body` or the save fails, only the
    /// engine's writes are rolled back.
    public func engineWrite<T>(in context: ModelContext, _ body: () throws -> T) throws -> T {
        if context.hasChanges { try context.save() }
        paused = true
        defer { paused = false }
        do {
            let result = try body()
            try context.save()
            return result
        } catch {
            context.rollback()
            throw error
        }
    }

    /// Runs inside `willSave`: what it writes goes into the same save.
    func record(in context: ModelContext) {
        guard !paused, SyncState.current(in: context)?.enabled == true else { return }
        let now = now()
        let inserted = context.insertedModelsArray.compactMap { $0 as? any SyncedRow }
        let deleted = context.deletedModelsArray.compactMap { $0 as? any SyncedRow }
        let insertedIDs = Set(inserted.map(\.persistentModelID))
        let deletedIDs = Set(deleted.map(\.persistentModelID))

        // Deletes first, so a row deleted and inserted again in the same save
        // (Import Budgie Data over the same ids) comes back as an undelete.
        var records: [String: SyncDeletedRow] = [:]
        let uuids = (inserted + deleted).map(\.uuid)
        let existing = (try? context.fetch(FetchDescriptor<SyncDeletedRow>(predicate: #Predicate { uuids.contains($0.uuid) }))) ?? []
        for record in existing { records["\(record.tableName)/\(record.uuid)"] = record }
        for row in deleted where !insertedIDs.contains(row.persistentModelID) {
            let key = "\(type(of: row).syncTable)/\(row.uuid)"
            let payload = SyncPayload.data(row, deletedAt: now)
            if let record = records[key] {
                record.syncHLC = max(record.syncHLC ?? "", row.syncHLC ?? "").nilIfEmpty
                record.syncDirty = true
                record.syncUnsealed = true
                record.syncEditedAt = now
                record.payload = payload
            } else {
                let record = SyncDeletedRow(tableName: type(of: row).syncTable, uuid: row.uuid, hlc: row.syncHLC, editedAt: now, payload: payload)
                context.insert(record)
                records[key] = record
            }
        }

        for row in inserted {
            // Undo of a delete, or a re-import: the row comes back with a clock
            // above its delete, so the undelete wins (SPEC 8.1).
            if let record = records["\(type(of: row).syncTable)/\(row.uuid)"] {
                row.syncHLC = max(record.syncHLC ?? "", row.syncHLC ?? "").nilIfEmpty
                context.delete(record)
            }
            mark(row, at: now)
        }

        for case let row as any SyncedRow in context.changedModelsArray
        where !insertedIDs.contains(row.persistentModelID) && !deletedIDs.contains(row.persistentModelID) {
            mark(row, at: now, onlyIfChanged: true)
        }
    }

    private func mark(_ row: any SyncedRow, at now: Date, onlyIfChanged: Bool = false) {
        let digest = SyncPayload.digest(row)
        if onlyIfChanged, digest == row.syncDigest { return }
        row.syncDirty = true
        row.syncUnsealed = true
        row.syncEditedAt = now
        row.syncDigest = digest
    }
}

/// The sync engine's bookkeeping writes. Make them inside `SyncTracker.engineWrite`,
/// so the tracker does not take them for edits.
enum SyncMarks {
    /// Stamps a new clock on a dirty, edited row: sealed, still dirty (SPEC 8.3).
    /// Working out the clock is the seal rule's job (SPEC 7.3).
    static func seal(_ row: any SyncedRow, hlc: String) {
        row.syncHLC = hlc
        row.syncUnsealed = false
    }

    /// The server stored the pushed version (or holds a newer one): clean,
    /// unless the row was edited or sealed again since (SPEC 8.3, 10.4).
    static func acknowledge(_ row: any SyncedRow, pushedHLC: String) {
        guard row.syncHLC == pushedHLC, !row.syncUnsealed else { return }
        row.syncDirty = false
    }

    static func acknowledge(_ record: SyncDeletedRow, pushedHLC: String) {
        guard record.syncHLC == pushedHLC, !record.syncUnsealed else { return }
        record.syncDirty = false
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

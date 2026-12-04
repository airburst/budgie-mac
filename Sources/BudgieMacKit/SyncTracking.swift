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
    /// The name this Mac was connected with (S-073), shown in Settings > Sync.
    public var deviceName: String?
    public var serverURL: String?
    /// nil until Start or Join sets "0" (SPEC 11.1).
    public var cursor: String?
    public var lastSyncedAt: Date?
    /// What went wrong last, as English for the log; the app picks its own words by `errorState`.
    public var lastError: String?
    /// S-076: the last sync's failure: a `SyncStatusState` raw value, nil after a sync that worked.
    public var errorState: String?
    /// The contract's error code (`revoked`, `daily_limit`...) or the engine's.
    public var errorCode: String?
    public var errorAt: Date?
    /// The server asked to wait until then (429, 503): no sync before.
    public var retryAt: Date?
    /// For "update needed": the format the server asked for.
    public var requiredFormat: Int?
    /// S-078: Stop Syncing on this Mac. Nothing syncs, but changes are still
    /// recorded, so they're sent when sync is turned back on.
    public var stopped: Bool = false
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

/// A model that syncs: one of the ten tables of SPEC 5.3. Each model's fields
/// are in SyncCodec.swift.
protocol SyncedRow: PersistentModel {
    /// The SPEC `tbl` name.
    static var syncTable: String { get }
    /// A new, empty row, for a row that arrives from the server.
    static func syncNew() -> Self
    var uuid: UUID { get set }
    var createdAt: Date { get set }
    var updatedAt: Date? { get set }
    var syncHLC: String? { get set }
    var syncDirty: Bool { get set }
    var syncUnsealed: Bool { get set }
    var syncEditedAt: Date? { get set }
    var syncDigest: String? { get set }
    /// When a soft-deleted account or category was deleted; nil for live rows and other tables.
    var softDeletedAt: Date? { get }
    /// Keeps `softDeletedAt` in step with a local soft delete or undelete.
    func noteSoftDelete(at now: Date)
    /// The table's own fields (not the four common ones, not `deleted`).
    func syncValues() -> [String: SyncValue]
    /// Writes a checked payload's own fields over the row (SyncCodec.write does the common ones).
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError)
}

extension SyncedRow {
    var softDeletedAt: Date? { nil }
    func noteSoftDelete(at now: Date) {}
}

/// A row's payload as JSON (SPEC 5), and the hash the tracker compares.
enum SyncPayload {
    static func object(_ row: any SyncedRow, deletedAt: Date? = nil) -> BudgieExport.JSON {
        SyncCodec.fields(of: row, deletedAt: deletedAt).json
    }

    static func data(_ row: any SyncedRow, deletedAt: Date? = nil) -> Data {
        SyncCodec.fields(of: row, deletedAt: deletedAt).jsonData
    }

    static func digest(_ row: any SyncedRow) -> String {
        SHA256.hash(data: data(row)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Marks local changes for sync as the main context saves (S-066 chose a save hook).
/// Keep it alive as long as the context; it stops watching when released.
@MainActor
public final class SyncTracker {
    private let now: () -> Date
    private var paused = false
    /// S-076: called after a save in which the tracker marked a change, so a sync follows.
    public var onChange: (() -> Void)?
    private var marked = false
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
        marked = false
        defer {
            if marked, let onChange {
                // After the save: a sync started now would see it.
                DispatchQueue.main.async { MainActor.assumeIsolated { onChange() } }
            }
        }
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
            marked = true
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
        row.noteSoftDelete(at: now)
        let digest = SyncPayload.digest(row)
        if onlyIfChanged, digest == row.syncDigest { return }
        row.syncDirty = true
        row.syncUnsealed = true
        row.syncEditedAt = now
        row.syncDigest = digest
        marked = true
    }
}

/// The sync engine's bookkeeping writes. Make them inside `SyncTracker.engineWrite`,
/// so the tracker does not take them for edits.
enum SyncMarks {
    /// Stamps a new clock on a row edited since its last stamp: sealed, still
    /// dirty (SPEC 7.3, 8.3). The edit time is when the tracker noticed the
    /// edit, or the clock if it didn't record one. Returns the new clock, or
    /// nil if the row needed no seal.
    @discardableResult
    static func seal(_ row: any SyncedRow, deviceID: String, nowMs: Int64) -> HLC? {
        guard row.syncUnsealed else { return nil }
        guard let hlc = HLC.seal(current: row.syncHLC, deviceID: deviceID, editMs: row.syncEditedAt.map(HLC.milliseconds) ?? nowMs) else { return nil }
        seal(row, hlc: hlc.text)
        return hlc
    }

    @discardableResult
    static func seal(_ record: SyncDeletedRow, deviceID: String, nowMs: Int64) -> HLC? {
        guard record.syncUnsealed else { return nil }
        guard let hlc = HLC.seal(current: record.syncHLC, deviceID: deviceID, editMs: record.syncEditedAt.map(HLC.milliseconds) ?? nowMs) else { return nil }
        record.syncHLC = hlc.text
        record.syncUnsealed = false
        return hlc
    }

    /// Stamps a given clock (tests, and the engine's own edits).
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

import Foundation
import SwiftData

// S-075: Join, a later app replacing its budget with the cloud's (SPEC 11.2),
// as Budgie's `src/services/sync/join.ts`.
//
// 1. Pull everything from cursor "0" with an empty push, held in memory.
//    Nothing here is written and nothing is ever pushed, so a failed request,
//    a newer format or an invalid envelope leaves this Mac as it was.
// 2. In one save: every local row loses its clock and dirty marks, so every
//    pulled version wins (SPEC 7.2). A row the cloud doesn't have is deleted,
//    with no deleted-row record: BudgieMac hard-deletes, and nothing of the old
//    data may ever be sent. A row it has is kept and overwritten by the pulled
//    version, so what only this Mac keeps (bank text, a reconciliation in
//    progress) stays with it. Then the pull is applied (natural keys as SPEC
//    8.10), account shortcuts and account order are remapped by id, import
//    rules are kept where their payee still exists, and the cursor is stored.
//    Any failure rolls all of it back.

extension SyncEngine {
    /// Joins this Mac to the cloud's budget. Throws `SyncStartError` (nothing
    /// sent, nothing changed), or the pull's or apply's error with this Mac's
    /// data as it was. Run a sync afterwards to push edits the apply made.
    @discardableResult
    public func join() async throws -> SyncRoundResult {
        guard let state = SyncState.current(in: context), state.consentAt != nil, state.enabled,
              let deviceID = state.deviceID, HLC.isDeviceID(deviceID) else { throw SyncStartError.notConnected }
        guard state.cursor == nil else { throw SyncStartError.alreadyStarted }

        // 1. Pull everything; push nothing.
        var result = SyncRoundResult()
        var cursor = "0"
        var pulled: [SyncEnvelope] = []
        var more = true
        while more {
            let response = try await transport(cursor, [])
            result.requests += 1
            if response.formatVersion > SyncContract.formatVersion { throw SyncEngineError.formatTooNew(response.formatVersion) }
            cursor = response.cursor
            pulled += response.pull
            more = response.more
            onProgress?(SyncProgress(received: pulled.count))
        }
        // An empty cloud has nothing to join: this Mac would lose its budget for nothing.
        if pulled.isEmpty { throw SyncStartError.cloudEmpty }
        guard SyncState.current(in: context)?.cursor == nil else { throw SyncStartError.alreadyStarted }
        let buffered = Self.buffer(pulled)

        // 2. Replace this Mac's data in one save.
        let applied = try tracker.engineWrite(in: context) { () throws -> [SyncEnvelope] in
            try SyncJoin.clear(keeping: Set(buffered.map { SyncJoin.key($0.tbl, $0.publicId) }), in: context)
            let applied = try apply(buffered, deviceID: deviceID)
            try SyncJoin.remapLocalData(in: context)
            let state = SyncState.current(in: context)
            state?.cursor = cursor
            state?.lastError = nil
            state?.lastSyncedAt = now()
            return applied
        }
        result.applied = applied.reduce(into: [:]) { $0[$1.tbl, default: 0] += 1 }
        result.cursor = cursor
        return result
    }
}

enum SyncJoin {
    static func key(_ table: String, _ id: UUID) -> String { "\(table)/\(id)" }

    /// Every local row loses its clock and marks; those the pull doesn't hold
    /// are deleted, after their kept children are taken off them so a cascade
    /// can't take those too. Deleted-row records go.
    static func clear(keeping pulled: Set<String>, in context: ModelContext) throws {
        let refs = SyncReferences(context: context)
        var leftovers: [any SyncedRow] = []
        for table in SyncTables.all {
            for row in refs.all(table: table.tbl) {
                if pulled.contains(key(table.tbl, row.uuid)) {
                    row.syncHLC = nil
                    row.syncDirty = false
                    row.syncUnsealed = false
                    row.syncEditedAt = nil
                } else {
                    leftovers.append(row)
                }
            }
        }
        let gone = Set(leftovers.map(\.persistentModelID))
        func kept(_ model: some PersistentModel) -> Bool { !gone.contains(model.persistentModelID) }
        for row in leftovers {
            if let account = row as? Account {
                for transaction in account.transactions where kept(transaction) { transaction.account = nil }
                for reconciliation in account.reconciliations where kept(reconciliation) { reconciliation.account = nil }
                for schedule in account.scheduledTransactions where kept(schedule) { schedule.account = nil }
            } else if let envelope = row as? Envelope {
                for link in envelope.categories where kept(link) { link.envelope = nil }
                for allocation in envelope.allocations where kept(allocation) { allocation.envelope = nil }
            }
        }
        for rule in try context.fetch(FetchDescriptor<ImportRule>()) {
            if let category = rule.category, !kept(category) { rule.category = nil }
        }
        for row in leftovers { context.delete(row) }
        for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) { context.delete(record) }
    }

    /// Account shortcuts and account order by id, dropping those whose account
    /// is gone; import rules whose payee is gone go too.
    static func remapLocalData(in context: ModelContext) throws {
        let accounts = Set(try context.fetch(FetchDescriptor<Account>()).filter { !$0.isDeleted }.map(\.uuid))
        let preferences = Preferences.current(in: context)
        let shortcuts = preferences.accountShortcuts
        if shortcuts.contains(where: { !accounts.contains($0.accountUUID) }) {
            preferences.accountShortcuts = shortcuts.filter { accounts.contains($0.accountUUID) }
        }
        let order = preferences.accountOrder
        if order.contains(where: { !accounts.contains($0) }) { preferences.accountOrder = order.filter { accounts.contains($0) } }

        let payees = Set(try context.fetch(FetchDescriptor<Payee>()).filter { !$0.isDeleted }.map(\.name))
        for rule in try context.fetch(FetchDescriptor<ImportRule>()) where !payees.contains(rule.payee) {
            context.delete(rule)
        }
    }
}

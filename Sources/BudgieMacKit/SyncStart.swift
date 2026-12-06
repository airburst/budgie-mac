import Foundation
import SwiftData

// S-074: Start, the first app of a user uploading its budget (SPEC 11.1), as
// Budgie's `src/services/sync/start.ts` and `unsent-references.ts`.
//
// 1. Refuse if the server already holds data for the user (`hasData` from
//    enrol, or a cursor-"0" probe with the token): that user Joins.
// 2. In one save (`prepare`): mark every live row dirty and unsealed; leave
//    every deleted row (soft-deleted accounts and categories, and the
//    deleted-row records) unsent, with no clock, unless a row being sent
//    refers to it, repeated until nothing more is added; check that every row
//    to send encodes, naming the first that doesn't; set the cursor to "0".
//    Every model has a `uuid`, so there are no ids to rewrite.
// 3. Run a sync cycle. An interrupted upload resumes on the next one: the
//    rows are still dirty and the cursor still "0".
//
// "Unsent" is a deleted row with no clock that isn't dirty. Every other
// deleted row has a clock (sealed for a push, or applied from a pull) or is
// dirty (deleted since, waiting for its push). Before every push the engine
// also sends any unsent row a row it pushes refers to (SPEC 11.1 step 4).

/// Why Start didn't run. Nothing was sent or changed.
public enum SyncStartError: Error, Equatable, CustomStringConvertible, Sendable {
    /// No consent, or this Mac isn't connected.
    case notConnected
    /// This Mac has already started or joined.
    case alreadyStarted
    /// The server already holds data for this user: Join instead.
    case serverHasData
    /// A row can't be sent; it is named.
    case invalidRow(SyncRowError)
    /// Join found nothing in the cloud: Start instead (S-075).
    case cloudEmpty

    public var description: String {
        switch self {
        case .notConnected: "sync is not set up"
        case .alreadyStarted: "sync has already started"
        case .serverHasData: "the server already holds data for this user: join instead"
        case .invalidRow(let error): error.description
        case .cloudEmpty: "the cloud is empty: start instead"
        }
    }
}

/// What Start's preparation did.
public struct SyncStartPreparation: Equatable, Sendable {
    /// Rows marked to send: live rows, and deleted rows they refer to.
    public var markedRows = 0
    /// Deleted rows left unsent on this Mac.
    public var unsentDeletedRows = 0
    /// Transfer halves whose other half was gone, kept as ordinary transactions.
    public var unlinkedTransfers = 0
}

@MainActor
public enum SyncStart {
    /// SPEC 11.1 step 1 with a token: a sync with cursor "0" and an empty
    /// push. Any row (or `more`) means the server holds data for the user. The
    /// server never returns the caller's own writes, so only ask this before
    /// this Mac has pushed anything.
    public static func serverHasData(transport: SyncTransport) async throws -> Bool {
        let response = try await transport("0", [])
        if response.formatVersion > SyncContract.formatVersion { throw SyncEngineError.formatTooNew(response.formatVersion) }
        return !response.pull.isEmpty || response.more
    }

    /// Start (SPEC 11.1). `hasData` is the enrol answer; nil asks the server.
    /// Throws `SyncStartError` (nothing changed) or the probe's error. Once the
    /// preparation is saved, the first cycle runs on `engine`; if it fails,
    /// its error is thrown and the next sync carries the upload on.
    @discardableResult
    public static func start(in context: ModelContext, tracker: SyncTracker, engine: SyncEngine, transport: SyncTransport,
                             hasData: Bool?, now: () -> Date = { .now }) async throws -> SyncRoundResult {
        guard let state = SyncState.current(in: context), state.consentAt != nil, state.enabled,
              let device = state.deviceID, HLC.isDeviceID(device) else { throw SyncStartError.notConnected }
        guard state.cursor == nil else { throw SyncStartError.alreadyStarted }
        let cloudHasData: Bool
        if let hasData { cloudHasData = hasData } else { cloudHasData = try await serverHasData(transport: transport) }
        if cloudHasData { throw SyncStartError.serverHasData }
        // The probe took time: check again that nothing else started meanwhile.
        guard SyncState.current(in: context)?.cursor == nil else { throw SyncStartError.alreadyStarted }
        try prepare(in: context, tracker: tracker, now: now())
        return try await engine.sync()
    }

    /// Step 2, in one save; if a row can't be sent, nothing is changed.
    @discardableResult
    public static func prepare(in context: ModelContext, tracker: SyncTracker, now: Date = .now) throws -> SyncStartPreparation {
        try tracker.engineWrite(in: context) { () throws -> SyncStartPreparation in
            var result = SyncStartPreparation()
            result.unlinkedTransfers = try unlinkLoneTransfers(in: context)
            let refs = SyncReferences(context: context)
            for table in SyncTables.all {
                for row in refs.all(table: table.tbl) {
                    if row.softDeletedAt == nil {
                        row.syncDirty = true
                        row.syncUnsealed = true
                        result.markedRows += 1
                    } else {
                        row.syncHLC = nil
                        row.syncDirty = false
                        row.syncUnsealed = false
                        result.unsentDeletedRows += 1
                    }
                    row.syncDigest = SyncPayload.digest(row)
                }
            }
            for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) {
                record.syncHLC = nil
                record.syncDirty = false
                record.syncUnsealed = false
                result.unsentDeletedRows += 1
            }
            let referenced = try includeUnsentReferences(in: context)
            result.markedRows += referenced
            result.unsentDeletedRows -= referenced
            try validate(in: context)
            let state = SyncState.current(in: context)
            state?.cursor = "0"
            state?.lastError = nil
            return result
        }
    }

    /// A transfer half whose other half is neither a row nor a deleted-row
    /// record (older imports kept the link to a half deleted in Budgie)
    /// can't be sent: SPEC 8.6 forbids a link to a missing row. It becomes an
    /// ordinary transaction; no amount or balance changes. Returns how many.
    static func unlinkLoneTransfers(in context: ModelContext) throws -> Int {
        let linked = try context.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.transferUUID != nil }))
        guard !linked.isEmpty else { return 0 }
        var known = Set(try context.fetch(FetchDescriptor<Transaction>()).map(\.uuid))
        for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) where record.tableName == "transactions" {
            known.insert(record.uuid)
        }
        var unlinked = 0
        for transaction in linked where !known.contains(transaction.transferUUID!) {
            transaction.transferUUID = nil
            unlinked += 1
        }
        return unlinked
    }

    /// Marks dirty (and unsealed, so it is sealed before the push) every
    /// unsent row a dirty row refers to, until the set is closed (a category's
    /// parent may refer to its own parent). Returns how many were marked.
    @discardableResult
    static func includeUnsentReferences(in context: ModelContext) throws -> Int {
        let refs = SyncReferences(context: context)
        var records: [String: SyncDeletedRow] = [:]
        for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) { records["\(record.tableName)/\(record.uuid)"] = record }
        var queue = try dirtyPayloads(in: context)
        var marked = 0
        while let fields = queue.popLast() {
            for field in SyncTables.table(fields.table)?.fields ?? [] {
                guard let target = field.references, let id = fields.uuid(field.name) else { continue }
                if let row = refs.find(table: target, id), row.softDeletedAt != nil, row.syncHLC == nil, !row.syncDirty {
                    row.syncDirty = true
                    row.syncUnsealed = true
                    queue.append(SyncCodec.fields(of: row))
                    marked += 1
                } else if let record = records["\(target)/\(id)"], record.syncHLC == nil, !record.syncDirty {
                    record.syncDirty = true
                    record.syncUnsealed = true
                    queue.append(try SyncCodec.fields(table: target, publicId: BudgieExport.id(id), data: record.payload))
                    marked += 1
                }
            }
        }
        return marked
    }

    /// Every row Start sends encodes to a valid envelope (the receiver's check,
    /// SPEC 8.7), and everything it refers to is sent too (SPEC 8.6). Throws
    /// `SyncStartError.invalidRow` naming the first row that fails.
    static func validate(in context: ModelContext) throws {
        let payloads = try dirtyPayloads(in: context)
        do throws(SyncRowError) {
            try check(payloads)
        } catch {
            throw SyncStartError.invalidRow(error)
        }
    }

    /// Every payload encodes for its table, and every reference points at a row among them.
    static func check(_ payloads: [SyncFields]) throws(SyncRowError) {
        var sent: Set<String> = []
        for fields in payloads { sent.insert("\(fields.table)/\(fields.publicId.map(BudgieExport.id) ?? "")") }
        for fields in payloads {
            let id = fields.publicId.map(BudgieExport.id) ?? "?"
            guard let object = try? JSONSerialization.jsonObject(with: fields.jsonData) as? [String: Any] else {
                throw SyncRowError.invalidEnvelope(table: fields.table, publicId: id, reason: "payload is not a JSON object")
            }
            _ = try SyncCodec.fields(table: fields.table, publicId: id, object)
            for field in SyncTables.table(fields.table)?.fields ?? [] {
                guard let target = field.references, let ref = fields.uuid(field.name) else { continue }
                if !sent.contains("\(target)/\(BudgieExport.id(ref))") {
                    throw SyncRowError.missingReference(table: fields.table, publicId: id, field: field.name, target: target)
                }
            }
        }
    }

    /// The payloads of every dirty row and dirty deleted-row record.
    private static func dirtyPayloads(in context: ModelContext) throws -> [SyncFields] {
        let (rows, records) = try SyncEngine.dirtyRows(in: context)
        var payloads = rows.map { SyncCodec.fields(of: $0) }
        for record in records {
            payloads.append(try SyncCodec.fields(table: record.tableName, publicId: BudgieExport.id(record.uuid), data: record.payload))
        }
        return payloads
    }
}

/// What a progress panel says while Start, Join or a sync runs, as Budgie's
/// `describeSyncProgress`.
public enum SyncProgressText {
    public enum Operation: Sendable { case start, join, sync }

    /// `progress` is nil until the first request is answered. `fraction` is
    /// nil while the end isn't known.
    public static func describe(_ operation: Operation, _ progress: SyncProgress?, locale: Locale = .current)
        -> (title: String, detail: String, fraction: Double?) {
        let title = switch operation {
        case .start: "Uploading your budget"
        case .join: "Downloading your budget"
        case .sync: "Syncing"
        }
        func items(_ count: Int) -> String { "\(count.formatted(.number.locale(locale))) \(count == 1 ? "item" : "items")" }
        guard let progress else {
            return (title, operation == .join ? "Connecting to the cloud…" : "Getting ready…", nil)
        }
        if progress.toSend > 0, progress.sent < progress.toSend {
            return (title, "\(progress.sent.formatted(.number.locale(locale))) of \(items(progress.toSend)) sent",
                    Double(progress.sent) / Double(progress.toSend))
        }
        if progress.received > 0 { return (title, "\(items(progress.received)) received", nil) }
        return progress.toSend > 0 ? (title, "All \(items(progress.toSend)) sent. Finishing…", 1) : (title, "Finishing…", nil)
    }
}

extension SyncStart {
    /// What to tell the user when Start, or the upload after it, stops.
    /// `uploading`: the upload had begun, so it carries on next time.
    public static func message(for error: any Error, uploading: Bool) -> String {
        if let error = error as? SyncStartError {
            switch error {
            case .notConnected: return "Connect this Mac first."
            case .alreadyStarted: return "Sync is already set up on this Mac."
            case .serverHasData: return "Your budget is already in the cloud, so this Mac joins it instead of starting it."
            case .cloudEmpty: return "The cloud is empty, so there's nothing to join. Start Sync from this Mac instead. Nothing has been changed."
            case .invalidRow(let row):
                let (table, id) = switch row {
                case .invalidEnvelope(let table, let id, _), .missingReference(let table, let id, _, _): (table, id)
                }
                return "BudgieMac can't upload your budget: one item can't be synced (\(table), \(id)). Nothing has been sent."
            }
        }
        if case .formatTooNew = error as? SyncEngineError {
            return "This version of BudgieMac is too old to sync. Update it, then try again."
        }
        guard let error = error as? SyncServerError else {
            return uploading ? "The upload stopped before it finished (\(error)). Continue it to carry on."
                : "Something went wrong (\(error)). Try again. Nothing has been changed."
        }
        guard uploading else { return SyncSetup.message(for: .server(error)) }
        switch error.kind {
        case .offline:
            return "BudgieMac couldn't reach the sync server, so the upload stopped. Check your connection, then continue the upload."
        case .rateLimited: return "The sync server is busy, so the upload stopped. Continue it in \(SyncSetup.wait(error.retryAfter))."
        case .dailyLimit: return "The sync service has reached its daily limit, so the upload stopped. Continue it later."
        case .updateNeeded: return "This version of BudgieMac is too old to sync. Update it, then continue the upload."
        case .disconnected, .dataReset, .badCode, .error:
            return "The upload stopped before it finished (\(error.code)). Continue it to carry on."
        }
    }
}

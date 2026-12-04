import Foundation
import SwiftData

// S-071: the client sync cycle (SPEC 10), as Budgie's `src/services/sync/engine.ts`.
//
// One round: seal every dirty row and encode it (saved at once, kept even if
// the rest fails), push in chunks and keep pulling while `more`, then in ONE
// save apply the whole pull, acknowledge the push and store the cursor. Any
// failure before or during that save leaves the cursor and the dirty rows as
// they were. A cycle repeats rounds while rows were left dirty by edits made
// during the round (SPEC 10.5).
//
// Every write goes through `SyncTracker.engineWrite` on the main context, so
// none of it is taken for a local edit (S-067).

/// Sends one `POST /v1/sync` and returns the `200` answer; throws on anything else.
public typealias SyncTransport = @MainActor (_ cursor: String, _ push: [SyncEnvelope]) async throws -> SyncResponse

/// Why a sync round stopped before it touched anything.
public enum SyncEngineError: Error, Equatable, CustomStringConvertible, Sendable {
    /// Sync is off, or this Mac has no device id.
    case notConfigured
    /// Connected but not Started or Joined yet: there is no cursor (SPEC 11.1).
    case notStarted
    /// A server answered with a newer format than this app (SPEC 4): update BudgieMac.
    case formatTooNew(Int)
    /// One row (or a transfer pair) is bigger than a request may be (SPEC 2.2).
    case envelopeTooLarge(table: String, publicId: String, bytes: Int)
    /// A dirty row has no clock after sealing; a bug.
    case unsealed(table: String, publicId: String)

    public var description: String {
        switch self {
        case .notConfigured: "sync is not set up"
        case .notStarted: "sync has not started"
        case .formatTooNew(let version): "the server uses format \(version); update BudgieMac"
        case .envelopeTooLarge(let table, let id, let bytes): "\(table)/\(id) is \(bytes) bytes, too large to send"
        case .unsealed(let table, let id): "\(table)/\(id) is dirty but has no clock"
        }
    }
}

/// How far a round has got, for a progress panel (counts restart each round).
public struct SyncProgress: Equatable, Sendable {
    /// Envelopes the server has answered for.
    public var sent = 0
    /// Envelopes this round pushes.
    public var toSend = 0
    /// Envelopes pulled so far.
    public var received = 0
}

public struct SyncRoundResult: Equatable, Sendable {
    /// Rows written here from the pull, per table.
    public var applied: [String: Int] = [:]
    /// Envelopes sent, per table (stored or rejected).
    public var pushed: [String: Int] = [:]
    /// Pushed envelopes the server refused.
    public var rejected: [SyncRejection] = []
    public var requests = 0
    public var cursor = ""
    public var rounds = 1

    mutating func add(_ round: SyncRoundResult) {
        applied.merge(round.applied, uniquingKeysWith: +)
        pushed.merge(round.pushed, uniquingKeysWith: +)
        rejected = round.rejected
        requests += round.requests
        cursor = round.cursor
    }
}

@MainActor
public final class SyncEngine {
    /// Envelopes per push. Well under the server's 500: the free Workers plan
    /// allows 10 ms of CPU per request (the web app measured 11 to 42 ms for 500).
    public static let pushBatch = 50
    /// The smallest push a failed request is split down to.
    public static let minPushBatch = 10
    /// The server's body cap (SPEC 2.2).
    public static let maxRequestBytes = 1_048_576
    /// Room for `{"formatVersion":..,"cursor":"..","push":[]}` around the push.
    static let requestOverheadBytes = 512

    private let context: ModelContext
    private let tracker: SyncTracker
    private let transport: SyncTransport
    private let now: () -> Date
    var maxEnvelopes = SyncEngine.pushBatch
    var minEnvelopes = SyncEngine.minPushBatch
    var maxBytes = SyncEngine.maxRequestBytes
    public var maxRounds = 3
    public var onProgress: ((SyncProgress) -> Void)?

    public init(context: ModelContext, tracker: SyncTracker, transport: @escaping SyncTransport, now: @escaping () -> Date = { .now }) {
        self.context = context
        self.tracker = tracker
        self.transport = transport
        self.now = now
    }

    /// The engine for the real server, with this Mac's token.
    public convenience init(context: ModelContext, tracker: SyncTracker, server: SyncServer, token: DeviceToken) {
        self.init(context: context, tracker: tracker, transport: { cursor, push in
            try await server.sync(cursor: cursor, push: push, token: token)
        })
    }

    private var nowMs: Int64 { HLC.milliseconds(now()) }

    // MARK: The cycle

    /// Runs rounds until no row is left dirty by edits made during the cycle,
    /// at most `maxRounds` (SPEC 10.5). Records the last sync time, or the
    /// error, in the sync state; then rethrows the error.
    @discardableResult
    public func sync() async throws -> SyncRoundResult {
        do {
            var total = SyncRoundResult()
            for round in 1...max(1, maxRounds) {
                let (result, pushed) = try await runRound()
                total.add(result)
                total.rounds = round
                if try unsettled(pushed) == 0 { break }
            }
            try tracker.engineWrite(in: context) {
                let state = SyncState.current(in: context)
                state?.lastSyncedAt = now()
                state?.lastError = nil
            }
            return total
        } catch {
            try? tracker.engineWrite(in: context) { SyncState.current(in: context)?.lastError = String(describing: error) }
            throw error
        }
    }

    /// One round of the cycle; see the file comment.
    func runRound() async throws -> (SyncRoundResult, [SyncEnvelope]) {
        guard let state = SyncState.current(in: context), state.enabled, let deviceID = state.deviceID, HLC.isDeviceID(deviceID) else {
            throw SyncEngineError.notConfigured
        }
        guard let startCursor = state.cursor else { throw SyncEngineError.notStarted }

        // 10.1 Seal and encode. The seal is saved even if the rest fails.
        let outgoing = try tracker.engineWrite(in: context) { () throws -> [SyncEnvelope] in
            let nowMs = nowMs
            let (rows, records) = try dirtyRows()
            for row in rows { SyncMarks.seal(row, deviceID: deviceID, nowMs: nowMs) }
            for record in records { SyncMarks.seal(record, deviceID: deviceID, nowMs: nowMs) }
            return try Self.envelopes(rows: rows, records: records)
        }

        // 10.2 Push, then pull while `more`. Nothing is applied yet.
        var result = SyncRoundResult()
        var cursor = startCursor
        var pulled: [SyncEnvelope] = []
        var progress = SyncProgress(toSend: outgoing.count)
        func send(_ push: [SyncEnvelope]) async throws -> Bool {
            let response = try await transport(cursor, push)
            result.requests += 1
            if response.formatVersion > SyncContract.formatVersion { throw SyncEngineError.formatTooNew(response.formatVersion) }
            cursor = response.cursor
            pulled += response.pull
            result.rejected += response.rejected
            progress.sent += push.count
            progress.received += response.pull.count
            onProgress?(progress)
            return response.more
        }
        // A push the server couldn't finish (most likely its CPU limit) is split
        // in half and sent again. Pushes are idempotent: a row the server already
        // stored comes back `stale`, which acknowledges it.
        func sendSplitting(_ push: [SyncEnvelope]) async throws -> Bool {
            do {
                return try await send(push)
            } catch let error as SyncServerError where error.isSplittable && push.count > minEnvelopes {
                let parts = try Self.chunks(Self.units(push), maxEnvelopes: max(minEnvelopes, (push.count + 1) / 2), maxBytes: maxBytes)
                var more = true
                for part in parts { more = try await sendSplitting(part) }
                return more
            }
        }
        let chunks = try Self.chunks(Self.units(outgoing), maxEnvelopes: maxEnvelopes, maxBytes: maxBytes)
        var more = true
        for chunk in chunks { more = try await sendSplitting(chunk) }
        if chunks.isEmpty { more = try await send([]) }
        while more { more = try await send([]) }

        // 10.3 Apply, acknowledge and store the cursor in one save.
        let buffered = Self.buffer(pulled)
        let rejected = result.rejected
        let applied = try tracker.engineWrite(in: context) { () throws -> [SyncEnvelope] in
            let applied = try apply(buffered, deviceID: deviceID)
            acknowledge(outgoing, rejected: rejected)
            SyncState.current(in: context)?.cursor = cursor
            return applied
        }

        result.applied = Self.count(applied)
        result.pushed = Self.count(outgoing)
        result.cursor = cursor
        return (result, outgoing)
    }

    // MARK: Outgoing (SPEC 10.1, 10.2)

    /// Every dirty row, tables in apply order, and every dirty deleted row.
    private func dirtyRows() throws -> ([any SyncedRow], [SyncDeletedRow]) {
        var rows: [any SyncedRow] = []
        rows += try context.fetch(FetchDescriptor<Account>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<Category>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<Envelope>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<AccountReconciliation>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<ScheduledTransaction>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<Payee>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<EnvelopeCategory>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<BudgetAllocation>(predicate: #Predicate { $0.syncDirty }))
        rows += try context.fetch(FetchDescriptor<BudgetTransfer>(predicate: #Predicate { $0.syncDirty }))
        let records = try context.fetch(FetchDescriptor<SyncDeletedRow>(predicate: #Predicate { $0.syncDirty }, sortBy: [SortDescriptor(\.createdAt)]))
        return (rows, records)
    }

    /// The sealed rows as envelopes, in table apply order (SPEC 8.4), category
    /// parents before children; deleted rows after their table's live rows.
    static func envelopes(rows: [any SyncedRow], records: [SyncDeletedRow]) throws -> [SyncEnvelope] {
        var byTable: [String: [SyncEnvelope]] = [:]
        for row in rows {
            let table = type(of: row).syncTable
            guard let text = row.syncHLC, let hlc = HLC(text) else { throw SyncEngineError.unsealed(table: table, publicId: BudgieExport.id(row.uuid)) }
            byTable[table, default: []].append(SyncEnvelope(hlc: hlc, payload: SyncCodec.fields(of: row)))
        }
        if let categories = byTable["categories"] { byTable["categories"] = parentsFirst(categories) }
        for record in records {
            let id = BudgieExport.id(record.uuid)
            guard let text = record.syncHLC, let hlc = HLC(text) else { throw SyncEngineError.unsealed(table: record.tableName, publicId: id) }
            var payload = try SyncCodec.fields(table: record.tableName, publicId: id, data: record.payload)
            payload.values["publicId"] = .uuid(record.uuid)
            byTable[record.tableName, default: []].append(SyncEnvelope(hlc: hlc, payload: payload))
        }
        return SyncTables.all.flatMap { byTable[$0.tbl] ?? [] }
    }

    /// Categories with their parents first (SPEC 10.2), stable otherwise.
    private static func parentsFirst(_ envelopes: [SyncEnvelope]) -> [SyncEnvelope] {
        let byID = Dictionary(envelopes.map { ($0.publicId, $0) }, uniquingKeysWith: { first, _ in first })
        func depth(_ envelope: SyncEnvelope) -> Int {
            var seen: Set<UUID> = [envelope.publicId]
            var depth = 0
            var current = envelope
            while let parentID = current.payload.uuid("parentPublicId"), let parent = byID[parentID], seen.insert(parentID).inserted {
                depth += 1
                current = parent
            }
            return depth
        }
        return envelopes.enumerated().map { (depth: depth($0.element), index: $0.offset, envelope: $0.element) }
            .sorted { ($0.depth, $0.index) < ($1.depth, $1.index) }.map(\.envelope)
    }

    /// Envelopes that must travel in the same request: both legs of a transfer
    /// that are both being pushed (SPEC 8.8), placed where the first leg was.
    /// A leg whose other half is clean travels alone.
    static func units(_ envelopes: [SyncEnvelope]) -> [[SyncEnvelope]] {
        let legs = Dictionary(envelopes.filter { $0.tbl == "transactions" }.map { ($0.publicId, $0) }, uniquingKeysWith: { first, _ in first })
        func partner(_ envelope: SyncEnvelope) -> SyncEnvelope? {
            guard envelope.tbl == "transactions", let id = envelope.payload.uuid("transferTransactionPublicId"), id != envelope.publicId else { return nil }
            return legs[id]
        }
        var placed: Set<String> = []
        var units: [[SyncEnvelope]] = []
        for envelope in envelopes where placed.insert(key(envelope)).inserted {
            var unit = [envelope]
            var next = partner(envelope)
            while let leg = next, placed.insert(key(leg)).inserted {
                unit.append(leg)
                next = partner(leg)
            }
            units.append(unit)
        }
        return units
    }

    /// Requests of at most `maxEnvelopes` that fit the body cap, in order,
    /// never splitting a unit.
    static func chunks(_ units: [[SyncEnvelope]], maxEnvelopes: Int, maxBytes: Int) throws -> [[SyncEnvelope]] {
        let budget = maxBytes - requestOverheadBytes
        var chunks: [[SyncEnvelope]] = []
        var current: [SyncEnvelope] = []
        var currentBytes = 0
        for unit in units {
            // One byte per separating comma.
            let bytes = unit.reduce(0) { $0 + $1.jsonData.count + 1 }
            if bytes > budget || unit.count > maxEnvelopes {
                throw SyncEngineError.envelopeTooLarge(table: unit[0].tbl, publicId: BudgieExport.id(unit[0].publicId), bytes: bytes)
            }
            if current.count + unit.count > maxEnvelopes || currentBytes + bytes > budget {
                chunks.append(current)
                current = []
                currentBytes = 0
            }
            current += unit
            currentBytes += bytes
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    // MARK: Incoming (SPEC 8.2 to 8.6, 10.3, 10.4)

    /// Keeps, per row, the pulled version with the highest clock (SPEC 10.2).
    /// Each envelope was checked as it arrived (`SyncServer.sync`, SPEC 8.7).
    static func buffer(_ pulled: [SyncEnvelope]) -> [SyncEnvelope] {
        var kept: [String: Int] = [:]
        var result: [SyncEnvelope] = []
        for envelope in pulled {
            if let index = kept[key(envelope)] {
                if result[index].hlc < envelope.hlc { result[index] = envelope }
            } else {
                kept[key(envelope)] = result.count
                result.append(envelope)
            }
        }
        return result
    }

    /// Applies a buffered pull: pass 1 table by table in apply order, then pass
    /// 2 for the references within a table (SPEC 8.5). Throws `SyncRowError`
    /// when a reference doesn't resolve; the caller rolls back. Returns the
    /// envelopes written.
    private func apply(_ envelopes: [SyncEnvelope], deviceID: String) throws -> [SyncEnvelope] {
        let nowMs = nowMs
        let refs = SyncReferences(context: context)
        var deleted: [String: SyncDeletedRow] = [:]
        for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) { deleted["\(record.tableName)/\(record.uuid)"] = record }
        var written: [(SyncEnvelope, (any SyncedRow)?)] = []

        for table in SyncTables.all {
            for envelope in envelopes where envelope.tbl == table.tbl {
                let key = Self.key(envelope)
                let row = refs.find(table: table.tbl, envelope.publicId)
                let record = deleted[key]
                // 8.2 step 1: a local edit is sealed before it is compared.
                if let row { SyncMarks.seal(row, deviceID: deviceID, nowMs: nowMs) }
                if let record { SyncMarks.seal(record, deviceID: deviceID, nowMs: nowMs) }
                if row != nil || record != nil {
                    let local = [row?.syncHLC, record?.syncHLC].compactMap { $0 }.max()
                    guard HLC.isNewer(envelope.hlc.text, than: local) else { continue }
                }

                if envelope.deleted && !SyncTables.softDeleted.contains(table.tbl) {
                    // BudgieMac hard-deletes: the row goes, a clean deleted-row record stays.
                    if let row { remove(row, refs: refs, deleted: &deleted, at: now()) }
                    let kept = record ?? {
                        let new = SyncDeletedRow(tableName: table.tbl, uuid: envelope.publicId, hlc: nil, editedAt: now(), payload: Data())
                        context.insert(new)
                        deleted[key] = new
                        return new
                    }()
                    kept.syncHLC = envelope.hlc.text
                    kept.syncDirty = false
                    kept.syncUnsealed = false
                    kept.syncEditedAt = nil
                    kept.payload = envelope.payload.jsonData
                    written.append((envelope, nil))
                    continue
                }

                // A live row, or a soft-deleted account or category. An undelete
                // of a hard-deleted row brings it back with the payload sent.
                let target: any SyncedRow
                if let row {
                    target = row
                } else {
                    guard let new = SyncCodec.insertRow(table: table.tbl, uuid: envelope.publicId, into: context) else { continue }
                    refs.register(new)
                    target = new
                }
                if let record {
                    context.delete(record)
                    deleted[key] = nil
                }
                var first = envelope.payload
                // Pass 2 sets the category's parent, which may come later in this pull.
                if table.tbl == "categories" { first.values["parentPublicId"] = .null }
                try SyncCodec.write(first, into: target, refs: refs)
                target.syncHLC = envelope.hlc.text
                target.syncDirty = false
                target.syncUnsealed = false
                target.syncEditedAt = nil
                written.append((envelope, target))
            }
        }

        // Pass 2 (SPEC 8.5, 8.6): references within a table, and every
        // reference of a deleted row (kept only as its payload here).
        for (envelope, row) in written {
            let fields = envelope.payload
            if let category = row as? Category {
                category.parent = try refs.ref(Category.self, "parentPublicId", in: fields)
            } else if row == nil || envelope.tbl == "transactions" {
                for field in SyncTables.table(envelope.tbl)?.fields ?? [] {
                    guard let target = field.references, let id = fields.uuid(field.name) else { continue }
                    if row != nil && field.name != "transferTransactionPublicId" { continue }
                    if refs.find(table: target, id) == nil && deleted["\(target)/\(id)"] == nil {
                        throw SyncRowError.missingReference(table: envelope.tbl, publicId: BudgieExport.id(envelope.publicId), field: field.name, target: target)
                    }
                }
            }
            // An applied row is clean: the tracker must not take it for an edit.
            if let row { row.syncDigest = SyncPayload.digest(row) }
        }
        return written.map(\.0)
    }

    /// Hard-deletes a row a pull deleted. Rows that only an envelope's delete
    /// would take with it (its category links, allocations and moves) are
    /// deleted here too, as local edits the next round sends, so no live row
    /// points at a row that isn't here (the web app never deletes an envelope).
    private func remove(_ row: any SyncedRow, refs: SyncReferences, deleted: inout [String: SyncDeletedRow], at now: Date) {
        var dependants: [any SyncedRow] = []
        if let envelope = row as? Envelope {
            let id = envelope.persistentModelID
            dependants += envelope.categories as [any SyncedRow]
            dependants += envelope.allocations as [any SyncedRow]
            let moves = (try? context.fetch(FetchDescriptor<BudgetTransfer>())) ?? []
            dependants += moves.filter { $0.fromEnvelope?.persistentModelID == id || $0.toEnvelope?.persistentModelID == id } as [any SyncedRow]
        }
        for dependant in dependants {
            let table = type(of: dependant).syncTable
            let record = SyncDeletedRow(tableName: table, uuid: dependant.uuid, hlc: dependant.syncHLC, editedAt: now,
                                        payload: SyncPayload.data(dependant, deletedAt: now))
            context.insert(record)
            deleted["\(table)/\(dependant.uuid)"] = record
            refs.unregister(dependant)
            context.delete(dependant)
        }
        refs.unregister(row)
        context.delete(row)
    }

    /// Acknowledges the push (SPEC 10.4): stored and `stale` clear dirty where
    /// the row is still the pushed version (8.3); `drift` keeps it dirty.
    private func acknowledge(_ pushed: [SyncEnvelope], rejected: [SyncRejection]) {
        let drift = Set(rejected.filter { $0.reason == "drift" }.map { "\($0.tbl)/\($0.publicId)" })
        guard !pushed.isEmpty else { return }
        let refs = SyncReferences(context: context)
        let records = (try? context.fetch(FetchDescriptor<SyncDeletedRow>())) ?? []
        let byKey = Dictionary(records.map { ("\($0.tableName)/\($0.uuid)", $0) }, uniquingKeysWith: { first, _ in first })
        for envelope in pushed where !drift.contains("\(envelope.tbl)/\(BudgieExport.id(envelope.publicId))") {
            if let row = refs.find(table: envelope.tbl, envelope.publicId) {
                SyncMarks.acknowledge(row, pushedHLC: envelope.hlc.text)
            }
            if let record = byKey[Self.key(envelope)] {
                SyncMarks.acknowledge(record, pushedHLC: envelope.hlc.text)
            }
        }
    }

    /// Rows still dirty after a round that the round did not settle: edited
    /// while the push was in flight, made dirty by the apply, or never pushed.
    /// Rows rejected for drift (pushed with the same clock) don't count.
    private func unsettled(_ pushed: [SyncEnvelope]) throws -> Int {
        let sent = Dictionary(pushed.map { (Self.key($0), $0.hlc.text) }, uniquingKeysWith: { first, _ in first })
        let (rows, records) = try dirtyRows()
        let live = rows.filter { $0.syncUnsealed || sent["\(type(of: $0).syncTable)/\($0.uuid)"] != $0.syncHLC }
        let gone = records.filter { $0.syncUnsealed || sent["\($0.tableName)/\($0.uuid)"] != $0.syncHLC }
        return live.count + gone.count
    }

    private static func key(_ envelope: SyncEnvelope) -> String { "\(envelope.tbl)/\(envelope.publicId)" }

    private static func count(_ envelopes: [SyncEnvelope]) -> [String: Int] {
        envelopes.reduce(into: [:]) { $0[$1.tbl, default: 0] += 1 }
    }
}

extension SyncServerError {
    /// A failed push worth sending again in smaller parts: no answer, or a
    /// server error. Not a timeout (each part would wait the full timeout
    /// again) and not the daily limit, which smaller requests don't help.
    var isSplittable: Bool {
        switch self {
        case .offline(let reason): reason != SyncServerError.timedOut
        case .server(let status, let code, _): status >= 500 && code != "daily_limit"
        case .badAddress: false
        }
    }
}

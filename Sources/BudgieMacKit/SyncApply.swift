import Foundation
import SwiftData

// S-071, S-072: writing one pull into the store (SPEC 8.2 to 8.10), inside
// the engine's single apply save (`SyncEngine.apply`).

extension SyncTables {
    /// The fields at most one live row may share, and the fields copied from
    /// the newest claimant to the one that keeps the key (SPEC 8.10).
    public struct NaturalKey: Sendable {
        public let key: [String]
        public let content: [String]
    }

    /// `naturalKeys` in `tables.json`, with SPEC 8.10's content fields.
    public static let naturalKeys: [String: NaturalKey] = [
        "payees": NaturalKey(key: ["name"], content: ["categoryPublicId", "amount"]),
        "envelope_categories": NaturalKey(key: ["categoryPublicId"], content: ["envelopePublicId"]),
        "budget_allocations": NaturalKey(key: ["envelopePublicId", "month"], content: ["assigned"]),
    ]
}

/// One pull being applied: the rows by id, the deleted-row records, and every
/// row written so far, for pass 2.
@MainActor
final class SyncApply {
    let context: ModelContext
    let deviceID: String
    /// The engine clock, to the second: `deletedAt` and `updatedAt` of engine edits.
    let stamp: Date
    let refs: SyncReferences
    /// Deleted-row records by "tbl/UUID".
    var deleted: [String: SyncDeletedRow] = [:]
    private var written: [(payload: SyncFields, row: (any SyncedRow)?)] = []
    private let nowMs: Int64

    init(context: ModelContext, deviceID: String, now: Date) throws {
        self.context = context
        self.deviceID = deviceID
        self.nowMs = HLC.milliseconds(now)
        self.stamp = SyncCodec.second(now)
        self.refs = SyncReferences(context: context)
        for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) { deleted["\(record.tableName)/\(record.uuid)"] = record }
    }

    func find(_ table: String, _ id: UUID) -> (any SyncedRow)? { refs.find(table: table, id) }

    /// This Mac's row and deleted-row record for an id, each sealed first if
    /// edited since its last stamp (SPEC 8.2 step 1), and the newer clock.
    func local(_ table: String, _ id: UUID) -> (row: (any SyncedRow)?, record: SyncDeletedRow?, hlc: String?, exists: Bool) {
        let row = find(table, id)
        let record = deleted["\(table)/\(id)"]
        if let row { SyncMarks.seal(row, deviceID: deviceID, nowMs: nowMs) }
        if let record { SyncMarks.seal(record, deviceID: deviceID, nowMs: nowMs) }
        return (row, record, [row?.syncHLC, record?.syncHLC].compactMap { $0 }.max(), row != nil || record != nil)
    }

    /// The clock of an engine edit made now to a row whose clock is `hlc`
    /// (SPEC 7.3 with `edit` = the engine clock).
    func engineEditClock(after hlc: String?) -> String {
        // The device id was checked before the round, and the row's clock when it was stored.
        HLC.seal(current: hlc, deviceID: deviceID, editMs: HLC.milliseconds(stamp))?.text ?? ""
    }

    /// Writes one version of a row: over `row`, as a new row, or (a deleted row
    /// of a hard-deleted table) as a deleted-row record, removing `row`. It is
    /// sealed with `hlc`; `dirty` for an engine edit, clean for a pulled version.
    func place(_ payload: SyncFields, hlc: String, dirty: Bool, row: (any SyncedRow)?, record: SyncDeletedRow?) throws {
        let table = payload.table
        guard let id = payload.publicId else { return }
        let key = "\(table)/\(id)"
        if payload.isDeleted && !SyncTables.softDeleted.contains(table) {
            // BudgieMac hard-deletes: the row goes, a deleted-row record stays.
            if let row { remove(row) }
            let kept = record ?? deleted[key] ?? {
                let new = SyncDeletedRow(tableName: table, uuid: id, hlc: nil, editedAt: stamp, payload: Data())
                context.insert(new)
                deleted[key] = new
                return new
            }()
            kept.syncHLC = hlc
            kept.syncDirty = dirty
            kept.syncUnsealed = false
            kept.syncEditedAt = nil
            kept.payload = payload.jsonData
            written.append((payload, nil))
            return
        }
        // A live row, or a soft-deleted account or category. An undelete of a
        // hard-deleted row brings it back with the payload sent.
        let target: any SyncedRow
        if let row {
            target = row
        } else {
            guard let new = SyncCodec.insertRow(table: table, uuid: id, into: context) else { return }
            refs.register(new)
            target = new
        }
        if let gone = record ?? deleted[key] {
            context.delete(gone)
            deleted[key] = nil
        }
        var first = payload
        // Pass 2 sets the category's parent, which may come later in this pull.
        if table == "categories" { first.values["parentPublicId"] = .null }
        try SyncCodec.write(first, into: target, refs: refs)
        target.syncHLC = hlc
        target.syncDirty = dirty
        target.syncUnsealed = false
        target.syncEditedAt = nil
        written.append((payload, target))
    }

    /// Hard-deletes a row a pull deleted. Rows that only an envelope's delete
    /// would take with it (its category links, allocations and moves) are
    /// deleted here too, as local edits the next round sends, so no live row
    /// points at a row that isn't here (the web app never deletes an envelope).
    func remove(_ row: any SyncedRow) {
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
            let record = SyncDeletedRow(tableName: table, uuid: dependant.uuid, hlc: dependant.syncHLC, editedAt: stamp,
                                        payload: SyncPayload.data(dependant, deletedAt: stamp))
            context.insert(record)
            deleted["\(table)/\(dependant.uuid)"] = record
            refs.unregister(dependant)
            context.delete(dependant)
        }
        refs.unregister(row)
        context.delete(row)
    }

    /// Pass 2 (SPEC 8.5, 8.6): category parents, transfer links, and every
    /// reference of a deleted row (kept only as its payload here). Then each
    /// written row's digest, so the tracker doesn't take it for an edit.
    func secondPass() throws {
        for (fields, row) in written {
            if let category = row as? Category {
                category.parent = try refs.ref(Category.self, "parentPublicId", in: fields)
            } else if row == nil || fields.table == "transactions" {
                for field in SyncTables.table(fields.table)?.fields ?? [] {
                    guard let target = field.references, let id = fields.uuid(field.name) else { continue }
                    if row != nil && field.name != "transferTransactionPublicId" { continue }
                    if find(target, id) == nil && deleted["\(target)/\(id)"] == nil {
                        throw SyncRowError.missingReference(table: fields.table, publicId: fields.publicId.map(BudgieExport.id) ?? "?", field: field.name, target: target)
                    }
                }
            }
        }
        for case let (_, row?) in written where !row.isDeleted { row.syncDigest = SyncPayload.digest(row) }
    }

    // MARK: Natural keys (SPEC 8.10)

    /// One version of a row that may claim a key.
    private final class Claimant {
        let id: UUID
        let hlc: String?
        let payload: SyncFields
        let envelope: SyncEnvelope?
        let row: (any SyncedRow)?
        let record: SyncDeletedRow?
        /// What the row becomes, if it is written at all.
        var result: SyncFields?
        var resultHLC = ""
        var dirty = false

        init(id: UUID, hlc: String?, payload: SyncFields, envelope: SyncEnvelope?, row: (any SyncedRow)?, record: SyncDeletedRow?) {
            self.id = id
            self.hlc = hlc
            self.payload = payload
            self.envelope = envelope
            self.row = row
            self.record = record
        }

        var publicId: String { BudgieExport.id(id) }
    }

    /// Applies the pulled envelopes of a natural-key table: last write wins
    /// decides which incoming versions apply, then every key with two or more
    /// live claimants is resolved as one set. The lowest public id keeps the
    /// key, the claimant with the highest clock gives the content, and every
    /// other claimant becomes a deleted version of itself, dirty and sealed at
    /// once (an engine edit the next round pushes). Returns the envelopes written.
    func applyNaturalKeys(_ table: String, _ envelopes: [SyncEnvelope]) throws -> [SyncEnvelope] {
        guard let spec = SyncTables.naturalKeys[table] else { return [] }
        // 1. Last write wins: which incoming versions apply (SPEC 8.2).
        var incoming: [Claimant] = []
        for envelope in envelopes {
            let local = local(table, envelope.publicId)
            if local.exists, !HLC.isNewer(envelope.hlc.text, than: local.hlc) { continue }
            let claimant = Claimant(id: envelope.publicId, hlc: envelope.hlc.text, payload: envelope.payload, envelope: envelope,
                                    row: local.row, record: local.record)
            claimant.result = envelope.payload
            claimant.resultHLC = envelope.hlc.text
            incoming.append(claimant)
        }

        // 2. Group the live rows that will exist by key: incoming live versions,
        // plus local live rows holding the key that aren't being overwritten.
        // Deleted rows never hold a key (rule 1).
        func key(_ payload: SyncFields) -> String { spec.key.map { SyncCodec.json(payload[$0]).text }.joined(separator: "|") }
        var groups: [String: [Claimant]] = [:]
        var order: [String] = []
        for claimant in incoming where !claimant.payload.isDeleted {
            let key = key(claimant.payload)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(claimant)
        }
        let incomingIDs = Set(incoming.map(\.id))
        var locals: [Claimant] = []
        for row in refs.all(table: table) where !incomingIDs.contains(row.uuid) {
            let key = key(SyncCodec.fields(of: row))
            guard groups[key] != nil else { continue }
            // All claimants are sealed before they are compared.
            SyncMarks.seal(row, deviceID: deviceID, nowMs: nowMs)
            let claimant = Claimant(id: row.uuid, hlc: row.syncHLC, payload: SyncCodec.fields(of: row), envelope: nil, row: row, record: nil)
            groups[key]?.append(claimant)
            locals.append(claimant)
        }

        // 3. Resolve each group as one set (rules 2 to 4).
        for key in order {
            guard let members = groups[key], members.count > 1,
                  let winner = members.min(by: { $0.publicId < $1.publicId }),
                  let source = members.min(by: { a, b in
                      a.hlc == b.hlc ? a.publicId < b.publicId : HLC.isNewer(a.hlc, than: b.hlc)
                  }) else { continue }
            for loser in members where loser !== winner {
                var payload = loser.payload
                payload.values["updatedAt"] = .timestamp(stamp)
                payload.values["deletedAt"] = .timestamp(stamp)
                loser.result = payload
                loser.resultHLC = engineEditClock(after: loser.hlc)
                loser.dirty = true
            }
            if source !== winner, spec.content.map({ winner.payload[$0] }) != spec.content.map({ source.payload[$0] }) {
                var payload = winner.payload
                for field in spec.content { payload.values[field] = source.payload[field] }
                payload.values["updatedAt"] = .timestamp(stamp)
                winner.result = payload
                winner.resultHLC = engineEditClock(after: winner.hlc)
                winner.dirty = true
            }
        }

        // 4. Deleted versions first, so live ones find their keys free. SwiftData
        // takes a delete and an insert of one payee name in the same save; the
        // tests read the saved store back to check nothing was merged.
        let all = (incoming + locals).filter { $0.result != nil }
        for claimant in all.filter({ $0.result?.isDeleted == true }) + all.filter({ $0.result?.isDeleted == false }) {
            guard let result = claimant.result else { continue }
            try place(result, hlc: claimant.resultHLC, dirty: claimant.dirty, row: claimant.row, record: claimant.record)
        }
        return incoming.compactMap(\.envelope)
    }
}

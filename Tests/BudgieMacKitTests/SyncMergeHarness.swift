import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// Runs one merge fixture as `Fixtures/SyncContract/fixtures/README.md`
/// ("How a harness runs one merge fixture") describes: one round of
/// BudgieMac's engine against a scripted server.
@MainActor
enum SyncMergeHarness {
    /// A row as fixtures report it: payload plus sync state.
    struct Row {
        let hlc: String?
        let dirty: Bool
        let unsealed: Bool
        let payload: Any
        let local: [String: Any]
    }

    private final class Clock { var date: Date; init(_ date: Date) { self.date = date } }

    static func run(_ fixture: [String: Any]) async throws {
        let id = fixture["id"] as? String ?? "?"
        let device = try #require(fixture["device"] as? [String: Any])
        let deviceID = try #require(device["deviceId"] as? String)
        let nowMs = try #require((device["now"] as? NSNumber)?.int64Value)
        let expect = try #require(fixture["expect"] as? [String: Any])

        // 1, 2: the store as given, with this device and clock.
        let store = try SyncFixtureStore(rows: fixture["given"] as? [[String: Any]] ?? [])
        let context = store.context
        let state = SyncState()
        state.enabled = true
        state.deviceID = deviceID
        state.cursor = "0"
        context.insert(state)
        try context.save()
        let clock = Clock(Date(timeIntervalSince1970: Double(nowMs) / 1000))
        let tracker = SyncTracker(context: context, now: { clock.date })

        // 6: the one scripted answer.
        let response = try #require(fixture["response"] as? [String: Any])
        let answer = SyncResponse(
            formatVersion: response["formatVersion"] as? Int ?? fixture["formatVersion"] as? Int ?? SyncContract.formatVersion,
            cursor: "1:1", more: false,
            pull: try (response["pull"] as? [Any] ?? []).map { (raw: Any) throws(SyncRowError) in try SyncCodec.envelope(raw) },
            rejected: (response["rejected"] as? [[String: Any]] ?? []).map {
                SyncRejection(tbl: $0["tbl"] as? String ?? "", publicId: $0["publicId"] as? String ?? "", reason: $0["reason"] as? String ?? "")
            })
        let edits = fixture["editsInFlight"] as? [[String: Any]] ?? []
        var pushed: [SyncEnvelope] = []
        var requests = 0
        let engine = SyncEngine(context: context, tracker: tracker, transport: { _, push in
            requests += 1
            pushed += push
            // 5: edits made while the push is in flight, as ordinary local edits.
            if requests == 1 { try applyEdits(edits, in: context, clock: clock) }
            clock.date = Date(timeIntervalSince1970: Double(nowMs) / 1000)
            return answer
        }, now: { Date(timeIntervalSince1970: Double(nowMs) / 1000) })
        engine.maxRounds = 1

        // 3 to 7: seal, push, apply, acknowledge.
        let expectedError = expect["error"] as? String
        do {
            _ = try await engine.runRound()
            #expect(expectedError == nil, "\(id): expected \(expectedError ?? "")")
        } catch let error as SyncRowError {
            #expect(error.code == expectedError, "\(id): \(error)")
        }

        // 4: the push, as a set keyed by (tbl, publicId).
        let expectedPush = expect["push"] as? [[String: Any]] ?? []
        let sent = Dictionary(try pushed.map { ("\($0.tbl)/\(BudgieExport.id($0.publicId))", try JSONSerialization.jsonObject(with: $0.jsonData)) },
                              uniquingKeysWith: { first, _ in first })
        #expect(sent.count == pushed.count, "\(id): a row was pushed twice")
        #expect(Set(sent.keys) == Set(expectedPush.map { "\($0["tbl"] as? String ?? "")/\($0["publicId"] as? String ?? "")" }), "\(id): pushed rows")
        for envelope in expectedPush {
            let key = "\(envelope["tbl"] as? String ?? "")/\(envelope["publicId"] as? String ?? "")"
            #expect(sent[key].map { sameJSON($0, envelope) } == true, "\(id): push \(key)")
        }

        // 8: the whole store.
        let rows = try Self.rows(in: context)
        let expectedRows = expect["rows"] as? [[String: Any]] ?? []
        #expect(Set(rows.keys) == Set(expectedRows.map { "\($0["tbl"] as? String ?? "")/\(($0["payload"] as? [String: Any])?["publicId"] as? String ?? "")" }),
                "\(id): rows in the store")
        for row in expectedRows {
            let payload = row["payload"] as? [String: Any] ?? [:]
            let key = "\(row["tbl"] as? String ?? "")/\(payload["publicId"] as? String ?? "")"
            guard let mine = rows[key] else { continue }
            #expect(mine.hlc == row["hlc"] as? String, "\(id): \(key) hlc")
            #expect(mine.dirty == row["dirty"] as? Bool, "\(id): \(key) dirty")
            #expect(mine.unsealed == row["unsealed"] as? Bool, "\(id): \(key) unsealed")
            #expect(sameJSON(mine.payload, payload), "\(id): \(key) payload")
            if let local = row["local"] as? [String: Any] {
                for (name, value) in local { #expect(mine.local[name].map { sameJSON($0, value) } == true, "\(id): \(key) local \(name)") }
            }
        }
    }

    /// Writes each edit's full row over the local row and saves, so the tracker
    /// marks it as it would a user's edit; the edit time is `payload.updatedAt`.
    private static func applyEdits(_ edits: [[String: Any]], in context: ModelContext, clock: Clock) throws {
        let refs = SyncReferences(context: context)
        for edit in edits {
            let tbl = try #require(edit["tbl"] as? String)
            let raw = try #require(edit["payload"] as? [String: Any])
            let fields = try SyncCodec.fields(table: tbl, publicId: raw["publicId"] as? String ?? "?", raw)
            let uuid = try #require(fields.publicId)
            let row = try #require(refs.find(table: tbl, uuid))
            try SyncCodec.write(fields, into: row, refs: refs)
            if let edited = fields.timestamp("updatedAt") { clock.date = edited }
            try context.save()
        }
    }

    /// Every row of the store, deleted rows included, keyed "tbl/publicId".
    static func rows(in context: ModelContext) throws -> [String: Row] {
        var result: [String: Row] = [:]
        func add<T: SyncedRow>(_ type: T.Type) throws {
            for row in try context.fetch(FetchDescriptor<T>()) {
                var local: [String: Any] = [:]
                if let account = row as? Account {
                    local["pendingReconcileBalance"] = account.pendingReconcileBalance.map { NSNumber(value: NSDecimalNumber(decimal: $0).doubleValue) } ?? NSNull()
                    local["pendingReconcileDate"] = account.pendingReconcileDate.map(Day.string) ?? NSNull()
                }
                result["\(T.syncTable)/\(BudgieExport.id(row.uuid))"] = Row(
                    hlc: row.syncHLC, dirty: row.syncDirty, unsealed: row.syncUnsealed,
                    payload: try JSONSerialization.jsonObject(with: SyncPayload.data(row)), local: local)
            }
        }
        try add(Account.self); try add(BudgieMacKit.Category.self); try add(Envelope.self); try add(Transaction.self)
        try add(AccountReconciliation.self); try add(ScheduledTransaction.self); try add(Payee.self)
        try add(EnvelopeCategory.self); try add(BudgetAllocation.self); try add(BudgetTransfer.self)
        for record in try context.fetch(FetchDescriptor<SyncDeletedRow>()) {
            result["\(record.tableName)/\(BudgieExport.id(record.uuid))"] = Row(
                hlc: record.syncHLC, dirty: record.syncDirty, unsealed: record.syncUnsealed,
                payload: try JSONSerialization.jsonObject(with: record.payload), local: [:])
        }
        return result
    }
}

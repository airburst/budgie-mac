import Foundation
import Testing
@testable import BudgieMacKit

/// S-068: the sync contract's shared test cases, copied from Budgie by
/// `tools/copy-sync-fixtures.sh`. Both apps run the same files, so their sync
/// engines can't quietly disagree.
enum SyncFixtures {
    static let directory = Bundle.module.url(forResource: "SyncContract", withExtension: nil, subdirectory: "Fixtures")!

    /// Every fixture's id (its file name without `.json`), sorted.
    static let ids: [String] = ((try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "fixtures").path)) ?? [])
        .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()

    static func json(_ id: String) throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appending(path: "fixtures/\(id).json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// The fields of every table, in order, from the copied `tables.json`.
    static func tableFields() throws -> [String: [String]] {
        let data = try Data(contentsOf: directory.appending(path: "tables.json"))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tables = try #require(root["tables"] as? [[String: Any]])
        var result: [String: [String]] = [:]
        for table in tables {
            let name = try #require(table["tbl"] as? String)
            let fields = try #require(table["fields"] as? [[String: Any]])
            result[name] = fields.compactMap { $0["name"] as? String }
        }
        return result
    }

    /// Fixtures BudgieMac can't run yet, each with the story that will run it.
    /// A fixture that is neither run nor listed here fails, so a new upstream
    /// fixture is never silently ignored.
    static let pending: [String: String] = [:]

    /// The merge fixtures BudgieMac's engine runs (S-071).
    /// Runs one fixture against BudgieMac's engine; nil while it can't.
    /// Every merge fixture runs through `SyncMergeHarness` (S-071, S-072), and
    /// the id vectors through `AutoPostID` (S-072).
    static func runner(for id: String) -> (@MainActor (_ fixture: [String: Any]) async throws -> Void)? {
        guard let fixture = try? json(id) else { return nil }
        switch fixture["kind"] as? String {
        case "merge": return { @MainActor fixture in try await SyncMergeHarness.run(fixture) }
        case "ids": return { @MainActor fixture in try runIDVectors(fixture) }
        default: return nil
        }
    }

    /// `ids.json`: every vector gives the same input text and id; every invalid input is refused.
    static func runIDVectors(_ fixture: [String: Any]) throws {
        let vectors = try #require(fixture["vectors"] as? [[String: String]])
        #expect(vectors.count >= 10)
        for vector in vectors {
            let schedule = vector["schedulePublicId"] ?? "", due = vector["dueDate"] ?? "", leg = vector["leg"] ?? ""
            #expect(AutoPostID.input(schedulePublicId: schedule, dueDate: due, leg: leg) == vector["input"], "\(vector)")
            #expect(AutoPostID.id(schedulePublicId: schedule, dueDate: due, leg: leg).map(BudgieExport.id) == vector["id"], "\(vector)")
        }
        let invalid = try #require(fixture["invalid"] as? [[String: String]])
        for vector in invalid {
            #expect(AutoPostID.id(schedulePublicId: vector["schedulePublicId"] ?? "", dueDate: vector["dueDate"] ?? "", leg: vector["leg"] ?? "") == nil,
                    "\(vector["reason"] ?? "")")
        }
    }
}

@Suite("S-068: shared sync test cases")
struct SyncContractTests {
    @Test("The copied contract is the version BudgieMac implements")
    func contractVersion() throws {
        let text = try String(contentsOf: SyncFixtures.directory.appending(path: "VERSION"), encoding: .utf8)
        #expect(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) == SyncContract.version,
                "tools/copy-sync-fixtures.sh copied contract \(text.trimmingCharacters(in: .whitespacesAndNewlines)); BudgieMac implements \(SyncContract.version)")
    }

    @Test("The copied tables.json is the format BudgieMac sends")
    func formatVersion() throws {
        let data = try Data(contentsOf: SyncFixtures.directory.appending(path: "tables.json"))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["formatVersion"] as? Int == SyncContract.formatVersion)
    }

    @Test("BudgieMac's payloads have tables.json's fields, in order, for every table")
    func payloadFieldsMatchTables() throws {
        let tables = try SyncFixtures.tableFields()
        let account = Account(name: "A"), category = BudgieMacKit.Category(name: "C"), envelope = Envelope(name: "E")
        let rows: [any SyncedRow] = [
            account, category, envelope, Transaction(account: account, payee: "P", amount: 1),
            AccountReconciliation(account: account, date: Day.today, balance: 1),
            ScheduledTransaction(account: account, payee: "P", amount: 1, rrule: "FREQ=MONTHLY"), Payee(name: "P"),
            EnvelopeCategory(envelope: envelope, category: category), BudgetAllocation(envelope: envelope, month: "2026-12", assigned: 1),
            BudgetTransfer(from: envelope, to: envelope, month: "2026-12", amount: 1),
        ]
        #expect(Set(rows.map { type(of: $0).syncTable }) == Set(tables.keys))
        for row in rows {
            guard case .object(let pairs) = SyncPayload.object(row) else { Issue.record("not an object"); continue }
            #expect(pairs.map(\.0) == tables[type(of: row).syncTable], "\(type(of: row).syncTable)")
        }
    }

    @Test("Every fixture is run or listed as pending, and the pending list has no stale names")
    func everyFixtureAccountedFor() {
        #expect(SyncFixtures.ids.count >= 20)
        let unaccounted = SyncFixtures.ids.filter { SyncFixtures.runner(for: $0) == nil && SyncFixtures.pending[$0] == nil }
        #expect(unaccounted.isEmpty, "new fixtures with no runner: \(unaccounted)")
        let stale = SyncFixtures.pending.keys.filter { !SyncFixtures.ids.contains($0) }.sorted()
        #expect(stale.isEmpty, "pending fixtures that no longer exist: \(stale)")
        let runnable = SyncFixtures.ids.filter { SyncFixtures.runner(for: $0) != nil && SyncFixtures.pending[$0] != nil }
        #expect(runnable.isEmpty, "fixtures that run now; take them off the pending list: \(runnable)")
    }

    @Test("Every fixture file is well formed for this format version")
    func fixturesWellFormed() throws {
        let tables = try SyncFixtures.tableFields()
        for id in SyncFixtures.ids {
            let fixture = try SyncFixtures.json(id)
            let kind = fixture["kind"] as? String
            if kind == "merge" { #expect(fixture["id"] as? String == id) }
            #expect(fixture["formatVersion"] as? Int == SyncContract.formatVersion, "\(id)")
            #expect(kind == "merge" || kind == "ids", "\(id): kind \(kind ?? "nil")")
            guard kind == "merge" else { continue }
            // Every payload names a table BudgieMac syncs and carries exactly its fields.
            let given = fixture["given"] as? [[String: Any]] ?? []
            let expect = fixture["expect"] as? [String: Any] ?? [:]
            let response = fixture["response"] as? [String: Any] ?? [:]
            let rows = given + (expect["rows"] as? [[String: Any]] ?? []) + (expect["push"] as? [[String: Any]] ?? [])
                + (response["pull"] as? [[String: Any]] ?? []) + (fixture["editsInFlight"] as? [[String: Any]] ?? [])
            #expect(!rows.isEmpty, "\(id)")
            for row in rows {
                let tbl = row["tbl"] as? String ?? "?"
                let payload = row["payload"] as? [String: Any] ?? [:]
                #expect(Set(payload.keys) == Set(tables[tbl] ?? []), "\(id): \(tbl) payload fields")
            }
        }
    }

    @MainActor
    @Test("Shared fixture", arguments: SyncFixtures.ids)
    func run(_ id: String) async throws {
        guard let runner = SyncFixtures.runner(for: id) else {
            let reason = "not run yet: \(SyncFixtures.pending[id] ?? "no runner and not listed as pending")"
            // `swift test` reports a cancelled case as passed, so name it here too.
            print("SKIPPED sync fixture \(id): \(reason)")
            try Test.cancel(Comment(rawValue: reason))
        }
        try await runner(try SyncFixtures.json(id))
    }
}

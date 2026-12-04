import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-079: restoring a backup, or Import Budgie Data, while synced.
@MainActor
@Suite("S-079: restore while synced")
struct SyncRestoreTests {
    typealias Device = SyncEngineTests.Device

    @Test("Restore while synced replaces this Mac's data and sends it with fresh clocks, so it wins on every device")
    func restoreWins() async throws {
        let server = FakeSyncServer()
        let a = try Device(SyncEngineTests.macA, server: server)
        let b = try Device(SyncEngineTests.macB, server: server)
        let current = Account(name: "Current")
        a.context.insert(current)
        a.context.insert(Transaction(account: current, payee: "Coop", amount: -12))
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        try await a.engine.sync()
        try await b.engine.sync()
        let package = try BudgieImport.read(BudgieExport.data(from: a.context))

        // After the backup: the phone edits the transaction, this Mac adds a payee.
        b.now = a.now.addingTimeInterval(60)
        try #require(b.all(Transaction.self).first).amount = -50
        try b.context.save()
        try await b.engine.sync()
        a.now = b.now.addingTimeInterval(60)
        a.context.insert(Payee(name: "Tesco"))
        try a.context.save()
        try await a.engine.sync()
        #expect(try a.all(Transaction.self).first?.amount == -50)

        a.now = a.now.addingTimeInterval(60)
        try SyncRestore.check(package)
        try BudgieImport.replaceAll(in: a.context, with: package)
        try await a.engine.sync()
        try await b.engine.sync()
        for device in [a, b] {
            #expect(try device.all(Transaction.self).map(\.amount) == [-12])
            #expect(try device.all(Payee.self).map(\.name) == ["Coop"])
            #expect(try device.all(Account.self).map(\.uuid) == [current.uuid])
            #expect(try device.dirtyCount() == 0)
        }
        #expect(server.stored("payees").filter { !$0.deleted }.count == 1)
        // The confirmation says so.
        #expect(SyncRestore.warning.contains("replaces your budget on this Mac, in the cloud and on every device"))
    }

    @Test("A file that can't be synced is refused before anything changes, naming the row")
    func refusesUnsyncable() throws {
        let scratch = try BudgieSchema.inMemory()
        let envelope = Envelope(name: "Holidays", sortOrder: 1)
        scratch.mainContext.insert(envelope)
        try scratch.mainContext.save()
        var object = try #require(try JSONSerialization.jsonObject(with: BudgieExport.data(from: scratch.mainContext)) as? [String: Any])
        var envelopes = try #require(object["envelopes"] as? [[String: Any]])
        envelopes[0]["sortOrder"] = 5_000_000_000
        object["envelopes"] = envelopes
        // Edited after export, so decoded without its checksum.
        let package = try JSONDecoder().decode(BudgieImport.Package.self, from: JSONSerialization.data(withJSONObject: object))

        let id = BudgieExport.id(envelope.uuid)
        let error = #expect(throws: SyncStartError.self) { try SyncRestore.check(package) }
        #expect(error == .invalidRow(.invalidEnvelope(table: "envelopes", publicId: id, reason: "sortOrder is not a valid integer")))
        #expect(SyncRestore.message(for: error!) == "This file can't be synced: one item in it can't be sent (envelopes, \(id)). Nothing has been changed.")
    }
}

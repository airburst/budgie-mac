import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-075: Join on a Mac that has data (SPEC 11.2).
@MainActor
@Suite("S-075: Join on a Mac that has data")
struct SyncJoinTests {
    typealias Device = SyncEngineTests.Device
    static let macA = SyncEngineTests.macA, macB = SyncEngineTests.macB

    /// The cloud's budget, Started from Mac B.
    @discardableResult
    private func cloud(_ server: FakeSyncServer, build: (ModelContext) -> Void) async throws -> Device {
        let b = try Device(Self.macB, server: server)
        build(b.context)
        try b.context.save()
        try await b.engine.sync()
        return b
    }

    /// A Mac with its own budget, connected but not started.
    private func joining(_ server: FakeSyncServer, build: (ModelContext) -> Void) throws -> Device {
        let a = try Device(Self.macA, server: server, cursor: nil)
        a.state.enabled = false
        try a.context.save()
        build(a.context)
        try a.context.save()
        a.state.enabled = true
        a.state.consentAt = SyncEngineTests.now
        try a.context.save()
        a.now = SyncEngineTests.now.addingTimeInterval(60)
        return a
    }

    private func counts(_ device: Device) throws -> [Int] {
        [try device.all(Account.self).count, try device.all(Transaction.self).count, try device.all(Payee.self).count,
         try device.all(ImportRule.self).count, try device.all(SyncDeletedRow.self).count, try device.dirtyCount()]
    }

    @Test("Join replaces this Mac's budget with the cloud's, and never sends any of the old data")
    func replaces() async throws {
        let server = FakeSyncServer()
        try await cloud(server) { context in
            let current = Account(name: "Current")
            context.insert(current)
            context.insert(Transaction(account: current, payee: "Coop", amount: -12))
            context.insert(Payee(name: "Coop"))
        }
        let cloudPayee = try #require(server.stored("payees").first?.publicId)
        let a = try joining(server) { context in
            let old = Account(name: "Old Bank")
            context.insert(old)
            context.insert(Transaction(account: old, payee: "Coop", amount: -3))
            context.insert(Payee(name: "Coop"))
            context.insert(Payee(name: "Gone"))
            context.insert(ImportRule(bankText: "CO-OP GROUP", isDeposit: false, payee: "Coop", category: nil))
            context.insert(ImportRule(bankText: "GONE LTD", isDeposit: false, payee: "Gone", category: nil))
        }
        // Edits made while connected are dirty; none of them may go.
        try #require(try a.dirtyCount() == 0)
        try a.all(Payee.self).first { $0.name == "Gone" }?.amount = 5
        try a.context.save()
        #expect(try a.dirtyCount() == 1)

        let before = server.requests.count
        let result = try await a.engine.join()
        #expect(result.applied == ["accounts": 1, "transactions": 1, "payees": 1])
        #expect(a.state.cursor == result.cursor && a.state.lastSyncedAt != nil)
        try await a.engine.sync()
        #expect(server.requests.dropFirst(before).allSatisfy { $0.push == 0 })
        #expect(try a.all(Account.self).map(\.name) == ["Current"])
        #expect(try a.all(Payee.self).map(\.uuid) == [cloudPayee])
        #expect(try a.all(Transaction.self).map(\.amount) == [-12])
        #expect(try a.all(ImportRule.self).map(\.payee) == ["Coop"])
        #expect(try a.all(SyncDeletedRow.self).isEmpty)
        #expect(try a.dirtyCount() == 0)
        #expect(try ModelContext(a.container).fetch(FetchDescriptor<Payee>()).count == 1)
    }

    @Test("Rows whose id comes back keep this Mac's bank text; shortcuts and account order are remapped by id")
    func keepsLocalData() async throws {
        let server = FakeSyncServer()
        // Both stores came from the same Budgie data file, so ids match.
        let currentID = UUID(), savingsID = UUID(), shopID = UUID(), moveID = UUID(), giftID = UUID()
        try await cloud(server) { context in
            let current = Account(name: "Current"), savings = Account(name: "Savings")
            current.uuid = currentID
            savings.uuid = savingsID
            let shop = Transaction(account: current, payee: "Coop", amount: -12)
            shop.uuid = shopID
            // Moved to Savings on another device.
            let move = Transaction(account: savings, payee: "Interest", amount: 1)
            move.uuid = moveID
            let gift = Transaction(account: current, payee: "Gran", amount: 20)
            gift.uuid = giftID
            for model in [current, savings, shop, move, gift] as [any PersistentModel] { context.insert(model) }
        }
        let oldID = UUID()
        let a = try joining(server) { context in
            let current = Account(name: "Current (old name)"), old = Account(name: "Old Bank")
            current.uuid = currentID
            old.uuid = oldID
            current.pendingReconcileBalance = 250
            let shop = Transaction(account: current, payee: "Coop", amount: -12)
            shop.uuid = shopID
            shop.bankText = "CO-OP GROUP 070590"
            // Here it is still in an account the cloud doesn't have.
            let move = Transaction(account: old, payee: "Interest", amount: 1)
            move.uuid = moveID
            move.bankText = "INTEREST"
            let gift = Transaction(account: current, payee: "Gran", amount: 20)
            gift.uuid = giftID
            for model in [current, old, shop, move, gift] as [any PersistentModel] { context.insert(model) }
            let preferences = Preferences.current(in: context)
            preferences.accountShortcuts = [AccountShortcut(key: "1", accountUUID: currentID), AccountShortcut(key: "2", accountUUID: oldID)]
            preferences.accountOrder = [oldID, currentID]
        }
        // Edited and deleted here after connecting, so newer than the cloud's
        // versions: the cloud's still win.
        let transactions = try a.all(Transaction.self)
        try #require(transactions.first { $0.uuid == shopID }).amount = -99
        a.context.delete(try #require(transactions.first { $0.uuid == giftID }))
        try a.context.save()
        try await a.engine.join()

        let accounts = try a.all(Account.self)
        #expect(Set(accounts.map(\.uuid)) == [currentID, savingsID])
        let current = try #require(accounts.first { $0.uuid == currentID })
        #expect(current.name == "Current" && current.pendingReconcileBalance == 250)
        let joined = try a.all(Transaction.self)
        #expect(joined.first { $0.uuid == shopID }.map { ($0.bankText, $0.amount) } ?? (nil, 0) == ("CO-OP GROUP 070590", -12))
        #expect(joined.first { $0.uuid == giftID }?.amount == 20)
        let move = try #require(joined.first { $0.uuid == moveID })
        #expect(move.bankText == "INTEREST" && move.account?.uuid == savingsID)
        let preferences = Preferences.current(in: a.context)
        #expect(preferences.accountShortcuts.map(\.accountUUID) == [currentID])
        #expect(preferences.accountOrder == [currentID])
        #expect(try a.dirtyCount() == 0)
    }

    @Test("If the join fails, while pulling or while applying, this Mac's data is as it was")
    func failureLeavesData() async throws {
        let server = FakeSyncServer()
        server.pageSize = 1
        try await cloud(server) { context in
            let current = Account(name: "Current")
            context.insert(current)
            context.insert(Transaction(account: current, payee: "Coop", amount: -12))
        }
        let a = try joining(server) { context in
            let old = Account(name: "Old Bank")
            context.insert(old)
            context.insert(Transaction(account: old, payee: "Tesco", amount: -3))
        }
        try a.all(Transaction.self).first?.amount = -4
        try a.context.save()
        let before = try counts(a)

        let start = server.requests.count
        server.fail = { _, request in request == start + 2 ? SyncServerError.offline("lost") : nil }
        await #expect(throws: SyncServerError.offline("lost")) { try await a.engine.join() }
        #expect(try counts(a) == before && a.state.cursor == nil)
        #expect(try a.all(Account.self).map(\.name) == ["Old Bank"])

        // The cloud's transaction points at an account the server has lost: the apply fails.
        server.fail = nil
        server.entries = server.entries.filter { !$0.key.hasPrefix("accounts/") }
        await #expect(throws: SyncRowError.self) { try await a.engine.join() }
        #expect(try counts(a) == before && a.state.cursor == nil)
        #expect(try ModelContext(a.container).fetch(FetchDescriptor<Account>()).map(\.name) == ["Old Bank"])
        #expect(try a.all(Transaction.self).first?.amount == -4)
    }

    @Test("Join is refused when the cloud is empty, or before this Mac is connected, and nothing changes")
    func refused() async throws {
        let server = FakeSyncServer()
        let a = try joining(server) { context in context.insert(Account(name: "Mine")) }
        await #expect(throws: SyncStartError.cloudEmpty) { try await a.engine.join() }
        #expect(try a.all(Account.self).map(\.name) == ["Mine"] && a.state.cursor == nil)
        a.state.consentAt = nil
        try a.context.save()
        await #expect(throws: SyncStartError.notConnected) { try await a.engine.join() }
    }
}

import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-072: clashes, transfers and auto-posted transactions (SPEC 8.8 to 8.11).
@MainActor
@Suite("S-072: clashes, transfers and auto-posted transactions")
struct SyncCollisionTests {
    typealias Device = SyncEngineTests.Device
    static let macA = SyncEngineTests.macA, macB = SyncEngineTests.macB

    /// The rows as saved, read through a fresh context, so a merge made by a
    /// unique constraint at save time would show.
    private func saved<T: PersistentModel>(_ type: T.Type, in device: Device) throws -> [T] {
        try ModelContext(device.container).fetch(FetchDescriptor<T>())
    }

    @Test("Two Macs add the same payee offline: both end with one, the lowest id, and the other's delete on the server")
    func samePayee() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server), b = try Device(Self.macB, server: server)
        let mine = Payee(name: "Tesco"), theirs = Payee(name: "Tesco")
        mine.amount = -30
        a.context.insert(mine)
        try a.context.save()
        b.now = SyncEngineTests.now.addingTimeInterval(60)
        b.context.insert(theirs)
        try b.context.save()
        let keeper = min(BudgieExport.id(mine.uuid), BudgieExport.id(theirs.uuid))

        try await a.engine.sync()
        try await b.engine.sync()
        try await a.engine.sync()
        for device in [a, b] {
            let payees = try saved(Payee.self, in: device)
            #expect(payees.map { BudgieExport.id($0.uuid) } == [keeper])
            // B's version is newer, so its content (no amount) is what both keep.
            #expect(payees.first?.amount == nil)
            #expect(try device.dirtyCount() == 0)
        }
        let stored = server.stored("payees")
        #expect(stored.filter { !$0.deleted }.map { BudgieExport.id($0.publicId) } == [keeper])
        #expect(stored.filter(\.deleted).count == 1)
    }

    @Test("A pull that renames a payee and gives its old name to another one keeps both")
    func renameFreesName() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let coop = Payee(name: "Coop")
        a.context.insert(coop)
        try a.context.save()
        try await a.engine.sync()
        let b = try Device(Self.macB, server: server)
        b.now = SyncEngineTests.now.addingTimeInterval(60)
        try await b.engine.sync()
        let bCoop = try #require(try b.all(Payee.self).first)
        bCoop.name = "Co-op Group"
        b.context.insert(Payee(name: "Coop"))
        try b.context.save()
        try await b.engine.sync()

        try await a.engine.sync()
        let names = try saved(Payee.self, in: a).map { ($0.uuid, $0.name) }.sorted { $0.1 < $1.1 }
        #expect(names.map(\.1) == ["Co-op Group", "Coop"])
        #expect(names.first?.0 == coop.uuid)
    }

    @Test("Both Macs auto-post the same scheduled transfer offline: after syncing there is one pair, and one payee")
    func autoPostOnBoth() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let current = Account(name: "Current"), savings = Account(name: "Savings")
        let due = try #require(Day.parse("2026-11-20"))
        let rent = ScheduledTransaction(account: current, payee: "Rent", amount: -500, rrule: "FREQ=MONTHLY")
        rent.nextDueDate = due
        rent.autoPost = true
        rent.transferToAccount = savings
        a.context.insert(current); a.context.insert(savings); a.context.insert(rent)
        try a.context.save()
        try await a.engine.sync()
        let b = try Device(Self.macB, server: server)
        b.now = SyncEngineTests.now.addingTimeInterval(60)
        try await b.engine.sync()

        let today = try #require(Day.parse("2026-11-22"))
        for device in [a, b] {
            #expect(Scheduling.autoPost(today: today, in: device.context) == 1)
            try device.context.save()
        }
        let accountLeg = try #require(AutoPostID.id(for: rent, due: due, leg: .account))
        let transferLeg = try #require(AutoPostID.id(for: rent, due: due, leg: .transfer))
        try await a.engine.sync()
        try await b.engine.sync()
        try await a.engine.sync()
        for device in [a, b] {
            let posted = try saved(Transaction.self, in: device)
            #expect(Set(posted.map(\.uuid)) == [accountLeg, transferLeg])
            #expect(posted.first { $0.uuid == accountLeg }?.transferUUID == transferLeg)
            #expect(posted.first { $0.uuid == transferLeg }?.transferUUID == accountLeg)
            #expect(try saved(Payee.self, in: device).filter { $0.name == "Rent" }.count == 1)
            #expect(try saved(ScheduledTransaction.self, in: device).first?.nextDueDate == Day.parse("2026-12-20"))
            #expect(try device.dirtyCount() == 0)
        }
    }

    @Test("An occurrence already posted, even if deleted since, is not posted again; the schedule moves on")
    func alreadyPosted() throws {
        let a = try Device(Self.macA, server: FakeSyncServer())
        let current = Account(name: "Current")
        let due = try #require(Day.parse("2026-11-20"))
        let gym = ScheduledTransaction(account: current, payee: "Gym", amount: -30, rrule: "FREQ=MONTHLY")
        gym.nextDueDate = due
        gym.autoPost = true
        a.context.insert(current); a.context.insert(gym)
        try a.context.save()
        #expect(Scheduling.autoPost(today: due, in: a.context) == 1)
        try a.context.save()
        let posted = try #require(try a.all(Transaction.self).first)
        #expect(posted.uuid == AutoPostID.id(for: gym, due: due, leg: .account))
        a.context.delete(posted)
        try a.context.save()
        // Another device sets the schedule back (it hadn't seen the posting).
        gym.nextDueDate = due
        try a.context.save()
        #expect(Scheduling.autoPost(today: due, in: a.context) == 0)
        #expect(try a.all(Transaction.self).isEmpty)
        #expect(gym.nextDueDate == Day.parse("2026-12-20"))
    }

    @Test("After a sync, an account whose reconciliation no longer adds up is reported")
    func reconciliationReview() async throws {
        let server = FakeSyncServer()
        let a = try Device(Self.macA, server: server)
        let current = Account(name: "Current", openingBalance: 100)
        let shop = Transaction(account: current, payee: "Coop", amount: -10)
        shop.reconciled = true
        a.context.insert(current); a.context.insert(shop)
        a.context.insert(AccountReconciliation(account: current, date: Day.parse("2026-11-20")!, balance: 90))
        try a.context.save()
        #expect(try await a.engine.sync().reconciliationReview.isEmpty)

        let b = try Device(Self.macB, server: server)
        b.now = SyncEngineTests.now.addingTimeInterval(60)
        try await b.engine.sync()
        try #require(try b.all(Transaction.self).first).amount = -12
        try b.context.save()
        #expect(try await b.engine.sync().reconciliationReview == [current.uuid])
        #expect(try await a.engine.sync().reconciliationReview == [current.uuid])
    }
}

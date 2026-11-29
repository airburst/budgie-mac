import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-006: adding a transaction.
@MainActor
@Suite("Transaction draft")
struct TransactionDraftTests {
    let container = try! BudgieSchema.inMemory()
    var context: ModelContext { container.mainContext }
    let uk = Locale(identifier: "en_GB")

    private func account() -> Account {
        let account = Account(name: "Bank", openingBalance: 100)
        context.insert(account)
        return account
    }

    @Test("A withdrawal is negative and a deposit positive")
    func signs() throws {
        let bank = account()
        var draft = TransactionDraft()
        draft.payee = "Corner Grocer"
        draft.withdrawal = "70.20"
        #expect(try draft.add(to: bank, in: context, locale: uk).amount == Decimal(string: "-70.20")!)
        draft.withdrawal = ""
        draft.deposit = "1,000"
        #expect(try draft.add(to: bank, in: context, locale: uk).amount == 1_000)
        draft.deposit = "-5"
        #expect(try draft.add(to: bank, in: context, locale: uk).amount == 5)
        #expect(bank.balance == Decimal(string: "1034.80")!)
    }

    @Test("Both amounts, or neither, are refused")
    func refused() {
        let bank = account()
        var draft = TransactionDraft()
        #expect(throws: TransactionDraft.Problem.noAmount) { try draft.add(to: bank, in: context, locale: uk) }
        draft.withdrawal = "1"
        draft.deposit = "2"
        #expect(throws: TransactionDraft.Problem.bothAmounts) { try draft.add(to: bank, in: context, locale: uk) }
        draft.deposit = ""
        draft.withdrawal = "lots"
        #expect(throws: TransactionDraft.Problem.notANumber) { try draft.add(to: bank, in: context, locale: uk) }
        #expect(bank.transactions.isEmpty)
    }

    @Test("A new payee name creates a Payee, once")
    func newPayee() throws {
        let bank = account()
        context.insert(Payee(name: "Corner Grocer"))
        var draft = TransactionDraft()
        draft.withdrawal = "1"
        draft.payee = "corner grocer"
        try draft.add(to: bank, in: context, locale: uk)
        draft.payee = "  The   Noodle Bar "
        try draft.add(to: bank, in: context, locale: uk)
        try draft.add(to: bank, in: context, locale: uk)
        let names = try context.fetch(FetchDescriptor<Payee>()).map(\.name).sorted()
        #expect(names == ["Corner Grocer", "The Noodle Bar"])
    }

    @Test("Editing fills the sheet and writes back")
    func edit() throws {
        let bank = account()
        let transaction = Transaction(account: bank, payee: "Rent", amount: Decimal(string: "-1150")!)
        transaction.notes = "Flat"
        context.insert(transaction)
        var draft = TransactionDraft(transaction, locale: uk)
        #expect(draft.withdrawal == "1150.00" && draft.deposit.isEmpty && draft.notes == "Flat")
        draft.withdrawal = "1200"
        try draft.apply(to: transaction, in: context, locale: uk)
        #expect(transaction.amount == -1_200 && bank.balance == -1_100)
    }

    @Test("A date more than a year away is noticed")
    func farDate() {
        var draft = TransactionDraft()
        #expect(!draft.isFarFromToday)
        draft.date = Day.calendar.date(byAdding: .month, value: 13, to: Day.today)!
        #expect(draft.isFarFromToday)
    }
}

/// S-007: editing one half of a transfer updates the other half.
@MainActor
@Suite("Transfers")
struct TransferTests {
    let container = try! BudgieSchema.inMemory()
    var context: ModelContext { container.mainContext }

    @Test("Editing one half of a transfer updates the other")
    func syncsPartner() throws {
        let current = Account(name: "Current"), saver = Account(name: "Saver")
        context.insert(current)
        context.insert(saver)
        let out = Transaction(account: current, date: Day.parse("2026-09-01")!, payee: "To Saver", amount: -100)
        let into = Transaction(account: saver, date: Day.parse("2026-09-01")!, payee: "From Current", amount: 100)
        out.transferUUID = into.uuid
        into.transferUUID = out.uuid
        into.cleared = true
        context.insert(out)
        context.insert(into)

        var draft = TransactionDraft(out, locale: Locale(identifier: "en_GB"))
        draft.withdrawal = "250"
        draft.date = Day.parse("2026-09-02")!
        try draft.apply(to: out, in: context, locale: Locale(identifier: "en_GB"))
        Transfers.syncPartner(of: out, in: context)

        #expect(into.amount == 250 && Day.string(into.date) == "2026-09-02")
        #expect(into.payee == "From Current" && into.cleared)
        #expect(current.balance == -250 && saver.balance == 250)
    }
}

/// S-008: deleting transactions.
@MainActor
@Suite("Deletion")
struct DeletionTests {
    let container = try! BudgieSchema.inMemory()
    var context: ModelContext { container.mainContext }

    @Test("Deleting one half of a transfer deletes both, and restoring brings both back linked")
    func transferPair() throws {
        let current = Account(name: "Current"), saver = Account(name: "Saver")
        context.insert(current)
        context.insert(saver)
        let out = Transaction(account: current, payee: "To Saver", amount: -100)
        let into = Transaction(account: saver, payee: "From Current", amount: 100)
        out.transferUUID = into.uuid
        into.transferUUID = out.uuid
        let other = Transaction(account: current, payee: "Shop", amount: -5)
        [out, into, other].forEach(context.insert)
        try context.save()
        let outUUID = out.uuid

        let records = TransactionDeletion.delete([out], in: context)
        try context.save()
        #expect(records.count == 2)
        #expect(try context.fetchCount(FetchDescriptor<Transaction>()) == 1)
        #expect(current.balance == -5 && saver.balance == 0)

        TransactionDeletion.restore(records, in: context)
        try context.save()
        let restored = try #require(try context.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.uuid == outUUID })).first)
        #expect(Transfers.partner(of: restored, in: context)?.account?.name == "Saver")
        #expect(current.balance == -105 && saver.balance == 100)
    }

    /// Two accounts and their "Transfer > <account name>" categories.
    private func book() -> (joint: Account, current: Account, toCurrent: BudgieMacKit.Category, toJoint: BudgieMacKit.Category) {
        let joint = Account(name: "Joint"), current = Account(name: "Current")
        let parent = Category(name: "Transfer", kind: .transfer)
        let toCurrent = Category(name: "Current", kind: .transfer, parent: parent)
        let toJoint = Category(name: "Joint", kind: .transfer, parent: parent)
        [joint, current].forEach(context.insert)
        [parent, toCurrent, toJoint].forEach(context.insert)
        return (joint, current, toCurrent, toJoint)
    }

    private func day(_ text: String) -> Date { Day.parse(text)! }

    @Test("Filing a transaction under Transfer > Account adds the other half to that account")
    func categoryMakesTransfer() throws {
        let (joint, current, toCurrent, toJoint) = book()
        var draft = TransactionDraft(date: day("2026-11-26"))
        draft.payee = "Mark"
        draft.withdrawal = "400"
        draft.category = toCurrent
        draft.cleared = true
        let (out, completion) = try draft.addCompleting(to: joint, in: context, locale: Locale(identifier: "en_GB"))
        let into = try #require(Transfers.partner(of: out, in: context))
        #expect(completion?.created == true && completion?.partner === into)
        #expect(into.account === current && into.amount == 400 && into.payee == "Mark" && into.category === toJoint)
        #expect(!into.cleared, "the other account's statement has not shown it yet")
        #expect(joint.balance == -400 && current.balance == 400)
        // Undo takes the other half away again.
        Transfers.undo(try #require(completion), of: out, in: context)
        try context.save()
        #expect(out.transferUUID == nil && current.balance == 0)
    }

    @Test("A transfer category finds the half that is already in the other account")
    func categoryLinksExisting() throws {
        let (joint, current, toCurrent, _) = book()
        let arrived = Transaction(account: current, date: day("2026-03-28"), payee: "Mark", amount: 350)
        let unrelated = Transaction(account: current, date: day("2026-04-20"), payee: "Mark", amount: 350)
        [arrived, unrelated].forEach(context.insert)
        let sent = Transaction(account: joint, date: day("2026-03-26"), payee: "Mark", amount: -350, category: toCurrent)
        context.insert(sent)
        let completion = try #require(Transfers.complete(sent, in: context))
        #expect(!completion.created && completion.partner === arrived)
        #expect(sent.transferUUID == arrived.uuid && arrived.transferUUID == sent.uuid && unrelated.transferUUID == nil)
        #expect(current.transactions.count == 2 && Day.string(arrived.date) == "2026-03-28")
        #expect(Transfers.complete(sent, in: context) == nil)
        Transfers.undo(completion, of: sent, in: context)
        #expect(arrived.transferUUID == nil && current.transactions.count == 2)
    }

    @Test("Repair gives one-sided transfers and schedules their other side, once")
    func repair() throws {
        let (joint, current, toCurrent, _) = book()
        let sent = Transaction(account: joint, date: day("2026-11-26"), payee: "Mark", amount: -400, category: toCurrent)
        let own = Transaction(account: current, date: day("2026-11-26"), payee: "Odd", amount: -5, category: toCurrent)
        let monthly = ScheduledTransaction(account: joint, payee: "Mark", amount: -400, rrule: "FREQ=MONTHLY;BYMONTHDAY=26")
        monthly.category = toCurrent
        monthly.nextDueDate = day("2026-12-26")
        [sent, own].forEach(context.insert)
        context.insert(monthly)
        #expect(Transfers.repair(in: context) == 2)
        #expect(monthly.transferToAccount === current)
        #expect(Transfers.partner(of: sent, in: context)?.account === current && current.balance == 395)
        #expect(own.transferUUID == nil, "a category naming the transaction's own account is no transfer")
        #expect(Transfers.repair(in: context) == 0)
        let rows = Forecast.rows(for: current, schedules: [monthly], through: day("2027-01-31"), today: day("2026-11-29"))
        #expect(rows.map(\.amount) == [400, 400] && rows.allSatisfy(\.isTransfer))
    }

    @Test("A schedule filed under Transfer > Account transfers to that account")
    func scheduleCategory() throws {
        let (joint, current, toCurrent, _) = book()
        var draft = ScheduleDraft(account: joint)
        draft.payee = "Mark"
        draft.withdrawal = "400"
        draft.category = toCurrent
        let schedule = try draft.make(in: context, locale: Locale(identifier: "en_GB"))
        #expect(schedule.transferToAccount === current)
        let made = try #require(try Scheduling.record(schedule, in: context, locale: Locale(identifier: "en_GB")))
        #expect(Transfers.partner(of: made, in: context)?.account === current && current.transactions.count == 1)
    }
}

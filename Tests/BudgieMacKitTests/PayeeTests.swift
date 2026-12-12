import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-019 and S-020.
@MainActor
@Suite("Payees")
struct PayeeTests {
    let container = try! BudgieSchema.inMemory()
    var context: ModelContext { container.mainContext }

    private func setUp() -> (Payee, Transaction) {
        let account = Account(name: "Bank")
        context.insert(account)
        let payee = Payee(name: "Corner Grocer", amount: -70)
        context.insert(payee)
        let transaction = Transaction(account: account, payee: "Corner Grocer", amount: -70)
        context.insert(transaction)
        return (payee, transaction)
    }

    @Test("Renaming can update existing transactions with the old name")
    func renameUpdates() throws {
        let (payee, transaction) = setUp()
        var draft = PayeeDraft(payee)
        draft.name = "Corner Shop"
        PayeeEditing.save(draft, to: payee, updatingTransactions: true, in: context)
        #expect(payee.name == "Corner Shop" && transaction.payee == "Corner Shop")
    }

    @Test("Renaming without updating leaves past transactions alone")
    func renameOnly() throws {
        let (payee, transaction) = setUp()
        var draft = PayeeDraft(payee)
        draft.name = "Corner Shop"
        PayeeEditing.save(draft, to: payee, updatingTransactions: false, in: context)
        #expect(payee.name == "Corner Shop" && transaction.payee == "Corner Grocer")
    }

    @Test("Renaming to an existing name merges the two")
    func merge() throws {
        let (payee, transaction) = setUp()
        let other = Payee(name: "Big Supermarket")
        context.insert(other)
        try context.save()
        var draft = PayeeDraft(payee)
        draft.name = "big supermarket"
        let kept = PayeeEditing.save(draft, to: payee, updatingTransactions: true, in: context)
        try context.save()
        #expect(kept === other && other.amount == -70)
        #expect(try context.fetch(FetchDescriptor<Payee>()).map(\.name) == ["Big Supermarket"])
        #expect(transaction.payee == "Big Supermarket")
    }

    @Test("Deleting a payee keeps its text on past transactions")
    func delete() throws {
        let (payee, transaction) = setUp()
        context.delete(payee)
        try context.save()
        #expect(transaction.payee == "Corner Grocer")
        #expect(try context.fetchCount(FetchDescriptor<Payee>()) == 0)
    }

    // S-081
    @Test("Saving makes the category and amount the payee's defaults, replacing older ones")
    func rememberReplaces() throws {
        let (payee, _) = setUp()
        let food = Category(name: "Food"), treats = Category(name: "Treats")
        context.insert(food); context.insert(treats)
        payee.category = food
        let before = PayeeEditing.remember("corner  grocer", category: treats, amount: -12.5, in: context)
        #expect(payee.category === treats && payee.amount == Decimal(string: "-12.5")!)
        #expect(try context.fetchCount(FetchDescriptor<Payee>()) == 1)
        before?.restore(in: context)
        #expect(payee.category === food && payee.amount == -70)
    }

    @Test("No category and a zero amount clear the defaults; the same values change nothing")
    func rememberClears() throws {
        let (payee, _) = setUp()
        #expect(PayeeEditing.remember("Corner Grocer", category: nil, amount: -70, in: context) == nil)
        PayeeEditing.remember("Corner Grocer", category: nil, amount: 0, in: context)
        #expect(payee.category == nil && payee.amount == nil)
    }

    @Test("A new name becomes a payee with these defaults; Undo removes it")
    func rememberAdds() throws {
        let food = Category(name: "Food")
        context.insert(food)
        let added = PayeeEditing.remember("Baker", category: food, amount: -3, in: context)
        let payee = try #require(added?.payee)
        #expect(added?.wasNew == true && payee.name == "Baker" && payee.category === food && payee.amount == -3)
        added?.restore(in: context)
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<Payee>()) == 0)
    }
}

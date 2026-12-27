import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit


/// S-012, S-013, S-014.
@MainActor
@Suite("Suggestions and transfers")
struct SuggestionTests {
    let container = try! BudgieSchema.inMemory()
    var context: ModelContext { container.mainContext }
    let uk = Locale(identifier: "en_GB")

    @Test("Categories match on their full path, parents included")
    func categories() {
        let household = Category(name: "Household")
        let groceries = Category(name: "Groceries", parent: household)
        let gifts = Category(name: "Gifts")
        let gone = Category(name: "Grocery Old")
        gone.softDeleted = true
        let all = [household, groceries, gifts, gone]
        #expect(Suggestions.categories(all, matching: "gro").map(\.path) == ["Household > Groceries"])
        #expect(Suggestions.categories(all, matching: "house").map(\.path) == ["Household", "Household > Groceries"])
        #expect(Suggestions.category(named: "household > groceries", in: all) === groceries)
        #expect(Suggestions.category(named: "gifts", in: all) === gifts)
        #expect(Suggestions.category(named: "Grocery Old", in: all) == nil)
    }

    @Test("Payees match anywhere in the name")
    func payees() {
        let all = [Payee(name: "Corner Grocer"), Payee(name: "Big Supermarket"), Payee(name: "Grocer's Outlet")]
        #expect(Suggestions.payees(all, matching: "grocer").map(\.name) == ["Corner Grocer", "Grocer's Outlet"])
        #expect(Suggestions.payees(all, matching: " ").isEmpty)
    }

    @Test("With autofill on, a payee's category and amount replace what was typed")
    func autofillOn() {
        let groceries = Category(name: "Groceries")
        let payee = Payee(name: "Corner Grocer", category: groceries, amount: Decimal(string: "-70.2"))
        var draft = TransactionDraft()
        draft.fill(from: payee, autofill: true, locale: uk)
        #expect(draft.payee == "Corner Grocer" && draft.category === groceries && draft.withdrawal == "70.20")

        let other = Category(name: "Gifts")
        var typed = TransactionDraft()
        typed.category = other
        typed.deposit = "5"
        typed.fill(from: payee, autofill: true, locale: uk)
        #expect(typed.category === groceries && typed.withdrawal == "70.20" && typed.deposit.isEmpty)

        // A payee without defaults leaves what was typed.
        var kept = TransactionDraft()
        kept.category = other
        kept.deposit = "5"
        kept.fill(from: Payee(name: "Nobody"), autofill: true, locale: uk)
        #expect(kept.category === other && kept.deposit == "5" && kept.withdrawal.isEmpty)
    }

    @Test("Editing a transaction keeps its own amount and category, not the payee's defaults")
    func editKeepsLoadedValues() {
        let xmas = Category(name: "Xmas"), savings = Category(name: "Savings")
        let lysa = Payee(name: "Lysa", category: xmas, amount: -25)
        let transaction = Transaction(account: nil, payee: "Lysa", amount: Decimal(string: "2653.93")!, category: savings)
        var draft = TransactionDraft(transaction, locale: uk)
        let filledOnOpen = draft.payeeChanged(in: [lysa], autofill: true, locale: uk)
        #expect(!filledOnOpen)
        #expect(draft.deposit == "2653.93" && draft.withdrawal.isEmpty && draft.category === savings)

        // Picking a different payee still fills in its defaults.
        let grocer = Payee(name: "Corner Grocer", amount: -70)
        draft.payee = "Corner Grocer"
        let filledOnPick = draft.payeeChanged(in: [lysa, grocer], autofill: true, locale: uk)
        #expect(filledOnPick)
        #expect(draft.withdrawal == "70.00" && draft.deposit.isEmpty)
    }

    @Test("An adjustment keeps its amount when another payee is picked")
    func adjustmentKeepsAmount() {
        let fees = Category(name: "Bank Fees")
        let bank = Payee(name: "Bank", category: fees, amount: -25)
        var draft = TransactionDraft()
        draft.payee = "Reconciliation adjustment"
        draft.deposit = "2887.22"
        draft.openedPayee = draft.payee
        draft.keepsAmount = true
        draft.payee = "Bank"
        let filled = draft.payeeChanged(in: [bank], autofill: true, locale: uk)
        #expect(filled && draft.category === fees)
        #expect(draft.deposit == "2887.22" && draft.withdrawal.isEmpty)
    }

    @Test("With autofill off, only the name fills in")
    func autofillOff() {
        let payee = Payee(name: "Corner Grocer", category: Category(name: "Groceries"), amount: -70)
        var draft = TransactionDraft()
        draft.fill(from: payee, autofill: false, locale: uk)
        #expect(draft.payee == "Corner Grocer" && draft.category == nil && draft.withdrawal.isEmpty)
    }

    @Test("A transfer creates two linked transactions with opposite amounts")
    func transfer() throws {
        let current = Account(name: "Everyday Current"), saver = Account(name: "Rainy Day Saver")
        [current, saver].forEach(context.insert)
        let transferParent = Category(name: "Transfer", kind: .transfer)
        let toSaver = Category(name: "Rainy Day Saver", kind: .transfer, parent: transferParent)
        let toCurrent = Category(name: "Everyday Current", kind: .transfer, parent: transferParent)
        [transferParent, toSaver, toCurrent].forEach(context.insert)
        var draft = TransactionDraft()
        draft.payee = "Savings"
        draft.withdrawal = "100"
        draft.transferAccount = saver
        let out = try draft.add(to: current, in: context, locale: uk)
        let into = try #require(Transfers.partner(of: out, in: context))
        #expect(out.amount == -100 && into.amount == 100 && into.account === saver)
        #expect(Transfers.partner(of: into, in: context) === out)
        #expect(out.category === toSaver && into.category === toCurrent)
        #expect(out.isTransfer && into.isTransfer)
        #expect(current.balance == -100 && saver.balance == 100)
        #expect(!Transaction(account: current, payee: "Shop", amount: -1).isTransfer)
    }
}

import Foundation
import SwiftData

/// S-006 and S-007: what the transaction sheet edits.
public struct TransactionDraft {
    public enum Problem: Error, Equatable, Sendable {
        case noAmount, bothAmounts, notANumber

        public var message: String {
            switch self {
            case .noAmount: "Enter a withdrawal or a deposit."
            case .bothAmounts: "Enter a withdrawal or a deposit, not both."
            case .notANumber: "Enter the amount as a number, like 12.50."
            }
        }
    }

    public var date: Date
    public var payee = ""
    public var category: Category?
    /// Typing in one clears the other (the sheet does that).
    public var withdrawal = ""
    public var deposit = ""
    public var notes = ""
    public var cleared = false
    /// S-014: the other account of a transfer. Withdrawals go to it, deposits come from it.
    public var transferAccount: Account?
    /// The payee the sheet opened with. Loading a transaction, a schedule or
    /// an adjustment sets the payee too, and that must never fill in the
    /// payee's defaults over the values that were loaded.
    public var openedPayee = ""
    /// S-023: an Auto Balance adjustment's amount is the reconcile
    /// difference, so a payee's default amount never replaces it.
    public var keepsAmount = false

    public init(date: Date = Day.today) {
        self.date = date
    }

    /// Prefilled from a transaction, for Edit Transaction.
    public init(_ transaction: Transaction, locale: Locale = .current) {
        date = transaction.date
        payee = transaction.payee
        openedPayee = transaction.payee
        category = transaction.category
        let text = abs(transaction.amount).formatted(.number.precision(.fractionLength(2)).grouping(.never).locale(locale))
        if transaction.amount < 0 { withdrawal = text } else { deposit = text }
        notes = transaction.notes ?? ""
        cleared = transaction.cleared
    }

    /// The signed amount, or why there isn't one.
    public func amount(locale: Locale = .current) -> Result<Decimal, Problem> {
        let out = withdrawal.trimmingCharacters(in: .whitespaces)
        let into = deposit.trimmingCharacters(in: .whitespaces)
        switch (out.isEmpty, into.isEmpty) {
        case (true, true): return .failure(.noAmount)
        case (false, false): return .failure(.bothAmounts)
        case (false, true):
            guard let value = Money.parse(out, locale: locale) else { return .failure(.notANumber) }
            return .success(-abs(value))
        case (true, false):
            guard let value = Money.parse(into, locale: locale) else { return .failure(.notANumber) }
            return .success(abs(value))
        }
    }

    /// The same draft with a different withdrawal, for tests and scripts.
    public func with(withdrawal: String) -> TransactionDraft {
        var draft = self
        draft.withdrawal = withdrawal
        draft.deposit = ""
        return draft
    }

    /// "That's more than a year from today." A note only.
    public var isFarFromToday: Bool {
        abs(date.timeIntervalSince(Day.today)) > 366 * 86_400
    }

    /// Adds a transaction to `account`, creating a Payee for a new payee name.
    @discardableResult
    public func add(to account: Account, in context: ModelContext, locale: Locale = .current) throws(Problem) -> Transaction {
        try addCompleting(to: account, in: context, locale: locale).transaction
    }

    /// `add`, also saying which transfer half a "Transfer > <account name>"
    /// category found or made in the other account, so Undo can take it back.
    public func addCompleting(to account: Account, in context: ModelContext,
                              locale: Locale = .current) throws(Problem) -> (transaction: Transaction, completion: Transfers.Completion?) {
        let amount = try amount(locale: locale).get()
        let transaction = Transaction(account: account, date: date, payee: cleanPayee, amount: amount, category: category)
        apply(notesAndCleared: transaction)
        context.insert(transaction)
        var completion: Transfers.Completion?
        if let other = transferAccount, other !== account {
            // The other half: same date, payee, notes and status; the opposite amount.
            let partner = Transaction(account: other, date: date, payee: cleanPayee, amount: -amount)
            apply(notesAndCleared: partner)
            transaction.transferUUID = partner.uuid
            partner.transferUUID = transaction.uuid
            // Budgie files transfers under "Transfer > <account name>"; keep that when those categories exist.
            if transaction.category == nil { transaction.category = Transfers.category(naming: other, in: context) }
            partner.category = Transfers.category(naming: account, in: context)
            context.insert(partner)
            completion = Transfers.Completion(partner: partner, created: true)
        } else {
            // No account picked: a "Transfer > <account name>" category names it.
            completion = Transfers.complete(transaction, in: context)
        }
        rememberPayee(in: context)
        return (transaction, completion)
    }

    /// Writes the draft into an existing transaction.
    public func apply(to transaction: Transaction, in context: ModelContext, locale: Locale = .current) throws(Problem) {
        let amount = try amount(locale: locale).get()
        transaction.date = date
        transaction.payee = cleanPayee
        transaction.amount = amount
        transaction.category = category
        apply(notesAndCleared: transaction)
        transaction.updatedAt = .now
        rememberPayee(in: context)
    }

    private var cleanPayee: String {
        payee.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func apply(notesAndCleared transaction: Transaction) {
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        transaction.notes = notes.isEmpty ? nil : notes
        transaction.cleared = cleared || transaction.reconciled
    }

    private func rememberPayee(in context: ModelContext) {
        let name = cleanPayee
        guard !name.isEmpty else { return }
        let existing = (try? context.fetch(FetchDescriptor<Payee>())) ?? []
        guard !existing.contains(where: { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) else { return }
        context.insert(Payee(name: name))
    }
}

public extension Result {
    var isSuccess: Bool { if case .success = self { true } else { false } }
}

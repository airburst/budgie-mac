import Foundation
import SwiftData

/// S-019: what the payee sheet edits. The default amount is signed, like a
/// transaction: "-70.20" is a withdrawal.
public struct PayeeDraft {
    public var name = ""
    public var category: Category?
    public var amount = ""

    public init() {}

    public init(_ payee: Payee, locale: Locale = .current) {
        name = payee.name
        category = payee.category
        amount = payee.amount.map { $0.formatted(.number.precision(.fractionLength(2)).grouping(.never).locale(locale)) } ?? ""
    }

    public var cleanName: String { name.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    public func isValid(locale: Locale = .current) -> Bool {
        !cleanName.isEmpty && (amount.isEmpty || Money.parse(amount, locale: locale) != nil)
    }

    var parsedAmount: Decimal? { amount.trimmingCharacters(in: .whitespaces).isEmpty ? nil : Money.parse(amount) }
}

public enum PayeeEditing {
    /// Another payee already has this name (ignoring case): saving merges into it.
    public static func mergeTarget(for draft: PayeeDraft, editing: Payee?, in payees: [Payee]) -> Payee? {
        payees.first { $0 !== editing && $0.name.caseInsensitiveCompare(draft.cleanName) == .orderedSame }
    }

    /// Transactions still carrying a payee's name.
    public static func transactions(named name: String, in context: ModelContext) -> [Transaction] {
        (try? context.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.payee == name }))) ?? []
    }

    public static func add(_ draft: PayeeDraft, in context: ModelContext, locale: Locale = .current) -> Payee {
        let payee = Payee(name: draft.cleanName, category: draft.category, amount: draft.parsedAmount)
        context.insert(payee)
        return payee
    }

    /// Saves an edit. A new name can be written into past transactions too.
    /// Renaming to another payee's name merges: this payee goes, the other
    /// keeps its defaults (taking these where it has none). Returns the payee that remains.
    @discardableResult
    public static func save(_ draft: PayeeDraft, to payee: Payee, updatingTransactions: Bool, in context: ModelContext) -> Payee {
        let all = (try? context.fetch(FetchDescriptor<Payee>())) ?? []
        let target = mergeTarget(for: draft, editing: payee, in: all)
        let oldName = payee.name
        // Merging takes the other payee's exact name.
        let newName = target?.name ?? draft.cleanName
        if updatingTransactions, oldName != newName {
            for transaction in transactions(named: oldName, in: context) { transaction.payee = newName }
        }
        // S-063: future imports use the new name.
        ImportRuleBook.renamePayee(oldName, to: newName, in: context)
        if let target {
            if target.category == nil { target.category = draft.category }
            if target.amount == nil { target.amount = draft.parsedAmount }
            target.updatedAt = .now
            context.delete(payee)
            return target
        }
        payee.name = newName
        payee.category = draft.category
        payee.amount = draft.parsedAmount
        payee.updatedAt = .now
        return payee
    }
}

/// S-081: a payee's defaults follow what you last saved for it, as in Budgie.
/// Saving a transaction or schedule you entered makes its category and amount
/// the payee's defaults (no category and a zero amount clear them).
/// Imports and auto-posting leave defaults alone.
public struct PayeeDefaults {
    public let payee: Payee
    public let wasNew: Bool
    let category: Category?
    let amount: Decimal?

    /// Undo: puts back what the payee had, or removes a payee the save added.
    public func restore(in context: ModelContext) {
        if wasNew {
            context.delete(payee)
        } else {
            payee.category = category
            payee.amount = amount
            payee.updatedAt = .now
        }
    }
}

public extension PayeeEditing {
    /// Remembers `category` and `amount` for the payee named `name`, adding it
    /// if there is none. Returns what to put back for Undo, or nil when
    /// nothing changed.
    @discardableResult
    static func remember(_ name: String, category: Category?, amount: Decimal, in context: ModelContext) -> PayeeDefaults? {
        let name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !name.isEmpty else { return nil }
        let amount: Decimal? = amount == 0 ? nil : amount
        let all = (try? context.fetch(FetchDescriptor<Payee>())) ?? []
        guard let payee = all.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            let payee = Payee(name: name, category: category, amount: amount)
            context.insert(payee)
            return PayeeDefaults(payee: payee, wasNew: true, category: nil, amount: nil)
        }
        guard payee.category !== category || payee.amount != amount else { return nil }
        let before = PayeeDefaults(payee: payee, wasNew: false, category: payee.category, amount: payee.amount)
        payee.category = category
        payee.amount = amount
        payee.updatedAt = .now
        return before
    }
}

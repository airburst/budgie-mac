import Foundation
import SwiftData

// S-012 and S-013: type-ahead for categories and payees.
public enum Suggestions {
    /// Categories whose "Parent > Child" path contains the text, in path order.
    /// Parents can be picked too, as in Budgie.
    public static func categories(_ categories: [Category], matching text: String) -> [Category] {
        let text = text.trimmingCharacters(in: .whitespaces)
        let live = categories.filter { !$0.softDeleted }
        let matches = text.isEmpty ? live : live.filter { $0.path.localizedStandardContains(text) }
        return matches.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// The category whose path or name is exactly the text, ignoring case.
    public static func category(named text: String, in categories: [Category]) -> Category? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        let live = categories.filter { !$0.softDeleted }
        return live.first { $0.path.caseInsensitiveCompare(text) == .orderedSame }
            ?? live.first { $0.name.caseInsensitiveCompare(text) == .orderedSame }
    }

    /// Payees whose name contains the text, by name.
    public static func payees(_ payees: [Payee], matching text: String) -> [Payee] {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return [] }
        return payees.filter { $0.name.localizedStandardContains(text) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func payee(named text: String, in payees: [Payee]) -> Payee? {
        let text = text.trimmingCharacters(in: .whitespaces)
        return payees.first { $0.name.caseInsensitiveCompare(text) == .orderedSame }
    }
}

public extension TransactionDraft {
    /// S-013, S-082: picking a payee. With autofill on, its default category
    /// and amount replace what the sheet has, as in Budgie. A payee with no
    /// category or amount leaves that field as it is. An adjustment keeps
    /// its amount (`keepsAmount`).
    mutating func fill(from payee: Payee, autofill: Bool, locale: Locale = .current) {
        self.payee = payee.name
        guard autofill else { return }
        if let category = payee.category { self.category = category }
        if !keepsAmount, let amount = payee.amount, amount != 0 {
            let text = abs(amount).formatted(.number.precision(.fractionLength(2)).grouping(.never).locale(locale))
            if amount < 0 { withdrawal = text; deposit = "" } else { deposit = text; withdrawal = "" }
        }
    }

    /// The Payee field changed. When it now names a known payee other than
    /// the one the sheet opened with, that payee's defaults fill in. Returns
    /// whether they did.
    @discardableResult
    mutating func payeeChanged(in payees: [Payee], autofill: Bool, locale: Locale = .current) -> Bool {
        guard payee != openedPayee,
              let match = Suggestions.payee(named: payee, in: payees), match.name == payee else { return false }
        fill(from: match, autofill: autofill, locale: locale)
        return true
    }
}

public extension Transaction {
    /// Half of a transfer between two of your accounts, or filed under a
    /// Transfer category. Reports leave these out of spending and income.
    var isTransfer: Bool {
        transferUUID != nil || category?.kind == .transfer
    }
}

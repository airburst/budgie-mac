import Foundation
import SwiftData

/// A transfer is two linked transactions in two accounts (`transferUUID`).
/// Filing a transaction under "Transfer > <account name>" makes it one too:
/// the category names the other account.
public enum Transfers {
    /// The other half of a transfer.
    public static func partner(of transaction: Transaction, in context: ModelContext) -> Transaction? {
        guard let uuid = transaction.transferUUID else { return nil }
        return try? context.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.uuid == uuid })).first
    }

    /// S-007: after editing one half, the other half gets the same date and
    /// the opposite amount. Its payee, category and status stay its own.
    public static func syncPartner(of transaction: Transaction, in context: ModelContext) {
        guard let partner = partner(of: transaction, in: context) else { return }
        partner.date = transaction.date
        partner.amount = -transaction.amount
        partner.updatedAt = .now
    }

    /// The open account a "Transfer > <account name>" category names, unless
    /// it is `account` itself.
    public static func account(namedBy category: Category?, otherThan account: Account?, in context: ModelContext) -> Account? {
        guard let category, category.kind == .transfer, category.parent != nil else { return nil }
        let accounts = (try? context.fetch(FetchDescriptor<Account>())) ?? []
        guard let named = accounts.first(where: { !$0.softDeleted && $0.name == category.name }), named !== account else { return nil }
        return named
    }

    /// The "Transfer > <account name>" category for an account, when there is one.
    public static func category(naming account: Account, in context: ModelContext) -> Category? {
        let categories = (try? context.fetch(FetchDescriptor<Category>())) ?? []
        return categories.first { $0.kind == .transfer && $0.parent != nil && !$0.softDeleted && $0.name == account.name }
    }

    /// The other half that `complete` found or made.
    public struct Completion {
        public let partner: Transaction
        /// False when the partner was already in the other account's register.
        public let created: Bool
    }

    /// How far apart the two halves of one transfer can be dated when each
    /// was entered on its own (a payment sent on Friday can land on Monday).
    static let matchDays = 4

    /// Gives a transaction filed under "Transfer > <account name>" its other
    /// half in that account. An unlinked entry there with the opposite amount,
    /// dated within a few days, is the other half; otherwise a new, uncleared
    /// one is added. Nil when the transaction is linked already or its
    /// category names no other account.
    @discardableResult
    public static func complete(_ transaction: Transaction, in context: ModelContext) -> Completion? {
        guard transaction.transferUUID == nil, let account = transaction.account,
              let other = Transfers.account(namedBy: transaction.category, otherThan: account, in: context) else { return nil }
        func distance(_ candidate: Transaction) -> Int {
            abs(Day.calendar.dateComponents([.day], from: transaction.date, to: candidate.date).day ?? .max)
        }
        let waiting = other.transactions
            .filter { $0.transferUUID == nil && !$0.isDeleted && $0.amount == -transaction.amount && distance($0) <= matchDays }
            .min { (distance($0), $0.createdAt) < (distance($1), $1.createdAt) }
        let partner = waiting ?? Transaction(account: other, date: transaction.date, payee: transaction.payee, amount: -transaction.amount,
                                             category: category(naming: account, in: context))
        if waiting == nil {
            partner.notes = transaction.notes
            context.insert(partner)
        }
        transaction.transferUUID = partner.uuid
        partner.transferUUID = transaction.uuid
        return Completion(partner: partner, created: waiting == nil)
    }

    /// Takes back what `complete` did: a partner it made is deleted, one it
    /// found is left as it was.
    public static func undo(_ completion: Completion, of transaction: Transaction, in context: ModelContext) {
        transaction.transferUUID = nil
        if completion.created { context.delete(completion.partner) } else { completion.partner.transferUUID = nil }
    }

    /// Mends one-sided transfers in data from before the category alone made
    /// a transfer (and from Budgie files): scheduled transactions get their
    /// transfer account, and transactions their other half. Returns how many
    /// it changed; a second run changes nothing.
    @discardableResult
    public static func repair(in context: ModelContext) -> Int {
        var changed = 0
        let schedules = (try? context.fetch(FetchDescriptor<ScheduledTransaction>())) ?? []
        for schedule in schedules where schedule.transferToAccount == nil {
            guard let other = account(namedBy: schedule.category, otherThan: schedule.account, in: context) else { continue }
            schedule.transferToAccount = other
            changed += 1
        }
        let unlinked = (try? context.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.transferUUID == nil },
                                                                         sortBy: [SortDescriptor(\.date), SortDescriptor(\.createdAt)]))) ?? []
        for transaction in unlinked where transaction.category?.kind == .transfer {
            if complete(transaction, in: context) != nil { changed += 1 }
        }
        return changed
    }
}

/// Every field a user can edit, to put a transaction back on Undo.
public struct TransactionValues: Sendable {
    public var date: Date
    public var payee: String
    public var amount: Decimal
    public var categoryID: PersistentIdentifier?
    public var notes: String?
    public var cleared: Bool

    public init(_ transaction: Transaction) {
        date = transaction.date
        payee = transaction.payee
        amount = transaction.amount
        categoryID = transaction.category?.persistentModelID
        notes = transaction.notes
        cleared = transaction.cleared
    }

    public func restore(_ transaction: Transaction, in context: ModelContext) {
        transaction.date = date
        transaction.payee = payee
        transaction.amount = amount
        transaction.category = categoryID.flatMap { context.model(for: $0) as? Category }
        transaction.notes = notes
        transaction.cleared = cleared
    }
}

/// S-008: deleting transactions, with everything needed to bring them back.
public enum TransactionDeletion {
    /// A deleted transaction, field for field, so Undo can recreate it.
    public struct Record: Sendable {
        let uuid: UUID
        let accountID: PersistentIdentifier?
        let categoryID: PersistentIdentifier?
        let date: Date
        let payee: String
        let amount: Decimal
        let notes: String?
        let cleared: Bool
        let reconciled: Bool
        let transferUUID: UUID?
        let createdAt: Date
        let updatedAt: Date?

        init(_ transaction: Transaction) {
            uuid = transaction.uuid
            accountID = transaction.account?.persistentModelID
            categoryID = transaction.category?.persistentModelID
            date = transaction.date
            payee = transaction.payee
            amount = transaction.amount
            notes = transaction.notes
            cleared = transaction.cleared
            reconciled = transaction.reconciled
            transferUUID = transaction.transferUUID
            createdAt = transaction.createdAt
            updatedAt = transaction.updatedAt
        }
    }

    /// The selection plus the other half of every transfer in it.
    public static func expand(_ transactions: [Transaction], in context: ModelContext) -> [Transaction] {
        var result = transactions
        var seen = Set(transactions.map(\.uuid))
        for transaction in transactions {
            if let partner = Transfers.partner(of: transaction, in: context), seen.insert(partner.uuid).inserted {
                result.append(partner)
            }
        }
        return result
    }

    /// Deletes the transactions and their transfer partners. Returns records for Undo.
    public static func delete(_ transactions: [Transaction], in context: ModelContext) -> [Record] {
        let all = expand(transactions, in: context)
        let records = all.map(Record.init)
        all.forEach(context.delete)
        return records
    }

    /// Recreates deleted transactions with their own ids, so transfer links hold.
    @discardableResult
    public static func restore(_ records: [Record], in context: ModelContext) -> [Transaction] {
        records.map { record in
            let transaction = Transaction(account: record.accountID.flatMap { context.model(for: $0) as? Account },
                                          date: record.date, payee: record.payee, amount: record.amount,
                                          category: record.categoryID.flatMap { context.model(for: $0) as? Category })
            transaction.uuid = record.uuid
            transaction.notes = record.notes
            transaction.cleared = record.cleared
            transaction.reconciled = record.reconciled
            transaction.transferUUID = record.transferUUID
            transaction.createdAt = record.createdAt
            transaction.updatedAt = record.updatedAt
            context.insert(transaction)
            return transaction
        }
    }
}

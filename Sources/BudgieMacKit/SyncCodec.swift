import CoreFoundation
import Foundation
import SwiftData

// S-069: rows to and from the server's format (SPEC 5 and 6).
//
// `SyncTables` repeats `tables.json` (a test checks it against the copied
// contract). A row becomes `SyncFields`: typed values keyed by field name, in
// the table's field order when written as JSON. Decoding checks every field
// against SPEC 5 and refuses a bad row by table and id (`invalid_envelope`,
// SPEC 8.7) instead of crashing. Fields the table doesn't list are ignored
// (SPEC 5.6). Local-only data (pending reconciliation, bank text, import rules,
// account order) is never encoded, and writing a payload leaves it alone (SPEC 5.4).

/// Why a row from the server can't be used (SPEC 8.6, 8.7).
public enum SyncRowError: Error, Equatable, CustomStringConvertible, Sendable {
    case invalidEnvelope(table: String, publicId: String, reason: String)
    case missingReference(table: String, publicId: String, field: String, target: String)

    /// The SPEC's error code.
    public var code: String {
        switch self {
        case .invalidEnvelope: "invalid_envelope"
        case .missingReference: "missing_reference"
        }
    }

    public var description: String {
        switch self {
        case .invalidEnvelope(let table, let publicId, let reason): "\(code) \(table)/\(publicId): \(reason)"
        case .missingReference(let table, let publicId, let field, let target): "\(code) \(table)/\(publicId): \(field) → \(target)"
        }
    }
}

/// One field of a synced table, as `tables.json` lists it.
public struct SyncField: Equatable, Sendable {
    public enum Kind: String, Sendable { case uuid, string, number, integer, boolean, timestamp, date, month }
    public let name: String
    public let kind: Kind
    public let nullable: Bool
    public var enumValues: [String]? = nil
    /// The table a uuid field points at.
    public var references: String? = nil
}

/// The ten synced tables (SPEC 5.3; `tables.json` is normative).
public enum SyncTables {
    public struct Table: Sendable {
        public let tbl: String
        public let applyOrder: Int
        public let fields: [SyncField]
        public let secondPass: [String]
    }

    private static func field(_ name: String, _ kind: SyncField.Kind, null: Bool = false, enumValues: [String]? = nil, ref: String? = nil) -> SyncField {
        SyncField(name: name, kind: kind, nullable: null, enumValues: enumValues, references: ref)
    }

    private static let common = [field("publicId", .uuid), field("createdAt", .timestamp, null: true),
                                 field("updatedAt", .timestamp, null: true), field("deletedAt", .timestamp, null: true)]

    public static let all: [Table] = [
        Table(tbl: "accounts", applyOrder: 1, fields: common + [
            field("name", .string), field("number", .string, null: true),
            field("type", .string, enumValues: AccountType.allCases.map(\.rawValue)), field("balance", .number),
            field("currency", .string), field("notes", .string, null: true), field("interestRate", .number, null: true),
            field("creditLimit", .number, null: true), field("deleted", .boolean),
        ], secondPass: []),
        Table(tbl: "categories", applyOrder: 2, fields: common + [
            field("parentPublicId", .uuid, null: true, ref: "categories"), field("name", .string),
            field("expenseType", .string, enumValues: CategoryKind.allCases.map(\.rawValue)), field("deleted", .boolean),
        ], secondPass: ["parentPublicId"]),
        Table(tbl: "envelopes", applyOrder: 3, fields: common + [
            field("name", .string), field("active", .boolean), field("sortOrder", .integer),
        ], secondPass: []),
        Table(tbl: "transactions", applyOrder: 4, fields: common + [
            field("accountPublicId", .uuid, ref: "accounts"), field("categoryPublicId", .uuid, null: true, ref: "categories"),
            field("date", .date), field("payee", .string), field("amount", .number), field("notes", .string, null: true),
            field("cleared", .boolean), field("reconciled", .boolean),
            field("transferTransactionPublicId", .uuid, null: true, ref: "transactions"),
        ], secondPass: ["transferTransactionPublicId"]),
        Table(tbl: "account_reconciliations", applyOrder: 5, fields: common + [
            field("accountPublicId", .uuid, ref: "accounts"), field("date", .date), field("balance", .number),
            field("notes", .string, null: true),
        ], secondPass: []),
        Table(tbl: "scheduled_transactions", applyOrder: 6, fields: common + [
            field("accountPublicId", .uuid, ref: "accounts"), field("categoryPublicId", .uuid, null: true, ref: "categories"),
            field("payee", .string), field("amount", .number), field("rrule", .string), field("nextDueDate", .date, null: true),
            field("autoPost", .boolean), field("daysInAdvance", .integer, null: true), field("notes", .string, null: true),
            field("active", .boolean), field("transferToAccountPublicId", .uuid, null: true, ref: "accounts"),
        ], secondPass: []),
        Table(tbl: "payees", applyOrder: 7, fields: common + [
            field("name", .string), field("categoryPublicId", .uuid, null: true, ref: "categories"),
            field("amount", .number, null: true),
        ], secondPass: []),
        Table(tbl: "envelope_categories", applyOrder: 8, fields: common + [
            field("envelopePublicId", .uuid, ref: "envelopes"), field("categoryPublicId", .uuid, ref: "categories"),
        ], secondPass: []),
        Table(tbl: "budget_allocations", applyOrder: 9, fields: common + [
            field("envelopePublicId", .uuid, ref: "envelopes"), field("month", .month), field("assigned", .number),
        ], secondPass: []),
        Table(tbl: "budget_transfers", applyOrder: 10, fields: common + [
            field("fromEnvelopePublicId", .uuid, ref: "envelopes"), field("toEnvelopePublicId", .uuid, ref: "envelopes"),
            field("month", .month), field("amount", .number), field("notes", .string, null: true),
        ], secondPass: []),
    ]

    public static func table(_ tbl: String) -> Table? { all.first { $0.tbl == tbl } }

    /// The tables whose rows are soft deleted and carry `deleted` (SPEC 5.5).
    public static let softDeleted: Set<String> = ["accounts", "categories"]

    /// The model for each table.
    static let models: [String: any SyncedRow.Type] = [
        "accounts": Account.self, "categories": Category.self, "envelopes": Envelope.self, "transactions": Transaction.self,
        "account_reconciliations": AccountReconciliation.self, "scheduled_transactions": ScheduledTransaction.self,
        "payees": Payee.self, "envelope_categories": EnvelopeCategory.self, "budget_allocations": BudgetAllocation.self,
        "budget_transfers": BudgetTransfer.self,
    ]
}

/// One value of a payload, already checked against its field (SPEC 5.1).
public enum SyncValue: Equatable, Sendable {
    case null
    case string(String)
    case number(Decimal)
    case integer(Int)
    case bool(Bool)
    case uuid(UUID)
    /// A `timestamp`, to the second.
    case timestamp(Date)
    /// A `date`, at midnight UTC (`Day`).
    case date(Date)
    /// A `month`, "2026-12".
    case month(String)
}

/// A whole payload: typed values for every field of the table.
public struct SyncFields: Equatable, Sendable {
    public let table: String
    public var values: [String: SyncValue]

    public init(table: String, values: [String: SyncValue]) {
        self.table = table
        self.values = values
    }

    public subscript(name: String) -> SyncValue { values[name] ?? .null }

    public var publicId: UUID? { if case .uuid(let id) = self["publicId"] { id } else { nil } }
    public var deletedAt: Date? { if case .timestamp(let date) = self["deletedAt"] { date } else { nil } }
    public var isDeleted: Bool { deletedAt != nil }

    func string(_ name: String) -> String { if case .string(let text) = self[name] { text } else { "" } }
    func optionalString(_ name: String) -> String? { if case .string(let text) = self[name] { text } else { nil } }
    func decimal(_ name: String) -> Decimal { optionalDecimal(name) ?? 0 }
    func optionalDecimal(_ name: String) -> Decimal? { if case .number(let value) = self[name] { value } else { nil } }
    func optionalInt(_ name: String) -> Int? { if case .integer(let value) = self[name] { value } else { nil } }
    func bool(_ name: String) -> Bool { if case .bool(let value) = self[name] { value } else { false } }
    func uuid(_ name: String) -> UUID? { if case .uuid(let id) = self[name] { id } else { nil } }
    func timestamp(_ name: String) -> Date? { if case .timestamp(let date) = self[name] { date } else { nil } }
    func day(_ name: String) -> Date? { if case .date(let date) = self[name] { date } else { nil } }
    func month(_ name: String) -> String { if case .month(let text) = self[name] { text } else { "" } }

    /// The payload as JSON, fields in `tables.json` order.
    var json: BudgieExport.JSON {
        let fields = SyncTables.table(table)?.fields ?? []
        return .object(fields.map { ($0.name, SyncCodec.json(self[$0.name])) })
    }

    public var jsonData: Data { Data(json.text.utf8) }
}

/// One synced row version on the wire (SPEC 6).
public struct SyncEnvelope: Equatable, Sendable {
    public let tbl: String
    public let publicId: UUID
    public let hlc: HLC
    public let deleted: Bool
    public let payload: SyncFields

    public init(hlc: HLC, payload: SyncFields) {
        self.tbl = payload.table
        self.publicId = payload.publicId ?? UUID()
        self.hlc = hlc
        self.deleted = payload.isDeleted
        self.payload = payload
    }

    var json: BudgieExport.JSON {
        .object([("tbl", .string(tbl)), ("publicId", .string(BudgieExport.id(publicId))), ("hlc", .string(hlc.text)),
                 ("deleted", .bool(deleted)), ("payload", payload.json)])
    }

    public var jsonData: Data { Data(json.text.utf8) }
}

public enum SyncCodec {
    // MARK: Decoding

    /// Reads an envelope from parsed JSON, checks it (SPEC 6, 8.7) and makes
    /// its delete fields agree with `deleted` (SPEC 5.5).
    public static func envelope(_ object: Any) throws(SyncRowError) -> SyncEnvelope {
        guard let object = object as? [String: Any] else { throw .invalidEnvelope(table: "?", publicId: "?", reason: "not an object") }
        let tbl = object["tbl"] as? String ?? "?"
        let id = object["publicId"] as? String ?? "?"
        func bad(_ reason: String) -> SyncRowError { .invalidEnvelope(table: tbl, publicId: id, reason: reason) }
        guard SyncTables.table(tbl) != nil else { throw bad("unknown table") }
        guard HLC.isDeviceID(id), let publicId = UUID(uuidString: id) else { throw bad("publicId is not a lowercase uuid") }
        guard let hlcText = object["hlc"] as? String, let hlc = HLC(hlcText) else { throw bad("hlc is not valid") }
        guard let deleted = boolean(object["deleted"]) else { throw bad("deleted is not a boolean") }
        guard let raw = object["payload"] as? [String: Any] else { throw bad("payload is not an object") }
        var payload = try fields(table: tbl, publicId: id, raw)
        // The envelope's id wins (SPEC 5.2); its `deleted` is authoritative (SPEC 5.5).
        payload.values["publicId"] = .uuid(publicId)
        if deleted {
            if payload.deletedAt == nil { payload.values["deletedAt"] = .timestamp(second(hlc.wallDate)) }
        } else {
            payload.values["deletedAt"] = .null
        }
        if SyncTables.softDeleted.contains(tbl) { payload.values["deleted"] = .bool(deleted) }
        return SyncEnvelope(hlc: hlc, payload: payload)
    }

    /// Checks a payload against its table (SPEC 5); fields the table doesn't list are ignored (SPEC 5.6).
    public static func fields(table: String, publicId: String, _ payload: [String: Any]) throws(SyncRowError) -> SyncFields {
        guard let spec = SyncTables.table(table) else { throw .invalidEnvelope(table: table, publicId: publicId, reason: "unknown table") }
        var values: [String: SyncValue] = [:]
        for field in spec.fields {
            guard let raw = payload[field.name] else {
                throw .invalidEnvelope(table: table, publicId: publicId, reason: "\(field.name) is missing")
            }
            guard let value = value(raw, as: field) else {
                throw .invalidEnvelope(table: table, publicId: publicId, reason: "\(field.name) is not a valid \(field.nullable ? "nullable " : "")\(field.kind.rawValue)")
            }
            values[field.name] = value
        }
        return SyncFields(table: table, values: values)
    }

    /// Parses a payload stored as JSON text (a deleted row's last payload).
    public static func fields(table: String, publicId: String, data: Data) throws(SyncRowError) -> SyncFields {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw .invalidEnvelope(table: table, publicId: publicId, reason: "payload is not a JSON object")
        }
        return try fields(table: table, publicId: publicId, object)
    }

    static func value(_ raw: Any, as field: SyncField) -> SyncValue? {
        if raw is NSNull { return field.nullable ? .null : nil }
        switch field.kind {
        case .uuid:
            guard let text = raw as? String, HLC.isDeviceID(text), let id = UUID(uuidString: text) else { return nil }
            return .uuid(id)
        case .string:
            guard let text = raw as? String else { return nil }
            if let allowed = field.enumValues, !allowed.contains(text) { return nil }
            return .string(text)
        case .number:
            guard let double = number(raw), double.isFinite else { return nil }
            return .number(BudgieImport.money(double))
        case .integer:
            guard let double = number(raw), double == double.rounded(), double >= Double(Int32.min), double <= Double(Int32.max) else { return nil }
            return .integer(Int(double))
        case .boolean:
            return boolean(raw).map(SyncValue.bool)
        case .timestamp:
            return (raw as? String).flatMap(timestamp).map(SyncValue.timestamp)
        case .date:
            guard let text = raw as? String, text.utf8.count == 10, let date = Day.parse(text), Day.string(date) == text else { return nil }
            return .date(date)
        case .month:
            guard let text = raw as? String, text.utf8.count == 7, let date = Day.parse(text + "-01"), Day.string(date) == text + "-01" else { return nil }
            return .month(text)
        }
    }

    /// A JSON number that isn't a boolean.
    private static func number(_ raw: Any) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    /// A JSON `true` or `false`, never 0 or 1.
    private static func boolean(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// "2026-11-22 10:15:30", UTC, an existing moment (not 2026-02-31).
    static func timestamp(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        guard bytes.count == 19, bytes[10] == UInt8(ascii: " "), let date = Day.parse(String(text.prefix(10))),
              Day.string(date) == String(text.prefix(10)) else { return nil }
        let time = text.dropFirst(11).split(separator: ":", omittingEmptySubsequences: false)
        guard time.count == 3, time.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let hour = Int(time[0]), let minute = Int(time[1]), let secs = Int(time[2]),
              hour < 24, minute < 60, secs < 60 else { return nil }
        return date.addingTimeInterval(Double(hour * 3600 + minute * 60 + secs))
    }

    /// Drops the fraction of a second, as the timestamp format does.
    static func second(_ date: Date) -> Date { Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)) }

    // MARK: Encoding

    static func json(_ value: SyncValue) -> BudgieExport.JSON {
        switch value {
        case .null: .null
        case .string(let text), .month(let text): .string(text)
        case .number(let number): .number(number)
        case .integer(let int): .number(Decimal(int))
        case .bool(let flag): .bool(flag)
        case .uuid(let id): .string(BudgieExport.id(id))
        case .timestamp(let date): .string(BudgieExport.timestamp(date))
        case .date(let date): .string(Day.string(date))
        }
    }

    static func ref(_ uuid: UUID?) -> SyncValue { uuid.map(SyncValue.uuid) ?? .null }
    static func text(_ value: String?) -> SyncValue { value.map(SyncValue.string) ?? .null }
    static func number(_ value: Decimal?) -> SyncValue { value.map(SyncValue.number) ?? .null }
    static func day(_ value: Date?) -> SyncValue { value.map(SyncValue.date) ?? .null }
    static func time(_ value: Date?) -> SyncValue { value.map { .timestamp(second($0)) } ?? .null }

    /// A row's payload. A live row is deleted only if soft deleted; `deletedAt`
    /// is set exactly when it is deleted (SPEC 5.5).
    /// The payload of a synced model; nil for a model that never syncs.
    public static func payload(of model: any PersistentModel) -> SyncFields? {
        (model as? any SyncedRow).map { fields(of: $0) }
    }

    static func fields(of row: any SyncedRow, deletedAt: Date? = nil) -> SyncFields {
        let stamp = deletedAt ?? row.softDeletedAt
        var values = row.syncValues()
        values["publicId"] = .uuid(row.uuid)
        values["createdAt"] = time(row.createdAt)
        values["updatedAt"] = time(row.updatedAt)
        values["deletedAt"] = time(stamp)
        if SyncTables.softDeleted.contains(type(of: row).syncTable) { values["deleted"] = .bool(stamp != nil) }
        return SyncFields(table: type(of: row).syncTable, values: values)
    }

    // MARK: Writing into the store

    /// Writes a checked payload over a row: its fields and references, and
    /// `createdAt` (kept when the payload has none) and `updatedAt` as sent.
    /// Never touches local-only data or the sync bookkeeping.
    static func write(_ fields: SyncFields, into row: any SyncedRow, refs: SyncReferences) throws(SyncRowError) {
        if let created = fields.timestamp("createdAt") { row.createdAt = created }
        row.updatedAt = fields.timestamp("updatedAt")
        try row.applySync(fields, refs: refs)
    }

    /// A new, empty row of `table` with this id, inserted into the context.
    static func insertRow(table: String, uuid: UUID, into context: ModelContext) -> (any SyncedRow)? {
        guard let model = SyncTables.models[table] else { return nil }
        let row = model.syncNew()
        row.uuid = uuid
        context.insert(row)
        return row
    }
}

/// Finds rows by id while a payload is written, so references resolve (SPEC 8.6).
final class SyncReferences {
    private let context: ModelContext
    private var indexes: [String: [UUID: any SyncedRow]] = [:]

    init(context: ModelContext) { self.context = context }

    private func index<T: SyncedRow>(_ type: T.Type) -> [UUID: any SyncedRow] {
        if let index = indexes[T.syncTable] { return index }
        let rows = (try? context.fetch(FetchDescriptor<T>())) ?? []
        let index = Dictionary(rows.map { ($0.uuid, $0 as any SyncedRow) }, uniquingKeysWith: { first, _ in first })
        indexes[T.syncTable] = index
        return index
    }

    func find<T: SyncedRow>(_ type: T.Type, _ uuid: UUID) -> T? { index(type)[uuid] as? T }

    /// The row of `table` with this id, if this Mac has it.
    func find(table: String, _ uuid: UUID) -> (any SyncedRow)? {
        guard let model = SyncTables.models[table] else { return nil }
        func open<T: SyncedRow>(_ type: T.Type) -> (any SyncedRow)? { find(type, uuid) }
        return open(model)
    }

    /// Every row of `table` this Mac has (live, or soft deleted).
    func all(table: String) -> [any SyncedRow] {
        guard let model = SyncTables.models[table] else { return [] }
        func open<T: SyncedRow>(_ type: T.Type) -> [any SyncedRow] { Array(index(type).values) }
        return open(model)
    }

    /// A row deleted while writing a pull: nothing may point at it any more.
    func unregister(_ row: any SyncedRow) {
        indexes[type(of: row).syncTable]?[row.uuid] = nil
    }

    /// Rows inserted while writing a pull, so later rows can point at them.
    func register(_ row: any SyncedRow) {
        func add<T: SyncedRow>(_ row: T) {
            _ = index(T.self)
            indexes[T.syncTable]?[row.uuid] = row
        }
        add(row)
    }

    /// The row a reference field points at; nil when the field is null.
    func ref<T: SyncedRow>(_ type: T.Type, _ field: String, in fields: SyncFields) throws(SyncRowError) -> T? {
        guard let uuid = fields.uuid(field) else { return nil }
        guard let row = find(type, uuid) else {
            throw .missingReference(table: fields.table, publicId: fields.publicId.map(BudgieExport.id) ?? "?", field: field, target: T.syncTable)
        }
        return row
    }
}

// MARK: - Each model's fields

extension Account: SyncedRow {
    static var syncTable: String { "accounts" }
    static func syncNew() -> Account { Account(name: "") }
    var softDeletedAt: Date? { softDeleted ? (syncDeletedAt ?? syncEditedAt ?? updatedAt ?? createdAt) : nil }
    func noteSoftDelete(at now: Date) { syncDeletedAt = softDeleted ? (syncDeletedAt ?? now) : nil }
    func syncValues() -> [String: SyncValue] {
        ["name": .string(name), "number": SyncCodec.text(number), "type": .string(typeRaw), "balance": .number(openingBalance),
         "currency": .string(currency), "notes": SyncCodec.text(notes), "interestRate": SyncCodec.number(interestRate),
         "creditLimit": SyncCodec.number(creditLimit)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        name = fields.string("name"); number = fields.optionalString("number"); typeRaw = fields.string("type")
        openingBalance = fields.decimal("balance"); currency = fields.string("currency"); notes = fields.optionalString("notes")
        interestRate = fields.optionalDecimal("interestRate"); creditLimit = fields.optionalDecimal("creditLimit")
        softDeleted = fields.bool("deleted"); syncDeletedAt = fields.deletedAt
    }
}

extension Category: SyncedRow {
    static var syncTable: String { "categories" }
    static func syncNew() -> Category { Category(name: "") }
    var softDeletedAt: Date? { softDeleted ? (syncDeletedAt ?? syncEditedAt ?? updatedAt ?? createdAt) : nil }
    func noteSoftDelete(at now: Date) { syncDeletedAt = softDeleted ? (syncDeletedAt ?? now) : nil }
    func syncValues() -> [String: SyncValue] {
        ["parentPublicId": SyncCodec.ref(parent?.uuid), "name": .string(name), "expenseType": .string(kindRaw)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        parent = try refs.ref(Category.self, "parentPublicId", in: fields)
        name = fields.string("name"); kindRaw = fields.string("expenseType")
        softDeleted = fields.bool("deleted"); syncDeletedAt = fields.deletedAt
    }
}

extension Envelope: SyncedRow {
    static var syncTable: String { "envelopes" }
    static func syncNew() -> Envelope { Envelope(name: "") }
    func syncValues() -> [String: SyncValue] {
        ["name": .string(name), "active": .bool(active), "sortOrder": .integer(sortOrder)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        name = fields.string("name"); active = fields.bool("active"); sortOrder = fields.optionalInt("sortOrder") ?? 0
    }
}

extension Transaction: SyncedRow {
    static var syncTable: String { "transactions" }
    static func syncNew() -> Transaction { Transaction(account: nil, payee: "", amount: 0) }
    func syncValues() -> [String: SyncValue] {
        ["accountPublicId": SyncCodec.ref(account?.uuid), "categoryPublicId": SyncCodec.ref(category?.uuid),
         "date": .date(date), "payee": .string(payee), "amount": .number(amount), "notes": SyncCodec.text(notes),
         "cleared": .bool(cleared), "reconciled": .bool(reconciled), "transferTransactionPublicId": SyncCodec.ref(transferUUID)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        account = try refs.ref(Account.self, "accountPublicId", in: fields)
        category = try refs.ref(Category.self, "categoryPublicId", in: fields)
        date = fields.day("date") ?? date; payee = fields.string("payee"); amount = fields.decimal("amount")
        notes = fields.optionalString("notes"); cleared = fields.bool("cleared"); reconciled = fields.bool("reconciled")
        // A uuid, not a relationship: the other half may arrive later in the pull (SPEC 8.5).
        transferUUID = fields.uuid("transferTransactionPublicId")
    }
}

extension AccountReconciliation: SyncedRow {
    static var syncTable: String { "account_reconciliations" }
    static func syncNew() -> AccountReconciliation { AccountReconciliation(account: nil, date: Day.today, balance: 0) }
    func syncValues() -> [String: SyncValue] {
        ["accountPublicId": SyncCodec.ref(account?.uuid), "date": .date(date), "balance": .number(balance), "notes": SyncCodec.text(notes)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        account = try refs.ref(Account.self, "accountPublicId", in: fields)
        date = fields.day("date") ?? date; balance = fields.decimal("balance"); notes = fields.optionalString("notes")
    }
}

extension ScheduledTransaction: SyncedRow {
    static var syncTable: String { "scheduled_transactions" }
    static func syncNew() -> ScheduledTransaction { ScheduledTransaction(account: nil, payee: "", amount: 0, rrule: "") }
    func syncValues() -> [String: SyncValue] {
        ["accountPublicId": SyncCodec.ref(account?.uuid), "categoryPublicId": SyncCodec.ref(category?.uuid),
         "payee": .string(payee), "amount": .number(amount), "rrule": .string(rrule), "nextDueDate": SyncCodec.day(nextDueDate),
         "autoPost": .bool(autoPost), "daysInAdvance": daysInAdvance.map(SyncValue.integer) ?? .null,
         "notes": SyncCodec.text(notes), "active": .bool(active), "transferToAccountPublicId": SyncCodec.ref(transferToAccount?.uuid)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        account = try refs.ref(Account.self, "accountPublicId", in: fields)
        category = try refs.ref(Category.self, "categoryPublicId", in: fields)
        payee = fields.string("payee"); amount = fields.decimal("amount"); rrule = fields.string("rrule")
        nextDueDate = fields.day("nextDueDate"); autoPost = fields.bool("autoPost"); daysInAdvance = fields.optionalInt("daysInAdvance")
        notes = fields.optionalString("notes"); active = fields.bool("active")
        transferToAccount = try refs.ref(Account.self, "transferToAccountPublicId", in: fields)
    }
}

extension Payee: SyncedRow {
    static var syncTable: String { "payees" }
    static func syncNew() -> Payee { Payee(name: "") }
    func syncValues() -> [String: SyncValue] {
        ["name": .string(name), "categoryPublicId": SyncCodec.ref(category?.uuid), "amount": SyncCodec.number(amount)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        name = fields.string("name"); category = try refs.ref(Category.self, "categoryPublicId", in: fields)
        amount = fields.optionalDecimal("amount")
    }
}

extension EnvelopeCategory: SyncedRow {
    static var syncTable: String { "envelope_categories" }
    static func syncNew() -> EnvelopeCategory { EnvelopeCategory(envelope: nil, category: nil) }
    func syncValues() -> [String: SyncValue] {
        ["envelopePublicId": SyncCodec.ref(envelope?.uuid), "categoryPublicId": SyncCodec.ref(category?.uuid)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        envelope = try refs.ref(Envelope.self, "envelopePublicId", in: fields)
        category = try refs.ref(Category.self, "categoryPublicId", in: fields)
    }
}

extension BudgetAllocation: SyncedRow {
    static var syncTable: String { "budget_allocations" }
    static func syncNew() -> BudgetAllocation { BudgetAllocation(envelope: nil, month: "", assigned: 0) }
    func syncValues() -> [String: SyncValue] {
        ["envelopePublicId": SyncCodec.ref(envelope?.uuid), "month": .month(month), "assigned": .number(assigned)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        envelope = try refs.ref(Envelope.self, "envelopePublicId", in: fields)
        month = fields.month("month"); assigned = fields.decimal("assigned")
    }
}

extension BudgetTransfer: SyncedRow {
    static var syncTable: String { "budget_transfers" }
    static func syncNew() -> BudgetTransfer { BudgetTransfer(from: nil, to: nil, month: "", amount: 0) }
    func syncValues() -> [String: SyncValue] {
        ["fromEnvelopePublicId": SyncCodec.ref(fromEnvelope?.uuid), "toEnvelopePublicId": SyncCodec.ref(toEnvelope?.uuid),
         "month": .month(month), "amount": .number(amount), "notes": SyncCodec.text(notes)]
    }
    func applySync(_ fields: SyncFields, refs: SyncReferences) throws(SyncRowError) {
        fromEnvelope = try refs.ref(Envelope.self, "fromEnvelopePublicId", in: fields)
        toEnvelope = try refs.ref(Envelope.self, "toEnvelopePublicId", in: fields)
        month = fields.month("month"); amount = fields.decimal("amount"); notes = fields.optionalString("notes")
    }
}

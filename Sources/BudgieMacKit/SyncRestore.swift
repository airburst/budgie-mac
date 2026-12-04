import Foundation
import SwiftData

// S-079: restoring a backup, or Import Budgie Data, while synced, as Budgie's
// `SyncedImportDialog.tsx`. "Restore wins": the file replaces this Mac's data
// and goes to every device.
//
// 1. Check: the file goes into a scratch store in memory, and every row must
//    encode for sync (SPEC 5) with its references among them. A row that
//    can't is refused, by table and id, before anything here changes.
// 2. Sync first (the app does this), so rows other devices added and this
//    Mac hasn't pulled are here to be replaced too.
// 3. `BudgieImport.replaceAll` in one tracked save. The tracker turns each
//    row deleted and inserted again with the same id into an edit stamped
//    above its old clock; rows gone from the file become deletes; new ones
//    are inserts. They're sent as ordinary changes with fresh clocks, so the
//    restored version wins on every device.

public enum SyncRestore {
    /// Throws the first row of `package` that couldn't be synced.
    @MainActor
    public static func check(_ package: BudgieImport.Package) throws {
        let container = try BudgieSchema.inMemory()
        let context = container.mainContext
        _ = BudgieImport.insert(package, into: context)
        try context.save()
        let refs = SyncReferences(context: context)
        let payloads = SyncTables.all.flatMap { table in refs.all(table: table.tbl).map { SyncCodec.fields(of: $0) } }
        do throws(SyncRowError) {
            try SyncStart.check(payloads)
        } catch {
            throw SyncStartError.invalidRow(error)
        }
    }

    /// The confirmation's words, for restore and Import Budgie Data while synced.
    public static let warning = "Sync is on, so this replaces your budget on this Mac, in the cloud and on every device that syncs. Anything that isn't in the file is deleted on them too. This can't be undone."

    /// What to say when a file can't be synced.
    public static func message(for error: any Error) -> String {
        if case SyncStartError.invalidRow(let row) = error {
            let (table, id) = switch row {
            case .invalidEnvelope(let table, let id, _), .missingReference(let table, let id, _, _): (table, id)
            }
            return "This file can't be synced: one item in it can't be sent (\(table), \(id)). Nothing has been changed."
        }
        return "BudgieMac couldn't read this file. Nothing has been changed."
    }
}

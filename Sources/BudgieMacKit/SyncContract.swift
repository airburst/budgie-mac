import Foundation

/// S-068: the version of Budgie's sync contract (../budgie/sync-server/contract)
/// that BudgieMac implements.
public enum SyncContract {
    /// `contract/VERSION`: the whole contract directory (SPEC 4.1). Copy a new
    /// contract with `tools/copy-sync-fixtures.sh`, then raise this once
    /// BudgieMac follows it; a test fails while the two differ.
    public static let version = 1
    /// The wire format version sent in every sync request (SPEC 4).
    public static let formatVersion = 1
}

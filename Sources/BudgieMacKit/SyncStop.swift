import Foundation
import SwiftData

// S-078: the three ways to stop (SPEC 11.4), as Budgie's `SyncDangerZone.tsx`.
//
// - Stop Syncing on this Mac: nothing syncs. The budget, the token and the
//   cursor stay, and (unlike the web app, which stops tracking) changes are
//   still recorded, so Turn Sync Back On sends them with no code.
// - Sign Out: `SyncDevices.signOut` (S-077).
// - Delete Cloud Data: `DELETE /v1/data`, then this Mac stops as another
//   device does on `409 data_reset`: "cloud data deleted", token kept. Set Up
//   Again clears the cursor, so Start (or Join, if another device started
//   again) comes next. A failure changes nothing here.

public enum SyncStop {
    /// Stop Syncing, or Turn Sync Back On.
    @MainActor
    public static func setStopped(_ stopped: Bool, in context: ModelContext, tracker: SyncTracker) throws {
        try tracker.engineWrite(in: context) {
            SyncState.current(in: context)?.stopped = stopped
        }
    }

    /// Deletes the cloud copy, then stops syncing here.
    @MainActor
    @discardableResult
    public static func deleteCloudData(in context: ModelContext, tracker: SyncTracker, now: Date = .now,
                                       delete: () async throws(SyncServerError) -> SyncDataDeletion) async throws(SyncServerError) -> SyncDataDeletion {
        let deleted = try await delete()
        try? tracker.engineWrite(in: context) {
            guard let state = SyncState.current(in: context) else { return }
            state.errorState = SyncStatusState.cloudDataDeleted.rawValue
            state.errorCode = "data_reset"
            state.errorAt = now
            state.lastError = "the cloud data was deleted from this Mac"
            state.retryAt = nil
            state.stopped = false
        }
        return deleted
    }

    /// After the cloud data was deleted: back to Start or Join. Every row
    /// loses its clock in Start (or Join), so nothing old is sent as it was.
    @MainActor
    public static func setUpAgain(in context: ModelContext, tracker: SyncTracker) throws {
        try tracker.engineWrite(in: context) {
            guard let state = SyncState.current(in: context) else { return }
            state.cursor = nil
            state.lastSyncedAt = nil
            state.lastError = nil
            state.errorState = nil
            state.errorCode = nil
            state.errorAt = nil
            state.retryAt = nil
            state.requiredFormat = nil
            state.stopped = false
        }
    }
}

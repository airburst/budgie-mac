import Foundation
import SwiftData

// S-077: the devices that sync, removing one, and Add a Device (SPEC 9.4 to
// 9.6, 11.3), as Budgie's `SyncDevices.tsx` and `api.ts`.
//
// - Removing another device revokes it on the server; its own data stays on it.
// - Removing this Mac is signing it out (SPEC 11.4): revoke this device, then
//   forget the token, the device and the cursor. The budget stays on this Mac.
//   A 401 or 404 means the server has already forgotten it: sign out anyway.
//   Offline, nothing changes unless `force` (S-078's "this Mac only").

public enum SyncDevices {
    /// How long a device code works (SPEC 3.4).
    public static let codeLifetime: TimeInterval = 10 * 60

    /// Removes a device. Returns true when it was this Mac, which is then signed out.
    @MainActor
    @discardableResult
    public static func remove(_ id: String, in context: ModelContext, tracker: SyncTracker, keychain: SyncKeychain,
                              revoke: (String) async throws(SyncServerError) -> Void) async throws(SyncServerError) -> Bool {
        if id.lowercased() == SyncState.current(in: context)?.deviceID?.lowercased() {
            try await signOut(in: context, tracker: tracker, keychain: keychain, revoke: revoke)
            return true
        }
        try await revoke(id)
        return false
    }

    /// Signs this Mac out. Returns whether the server revoked it (false only
    /// with `force` when the server couldn't be reached or refused).
    @MainActor
    @discardableResult
    public static func signOut(in context: ModelContext, tracker: SyncTracker, keychain: SyncKeychain, force: Bool = false,
                               revoke: (String) async throws(SyncServerError) -> Void) async throws(SyncServerError) -> Bool {
        guard let deviceID = SyncState.current(in: context)?.deviceID else { return true }
        var revoked = true
        do {
            try await revoke(deviceID)
        } catch {
            let gone = error.kind == .disconnected || error.code == "not_found"
            if !gone {
                guard force else { throw error }
                revoked = false
            }
        }
        forget(in: context, tracker: tracker, keychain: keychain)
        return revoked
    }

    /// Forgets this device: token, id, cursor and how syncs went. Sync is off;
    /// the budget, and the consent, stay.
    @MainActor
    static func forget(in context: ModelContext, tracker: SyncTracker, keychain: SyncKeychain) {
        try? keychain.delete()
        try? tracker.engineWrite(in: context) {
            guard let state = SyncState.current(in: context) else { return }
            state.enabled = false
            state.deviceID = nil
            state.deviceName = nil
            state.cursor = nil
            state.lastSyncedAt = nil
            state.lastError = nil
            state.errorState = nil
            state.errorCode = nil
            state.errorAt = nil
            state.retryAt = nil
            state.requiredFormat = nil
        }
    }

    /// "Expires at 10:25, in about 10 minutes. It works once."
    public static func expiry(_ date: Date, now: Date = .now, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = timeZone
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded())
        guard minutes > 0 else { return "Expired at \(date.formatted(style)). Make a new code." }
        let left = minutes == 1 ? "in about 1 minute" : "in about \(minutes) minutes"
        return "Expires at \(date.formatted(style)), \(left). It works once."
    }

    /// What to tell the user when listing, removing or making a code failed.
    public static func message(for error: SyncServerError) -> String {
        switch error.kind {
        case .offline: return "BudgieMac couldn't reach the sync server. Check your connection and try again."
        case .rateLimited: return "Too many attempts. Try again in \(SyncSetup.wait(error.retryAfter))."
        case .dailyLimit: return "The sync service has reached its daily limit. Try again later."
        case .disconnected: return "This Mac was disconnected from sync. Connect it again with a new code in Settings > Sync."
        case .updateNeeded: return "This version of BudgieMac is too old to sync. Update it, then try again."
        case .dataReset, .badCode, .error:
            if error.code == "not_found" { return "That device was already removed." }
            return "Something went wrong (\(error.code)). Try again."
        }
    }
}

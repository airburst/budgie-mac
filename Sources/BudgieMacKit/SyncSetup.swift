import Foundation
import SwiftData

/// Why connecting this Mac to sync didn't happen. Nothing was changed.
public enum SyncSetupError: Error, Equatable, Sendable {
    /// The consent wasn't agreed to; nothing may be sent before it (S-073).
    case consentRequired
    /// This Mac is already connected.
    case alreadyConnected
    /// No code, or no device name, or a name over 100 characters.
    case invalidInput
    /// The server refused, or couldn't be reached.
    case server(SyncServerError)
    /// The token couldn't be kept in the Keychain.
    case keychain(OSStatus)
    /// The sync settings couldn't be saved.
    case store
}

/// S-073: turning sync on. Consent first, then a code connects this Mac
/// (`POST /v1/enrol`); Start or Join comes next (S-074, S-075).
public enum SyncSetup {
    /// The Info.plist key `build.sh` fills from `SYNC_SERVER_URL`.
    public static let infoKey = "BudgieSyncServer"
    /// The UserDefaults key `build.sh` reads to refuse ad-hoc signing (S-070).
    public static let signingDefaultsKey = "syncEnabled"
    public static let maxDeviceNameLength = 100

    /// The server this build syncs with: `APP_SYNC_SERVER_URL` (test runs),
    /// else the Info.plist value. Nil when the build has none, or it isn't
    /// an address `SyncServer` accepts: then this build has no sync.
    public static func serverAddress(info: [String: Any]?, environment: [String: String]) -> String? {
        let candidates = [environment["APP_SYNC_SERVER_URL"], info?[infoKey] as? String]
        guard let address = candidates.compactMap({ $0?.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }),
              (try? SyncServer(address: address)) != nil else { return nil }
        return address
    }

    /// Records that the user agreed, and with which version of the app. Sync stays off.
    public static func recordConsent(in context: ModelContext, appVersion: String, now: Date = .now) throws {
        let state = SyncState.current(in: context) ?? {
            let state = SyncState()
            context.insert(state)
            return state
        }()
        state.consentAt = now
        state.consentAppVersion = appVersion
        try context.save()
    }

    /// Connects this Mac with a code: enrols it, keeps the token in the
    /// Keychain, and turns sync on (changes are tracked from now on). A wrong
    /// or used code, or no connection, changes nothing. Returns the enrolment;
    /// its `hasData` says whether to offer Start or Join.
    @MainActor
    public static func connect(code: String, deviceName: String, serverAddress: String, in context: ModelContext,
                               tracker: SyncTracker, keychain: SyncKeychain,
                               enrol: (_ code: String, _ deviceName: String) async throws(SyncServerError) -> SyncEnrolment,
                               forget: (SyncEnrolment) async -> Void = { _ in }) async throws(SyncSetupError) -> SyncEnrolment {
        guard let state = SyncState.current(in: context), state.consentAt != nil else { throw .consentRequired }
        guard state.deviceID == nil else { throw .alreadyConnected }
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !name.isEmpty, name.count <= maxDeviceNameLength else { throw .invalidInput }

        let enrolment: SyncEnrolment
        do { enrolment = try await enrol(code, name) } catch { throw .server(error) }
        do {
            try keychain.save(enrolment.token)
        } catch {
            await forget(enrolment)
            throw .keychain(error.status)
        }
        do {
            try tracker.engineWrite(in: context) {
                state.deviceID = enrolment.deviceID
                state.deviceName = name
                state.serverURL = serverAddress
                state.cursor = nil
                state.lastError = nil
                state.enabled = true
            }
        } catch {
            try? keychain.delete()
            await forget(enrolment)
            throw .store
        }
        return enrolment
    }

    /// What to tell the user, in the app's words.
    public static func message(for error: SyncSetupError) -> String {
        switch error {
        case .consentRequired: return "Read what sync means and agree to it first."
        case .alreadyConnected: return "Sync is already set up on this Mac."
        case .invalidInput: return "Enter a code, and a device name of up to \(maxDeviceNameLength) characters."
        case .keychain: return "BudgieMac couldn't keep its sync key in your keychain. Nothing has been changed."
        case .store: return "BudgieMac couldn't save the sync settings. Nothing has been changed."
        case .server(let error):
            switch error.kind {
            case .badCode:
                return "That code wasn't recognised. It may be wrong, already used or out of date. Check it and try again, or ask for a new one. Nothing has been changed."
            case .offline:
                return "BudgieMac couldn't reach the sync server. Check your connection and try again. Nothing has been changed."
            case .rateLimited: return "Too many attempts. Try again in \(wait(error.retryAfter))."
            case .dailyLimit: return "The sync service has reached its daily limit. Try again later."
            case .updateNeeded: return "This version of BudgieMac is too old to sync. Update it, then try again."
            case .disconnected, .dataReset, .error:
                return "Something went wrong (\(error.code)). Try again. Nothing has been changed."
            }
        }
    }

    static func wait(_ seconds: Int?) -> String {
        guard let seconds else { return "a little while" }
        if seconds < 90 { return "\(max(1, seconds)) seconds" }
        return "\((seconds + 59) / 60) minutes"
    }
}

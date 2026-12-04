import Foundation
import SwiftData

// S-076: sync status, Sync Now and the notices, as Budgie's
// `src/services/sync/status.ts` and `sync-messages.ts`.
//
// | Outcome                                       | state            | stops |
// | --------------------------------------------- | ---------------- | ----- |
// | sync done, nothing left to send               | synced           |       |
// | sync done, changes still waiting              | pending          |       |
// | some pushes rejected `drift`                  | clockAhead       |       |
// | no answer                                     | offline          |       |
// | 500, 429, other 4xx, apply errors, the rest   | error            |       |
// | 503 daily_limit                               | dailyLimit       |       |
// | newer format in an answer, 409 format_too_old | updateNeeded     | yes   |
// | 401 bad_token / revoked                       | disconnected     | yes   |
// | 409 data_reset                                | cloudDataDeleted | yes   |
//
// Stop Syncing (S-078) is `stopped`, not a failure: nothing runs, changes
// are still recorded.
//
// Unlike the web app, a stop doesn't turn `enabled` off: BudgieMac only
// tracks changes while sync is on, and changes made while stopped must still
// be sent once it carries on. A stopped state just keeps syncs from running.
// "Update needed" lifts by itself once this app's format reaches the one the
// server asked for. Until a server-given `retryAt`, syncs don't run.

public enum SyncStatusState: String, Sendable, CaseIterable {
    /// Sync isn't set up on this Mac, or is turned off.
    case off
    /// Connected, but not Started or Joined.
    case notStarted
    /// Stop Syncing on this Mac (S-078).
    case stopped
    case synced, pending, offline, error, clockAhead, dailyLimit, updateNeeded, disconnected, cloudDataDeleted

    /// States that stop syncing until the user acts (or, for an update, the app changes).
    public var stops: Bool { self == .updateNeeded || self == .disconnected || self == .cloudDataDeleted }

    /// Settings > Sync's Status, as the web app's labels.
    public var label: String {
        switch self {
        case .off: "Off"
        case .notStarted: "Connected"
        case .stopped: "Stopped on this Mac"
        case .synced: "Up to date"
        case .pending: "Changes waiting to upload"
        case .offline: "Offline"
        case .error: "Error"
        case .clockAhead: "This Mac's clock is ahead"
        case .dailyLimit: "Daily limit reached"
        case .updateNeeded: "BudgieMac needs updating"
        case .disconnected: "Disconnected"
        case .cloudDataDeleted: "Cloud data was deleted"
        }
    }
}

/// What Settings > Sync and the window's status item show.
public struct SyncStatusView: Equatable, Sendable {
    public var state: SyncStatusState
    /// Rows holding a change the server hasn't acknowledged.
    public var pendingCount = 0
    public var lastSyncedAt: Date?
    /// English, for the log and Settings > Sync's Last Error.
    public var lastError: String?
    public var errorCode: String?
    /// The server asked to wait until then.
    public var retryAt: Date?

    public init(state: SyncStatusState, pendingCount: Int = 0, lastSyncedAt: Date? = nil, lastError: String? = nil,
                errorCode: String? = nil, retryAt: Date? = nil) {
        self.state = state
        self.pendingCount = pendingCount
        self.lastSyncedAt = lastSyncedAt
        self.lastError = lastError
        self.errorCode = errorCode
        self.retryAt = retryAt
    }

    /// The window's status item: nil until sync has started.
    public var indicator: (symbol: String, label: String)? {
        switch state {
        case .off, .notStarted, .stopped: nil
        case .synced: ("checkmark.icloud", "Synced")
        case .pending: ("arrow.triangle.2.circlepath.icloud", "Waiting \(pendingCount)")
        case .offline: ("icloud.slash", "Offline")
        default: ("exclamationmark.icloud", "Sync Error")
        }
    }
}

/// How a failed sync is recorded.
public struct SyncOutcome: Equatable, Sendable {
    public var state: SyncStatusState
    public var code: String
    public var message: String
    public var retryAfter: Int?
    public var requiredFormat: Int?
}

@MainActor
public enum SyncStatus {
    /// The status from the sync state and the rows waiting to be sent.
    public static func read(in context: ModelContext, now: Date = .now) -> SyncStatusView {
        guard let state = SyncState.current(in: context), state.enabled, state.deviceID != nil else { return SyncStatusView(state: .off) }
        guard state.cursor != nil else { return SyncStatusView(state: .notStarted) }
        let pending = pendingCount(in: context)
        if state.stopped { return SyncStatusView(state: .stopped, pendingCount: pending, lastSyncedAt: state.lastSyncedAt) }
        let error = state.errorState.flatMap(SyncStatusState.init(rawValue:))
        let retryAt = state.retryAt.flatMap { $0 > now ? $0 : nil }
        return SyncStatusView(state: error ?? (pending > 0 ? .pending : .synced), pendingCount: pending,
                              lastSyncedAt: state.lastSyncedAt, lastError: error == nil ? nil : state.lastError,
                              errorCode: error == nil ? nil : state.errorCode, retryAt: retryAt)
    }

    public static func pendingCount(in context: ModelContext) -> Int {
        guard let (rows, records) = try? SyncEngine.dirtyRows(in: context) else { return 0 }
        return rows.count + records.count
    }

    /// Sorts a failed sync (SPEC 10.6).
    public static func classify(_ error: any Error) -> SyncOutcome {
        let message = String(describing: error)
        if case .formatTooNew(let version) = error as? SyncEngineError {
            return SyncOutcome(state: .updateNeeded, code: "format_too_new", message: message, requiredFormat: version)
        }
        if let error = error as? SyncServerError {
            let state: SyncStatusState = switch error.kind {
            case .offline: .offline
            case .dailyLimit: .dailyLimit
            case .updateNeeded: .updateNeeded
            case .disconnected: .disconnected
            case .dataReset: .cloudDataDeleted
            case .rateLimited, .badCode, .error: .error
            }
            // The server didn't say which format: any newer one.
            return SyncOutcome(state: state, code: error.code, message: message, retryAfter: error.retryAfter,
                               requiredFormat: state == .updateNeeded ? SyncContract.formatVersion + 1 : nil)
        }
        if let error = error as? SyncRowError { return SyncOutcome(state: .error, code: error.code, message: message) }
        return SyncOutcome(state: .error, code: "unexpected", message: message)
    }

    /// The notice for a state that needs one (the web app's wording), else nil.
    public static func notice(_ state: SyncStatusState, retryAt: Date?, timeZone: TimeZone = .current) -> String? {
        switch state {
        case .clockAhead:
            return "This Mac's clock is too far ahead, so some changes were not synced. Correct the date and time on this Mac, then sync again."
        case .updateNeeded:
            return "This version of BudgieMac is too old to sync. Update it with Check for Updates…, then sync again."
        case .disconnected:
            return "This Mac was disconnected from sync. Connect it again with a new code in Settings > Sync."
        case .cloudDataDeleted:
            return "The cloud data was deleted from another device, so sync has stopped on this Mac. Set it up again in Settings > Sync."
        case .dailyLimit:
            guard let retryAt else { return "The sync service has reached its daily limit. BudgieMac will try again later." }
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.timeZone = timeZone
            return "The sync service has reached its daily limit. BudgieMac will try again at \(retryAt.formatted(style))."
        default:
            return nil
        }
    }
}

/// One notice per stretch of a state: shown when sync gets into it, not again
/// while it lasts.
public struct SyncNotices: Sendable {
    private var shown: SyncStatusState?

    public init() {}

    @MainActor
    public mutating func next(_ status: SyncStatusView) -> String? {
        guard let text = SyncStatus.notice(status.state, retryAt: status.retryAt) else {
            shown = nil
            return nil
        }
        guard shown != status.state else { return nil }
        shown = status.state
        return text
    }
}

/// Runs syncs one at a time and records how each went (S-076).
@MainActor
public final class SyncController {
    private let context: ModelContext
    private let tracker: SyncTracker
    private let makeEngine: () -> SyncEngine?
    private let now: () -> Date
    private var current: Task<SyncStatusView, Never>?
    /// After every sync, with the new status.
    public var onStatus: ((SyncStatusView) -> Void)?

    /// `makeEngine` gives the engine for this Mac's server and token, or nil without a token.
    public init(context: ModelContext, tracker: SyncTracker, now: @escaping () -> Date = { .now }, makeEngine: @escaping () -> SyncEngine?) {
        self.context = context
        self.tracker = tracker
        self.now = now
        self.makeEngine = makeEngine
    }

    public var status: SyncStatusView { SyncStatus.read(in: context, now: now()) }

    /// Whether a sync is running.
    public var isSyncing: Bool { current != nil }

    /// Waits for a running sync, if any, without starting one.
    public func idle() async {
        if let current { _ = await current.value }
    }

    /// Syncs now, or waits for the sync already running. Never throws: the
    /// outcome is the status. Does nothing while sync is off, not started,
    /// stopped, or the server asked to wait.
    @discardableResult
    public func syncNow() async -> SyncStatusView {
        if let current { return await current.value }
        let task = Task { await cycle() }
        current = task
        let status = await task.value
        current = nil
        onStatus?(status)
        return status
    }

    private func cycle() async -> SyncStatusView {
        guard let state = SyncState.current(in: context), state.enabled, state.deviceID != nil, state.cursor != nil,
              !state.stopped else { return status }
        if let stopped = state.errorState.flatMap(SyncStatusState.init(rawValue:)), stopped.stops {
            guard stopped == .updateNeeded, let required = state.requiredFormat, SyncContract.formatVersion >= required else { return status }
        }
        if let retryAt = state.retryAt, retryAt > now() { return status }
        guard let engine = makeEngine() else {
            record(SyncOutcome(state: .error, code: "no_token", message: "this Mac's sync key is missing from the keychain"))
            return status
        }
        do {
            let result = try await engine.sync()
            if result.rejected.contains(where: { $0.reason == "drift" }) {
                record(SyncOutcome(state: .clockAhead, code: "drift", message: "the server refused changes stamped too far in the future"))
            } else {
                record(nil)
            }
        } catch {
            record(SyncStatus.classify(error))
        }
        return status
    }

    private func record(_ outcome: SyncOutcome?) {
        let now = now()
        try? tracker.engineWrite(in: context) {
            guard let state = SyncState.current(in: context) else { return }
            state.errorState = outcome?.state.rawValue
            state.errorCode = outcome?.code
            state.errorAt = outcome == nil ? nil : now
            state.lastError = outcome?.message
            state.retryAt = outcome?.retryAfter.map { now.addingTimeInterval(TimeInterval($0)) }
            state.requiredFormat = outcome?.requiredFormat
        }
    }
}

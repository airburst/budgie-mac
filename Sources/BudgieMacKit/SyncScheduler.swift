import Foundation

// S-076: when BudgieMac syncs by itself, as Budgie's `scheduler.ts`.
//
// Triggers: launch (waiting at most 3 s, so auto-post sees the pull), the app
// becoming active, about 5 s after an edit (each edit restarts the wait), and
// every 5 minutes. One sync at a time is `SyncController`'s job.
//
// Backoff after an offline, error or daily-limit status:
//   delay = min(30 s * 2^(failures - 1), 15 min): 30 s, 1 m, 2 m, 4 m, 8 m, 15 m...
// A server `retryAt` makes it wait at least that long. Until then, edits, the
// interval and launch do nothing. The app becoming active ends ordinary
// backoff (not a server wait). After "clock ahead" nothing runs by itself
// until a sync (Sync Now) works again. Sync Now never goes through here.

/// A timer that can be called off.
public protocol SyncCancellable: AnyObject {
    @MainActor func cancel()
}

/// Starts timers; tests use their own and fire them by hand.
public protocol SyncTimers: AnyObject {
    @MainActor func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any SyncCancellable
}

/// Timers on the main actor's clock.
public final class SyncClockTimers: SyncTimers {
    private final class Timer: SyncCancellable {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }

    public init() {}

    public func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any SyncCancellable {
        let timer = Timer()
        timer.task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { action() }
        }
        return timer
    }
}

@MainActor
public final class SyncScheduler {
    public static let writeDelay: TimeInterval = 5
    public static let interval: TimeInterval = 5 * 60
    public static let launchWait: TimeInterval = 3
    public static let backoffBase: TimeInterval = 30
    public static let backoffMax: TimeInterval = 15 * 60

    public static func backoff(_ failures: Int) -> TimeInterval {
        min(backoffBase * pow(2, Double(max(0, failures - 1))), backoffMax)
    }

    private let sync: @MainActor () async -> SyncStatusView
    private let timers: any SyncTimers
    private let now: () -> Date
    private var running = false
    private var failures = 0
    /// No sync by itself before this (backoff or a server wait).
    private var blockedUntil = Date.distantPast
    /// The part of `blockedUntil` the server asked for; the app becoming active keeps it.
    private var serverBlockedUntil = Date.distantPast
    private var halted = false
    private var writeTimer: (any SyncCancellable)?
    private var retryTimer: (any SyncCancellable)?
    private var intervalTimer: (any SyncCancellable)?

    /// `sync` is `SyncController.syncNow`.
    public init(timers: any SyncTimers = SyncClockTimers(), now: @escaping () -> Date = { .now },
                sync: @escaping @MainActor () async -> SyncStatusView) {
        self.timers = timers
        self.now = now
        self.sync = sync
    }

    /// Starts the interval, syncs, and returns when that sync is done or after
    /// `launchWait`, whichever is first (the sync carries on).
    public func launch() async {
        start()
        final class Once { var done = false }
        let once = Once()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finish = { @MainActor in
                guard !once.done else { return }
                once.done = true
                continuation.resume()
            }
            let timer = timers.after(Self.launchWait) { finish() }
            Task { @MainActor in
                await self.run()
                timer.cancel()
                finish()
            }
        }
    }

    public func start() {
        guard !running else { return }
        running = true
        tick()
    }

    public func stop() {
        running = false
        for timer in [writeTimer, retryTimer, intervalTimer] { timer?.cancel() }
        writeTimer = nil
        retryTimer = nil
        intervalTimer = nil
    }

    /// The app became active: ordinary backoff is over.
    public func becameActive() {
        resetBackoff()
        Task { await run() }
    }

    /// A change was saved: sync about 5 s after the last one.
    public func localChange() {
        guard running else { return }
        writeTimer?.cancel()
        writeTimer = timers.after(Self.writeDelay) { [weak self] in
            self?.writeTimer = nil
            Task { await self?.run() }
        }
    }

    /// A sync from anywhere (Sync Now too) finished: one that worked ends any backoff or halt.
    public func observe(_ status: SyncStatusView) {
        if status.state == .synced || status.state == .pending {
            serverBlockedUntil = .distantPast
            resetBackoff()
        }
    }

    func run() async {
        guard running, !halted, now() >= blockedUntil else { return }
        settle(await sync())
    }

    private func tick() {
        intervalTimer = timers.after(Self.interval) { [weak self] in
            guard let self, self.running else { return }
            Task { await self.run() }
            self.tick()
        }
    }

    private func settle(_ status: SyncStatusView) {
        switch status.state {
        case .offline, .error, .dailyLimit:
            failures += 1
            var delay = Self.backoff(failures)
            serverBlockedUntil = .distantPast
            if let retryAt = status.retryAt {
                delay = max(delay, retryAt.timeIntervalSince(now()))
                serverBlockedUntil = now().addingTimeInterval(delay)
            }
            blockedUntil = now().addingTimeInterval(delay)
            scheduleRetry()
        case .clockAhead:
            halted = true
            retryTimer?.cancel()
            retryTimer = nil
        default:
            serverBlockedUntil = .distantPast
            resetBackoff()
        }
    }

    private func resetBackoff() {
        failures = 0
        halted = false
        blockedUntil = serverBlockedUntil
        retryTimer?.cancel()
        retryTimer = nil
        if blockedUntil > now() { scheduleRetry() }
    }

    private func scheduleRetry() {
        retryTimer?.cancel()
        retryTimer = timers.after(max(0, blockedUntil.timeIntervalSince(now()))) { [weak self] in
            self?.retryTimer = nil
            Task { await self?.run() }
        }
    }
}

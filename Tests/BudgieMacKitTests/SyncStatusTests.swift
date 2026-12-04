import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// Timers fired by hand.
@MainActor
final class FakeTimers: SyncTimers {
    final class Timer: SyncCancellable {
        let seconds: TimeInterval
        let action: @MainActor () -> Void
        var cancelled = false
        var fired = false
        init(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
            self.seconds = seconds
            self.action = action
        }
        func cancel() { cancelled = true }
    }

    var timers: [Timer] = []

    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any SyncCancellable {
        let timer = Timer(seconds, action)
        timers.append(timer)
        return timer
    }

    /// Waiting timers, by delay.
    var waiting: [TimeInterval] { timers.filter { !$0.cancelled && !$0.fired }.map(\.seconds).sorted() }

    func fire(_ seconds: TimeInterval) async {
        for timer in timers where !timer.cancelled && !timer.fired && timer.seconds == seconds {
            timer.fired = true
            timer.action()
        }
        await settle()
    }
}

/// Lets spawned tasks run.
@MainActor
func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

/// S-076: when BudgieMac syncs by itself.
@MainActor
@Suite("S-076: sync by itself")
struct SyncSchedulerTests {
    final class Calls {
        var count = 0
        var next = SyncStatusView(state: .synced)
        var hold: CheckedContinuation<Void, Never>?
        var holding = false
        var now = Date(timeIntervalSince1970: 1_795_343_400)
    }

    private func scheduler(_ calls: Calls, _ timers: FakeTimers) -> SyncScheduler {
        SyncScheduler(timers: timers, now: { calls.now }) {
            calls.count += 1
            if calls.holding { await withCheckedContinuation { calls.hold = $0 } }
            return calls.next
        }
    }

    @Test("Launch syncs and waits for it, but at most 3 seconds")
    func launch() async {
        let calls = Calls(), timers = FakeTimers()
        let a = scheduler(calls, timers)
        await a.launch()
        #expect(calls.count == 1)

        // A slow sync: launch goes on after 3 s, and the sync still finishes.
        let b = scheduler(calls, timers)
        calls.holding = true
        var launched = false
        Task { await b.launch(); launched = true }
        await settle()
        #expect(calls.count == 2 && !launched)
        await timers.fire(SyncScheduler.launchWait)
        #expect(launched)
        calls.hold?.resume()
        await settle()
    }

    @Test("A sync about 5 seconds after the last edit, every 5 minutes, and when the app becomes active")
    func triggers() async {
        let calls = Calls(), timers = FakeTimers()
        let scheduler = scheduler(calls, timers)
        scheduler.start()
        #expect(timers.waiting == [SyncScheduler.interval])
        scheduler.localChange()
        scheduler.localChange()
        #expect(timers.waiting == [SyncScheduler.writeDelay, SyncScheduler.interval])
        await timers.fire(SyncScheduler.writeDelay)
        #expect(calls.count == 1)
        await timers.fire(SyncScheduler.interval)
        #expect(calls.count == 2 && timers.waiting == [SyncScheduler.interval])
        scheduler.becameActive()
        await settle()
        #expect(calls.count == 3)
        scheduler.stop()
        #expect(timers.waiting.isEmpty)
    }

    @Test("Offline backs off 30 s, then 1 minute; edits wait; becoming active tries again")
    func backoff() async {
        let calls = Calls(), timers = FakeTimers()
        let scheduler = scheduler(calls, timers)
        scheduler.start()
        calls.next = SyncStatusView(state: .offline)
        scheduler.becameActive()
        await settle()
        #expect(timers.waiting == [30, SyncScheduler.interval])
        scheduler.localChange()
        await timers.fire(SyncScheduler.writeDelay)
        #expect(calls.count == 1)
        calls.now += 30
        await timers.fire(30)
        #expect(calls.count == 2 && timers.waiting == [60, SyncScheduler.interval])
        #expect(SyncScheduler.backoff(7) == SyncScheduler.backoffMax)
        calls.next = SyncStatusView(state: .synced)
        scheduler.becameActive()
        await settle()
        #expect(calls.count == 3 && timers.waiting == [SyncScheduler.interval])
    }

    @Test("A server wait holds even when the app becomes active; clock ahead stops until a sync works")
    func serverWaitAndHalt() async {
        let calls = Calls(), timers = FakeTimers()
        let scheduler = scheduler(calls, timers)
        scheduler.start()
        calls.next = SyncStatusView(state: .dailyLimit, retryAt: calls.now.addingTimeInterval(3600))
        scheduler.becameActive()
        await settle()
        #expect(timers.waiting == [SyncScheduler.interval, 3600])
        scheduler.becameActive()
        await settle()
        #expect(calls.count == 1)

        calls.now += 3600
        calls.next = SyncStatusView(state: .clockAhead)
        await timers.fire(3600)
        #expect(calls.count == 2)
        await timers.fire(SyncScheduler.interval)
        scheduler.localChange()
        await timers.fire(SyncScheduler.writeDelay)
        #expect(calls.count == 2)
        // Sync Now worked.
        scheduler.observe(SyncStatusView(state: .synced))
        calls.next = SyncStatusView(state: .synced)
        scheduler.localChange()
        await timers.fire(SyncScheduler.writeDelay)
        #expect(calls.count == 3)
    }
}

/// S-076: Sync Now, the status, and the notices.
@MainActor
@Suite("S-076: status and Sync Now")
struct SyncStatusTests {
    typealias Device = SyncEngineTests.Device

    private func controller(_ device: Device) -> SyncController {
        device.state.consentAt = SyncEngineTests.now
        return SyncController(context: device.context, tracker: device.tracker, now: { device.now }) { device.engine }
    }

    @Test("Sync Now sends a change waiting, and the status becomes Up to date; one sync at a time")
    func syncNow() async throws {
        let server = FakeSyncServer()
        let a = try Device(SyncEngineTests.macA, server: server)
        let controller = controller(a)
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        #expect(controller.status.state == .pending && controller.status.pendingCount == 1)
        #expect(controller.status.indicator?.label == "Waiting 1")
        async let first = controller.syncNow()
        async let second = controller.syncNow()
        let (one, two) = await (first, second)
        #expect(one == two && one.state == .synced && one.pendingCount == 0 && one.lastSyncedAt == a.now)
        #expect(server.requests.count == 1 && server.stored("payees").count == 1)
        #expect(one.indicator?.label == "Synced" && one.state.label == "Up to date")
    }

    @Test("Offline and errors are shown and recorded; the next sync that works clears them")
    func failures() async throws {
        let server = FakeSyncServer()
        let a = try Device(SyncEngineTests.macA, server: server)
        let controller = controller(a)
        server.fail = { _, _ in SyncServerError.offline("no route") }
        #expect(await controller.syncNow().state == .offline)
        #expect(controller.status.indicator?.label == "Offline")
        server.fail = { _, _ in SyncServerError.server(status: 500, code: "internal", retryAfter: nil) }
        let failed = await controller.syncNow()
        #expect(failed.state == .error && failed.errorCode == "internal" && failed.indicator?.label == "Sync Error")
        server.fail = nil
        let worked = await controller.syncNow()
        #expect(worked.state == .synced && worked.lastError == nil && a.state.errorState == nil)
    }

    @Test("Disconnected and update needed stop syncing, but changes are still tracked")
    func stops() async throws {
        let server = FakeSyncServer()
        let a = try Device(SyncEngineTests.macA, server: server)
        let controller = controller(a)
        server.fail = { _, _ in SyncServerError.server(status: 401, code: "revoked", retryAfter: nil) }
        #expect(await controller.syncNow().state == .disconnected)
        server.fail = nil
        let before = server.requests.count
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        #expect(await controller.syncNow().state == .disconnected)
        #expect(server.requests.count == before && controller.status.pendingCount == 1)

        let b = try Device(SyncEngineTests.macB, server: server)
        let other = self.controller(b)
        server.formatVersion = SyncContract.formatVersion + 1
        #expect(await other.syncNow().state == .updateNeeded)
        #expect(b.state.requiredFormat == SyncContract.formatVersion + 1)
        let sent = server.requests.count
        #expect(await other.syncNow().state == .updateNeeded && server.requests.count == sent)
        // This app's format reached the one asked for (as after an update).
        b.state.requiredFormat = SyncContract.formatVersion
        server.formatVersion = SyncContract.formatVersion
        #expect(await other.syncNow().state == .synced)
    }

    @Test("Daily limit waits for the server's time; drift means this Mac's clock is ahead")
    func waitsAndDrift() async throws {
        let server = FakeSyncServer()
        let a = try Device(SyncEngineTests.macA, server: server)
        let controller = controller(a)
        server.fail = { _, _ in SyncServerError.server(status: 503, code: "daily_limit", retryAfter: 600) }
        let limited = await controller.syncNow()
        #expect(limited.state == .dailyLimit && limited.retryAt == a.now.addingTimeInterval(600))
        server.fail = nil
        let before = server.requests.count
        #expect(await controller.syncNow().state == .dailyLimit && server.requests.count == before)
        a.now += 601
        #expect(await controller.syncNow().state == .synced)

        server.reject = { _ in "drift" }
        a.context.insert(Payee(name: "Coop"))
        try a.context.save()
        let ahead = await controller.syncNow()
        #expect(ahead.state == .clockAhead && ahead.pendingCount == 1)
    }

    @Test("Clock ahead, update needed, disconnected and daily limit each show one notice, in the web app's words")
    func notices() {
        var notices = SyncNotices()
        let retryAt = Date(timeIntervalSince1970: 1_795_343_400)
        let limit = SyncStatusView(state: .dailyLimit, retryAt: retryAt)
        let text = SyncStatus.notice(.dailyLimit, retryAt: retryAt, timeZone: TimeZone(identifier: "UTC")!)
        #expect(text?.hasPrefix("The sync service has reached its daily limit. BudgieMac will try again at ") == true)
        #expect(notices.next(limit) != nil)
        #expect(notices.next(limit) == nil)
        #expect(notices.next(SyncStatusView(state: .synced)) == nil)
        #expect(notices.next(limit) != nil)
        for state in [SyncStatusState.clockAhead, .updateNeeded, .disconnected] {
            #expect(notices.next(SyncStatusView(state: state)) == SyncStatus.notice(state, retryAt: nil))
            #expect(notices.next(SyncStatusView(state: state)) == nil)
        }
        #expect(SyncStatus.notice(.offline, retryAt: nil) == nil && SyncStatus.notice(.error, retryAt: nil) == nil)
        #expect(SyncStatus.notice(.disconnected, retryAt: nil) == "This Mac was disconnected from sync. Connect it again with a new code in Settings > Sync.")
    }
}

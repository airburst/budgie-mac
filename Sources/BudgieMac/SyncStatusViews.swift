import AppKit
import BudgieMacKit
import SwiftData
import SwiftUI

/// S-076: the window's sync status: Synced, Waiting 3, Offline or Sync Error.
/// Opens Settings > Sync. Hidden until sync has started.
struct SyncStatusItem: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let indicator = model.syncStatus.indicator {
            Button {
                model.openSyncSettings()
            } label: {
                Label(model.syncing ? "Syncing…" : indicator.label, systemImage: indicator.symbol)
                    .labelStyle(.titleAndIcon)
            }
            .help("Sync: \(model.syncStatus.state.label). Click for Settings > Sync.")
        }
    }
}

/// S-076: a sync notice at the top of the window, until closed.
struct SyncNoticeBanner: View {
    let text: String
    let close: () -> Void

    var body: some View {
        GroupBox {
            HStack(spacing: Space.sm) {
                Label(text, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Close", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Close")
            }
            .padding(Space.xs)
        }
        .padding(.horizontal, Space.md)
        .padding(.top, Space.sm)
    }
}

/// S-076: syncing by itself, and Sync Now.
extension AppModel {
    /// The engine for this Mac's server and token; nil without them.
    func makeSyncEngine() -> SyncEngine? {
        let context = container.mainContext
        guard let address = SyncState.current(in: context)?.serverURL ?? syncServerAddress,
              let server = try? SyncServer(address: address),
              let token = (try? syncKeychain.load()) ?? nil else { return nil }
        return SyncEngine(context: context, tracker: syncTracker, server: server, token: token)
    }

    /// At launch, before auto-post: sets up the controller and the scheduler,
    /// and syncs (waiting at most 3 seconds). Test and snapshot runs don't sync.
    func startSyncing() async {
        refreshSyncStatus()
        guard syncServerAddress != nil, syncController == nil, !SelfTest.requested, !Snapshot.requested else { return }
        let controller = SyncController(context: container.mainContext, tracker: syncTracker) { [weak self] in self?.makeSyncEngine() }
        controller.onStatus = { [weak self] status in self?.showSyncStatus(status) }
        let scheduler = SyncScheduler { [weak controller] in await controller?.syncNow() ?? SyncStatusView(state: .off) }
        syncController = controller
        syncScheduler = scheduler
        syncTracker.onChange = { [weak self] in
            self?.refreshSyncStatus()
            self?.syncScheduler?.localChange()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncScheduler?.becameActive() }
        }
        await scheduler.launch()
    }

    func refreshSyncStatus() {
        syncStatus = SyncStatus.read(in: container.mainContext)
    }

    /// A sync finished: the status, a notice if it needs one, and the scheduler's backoff.
    func showSyncStatus(_ status: SyncStatusView) {
        syncStatus = status
        syncScheduler?.observe(status)
        if let notice = syncNotices.next(status) { syncNotice = notice }
    }

    /// File > Sync Now, and the button in Settings > Sync.
    func syncNow() {
        guard !syncing else { return }
        let controller = syncController ?? SyncController(context: container.mainContext, tracker: syncTracker) { [weak self] in self?.makeSyncEngine() }
        if syncController == nil { controller.onStatus = { [weak self] status in self?.showSyncStatus(status) } }
        syncing = true
        Task {
            await controller.syncNow()
            syncing = false
        }
    }

    /// Opens Settings > Sync; `turnOn` starts Turn On Sync… there.
    func openSyncSettings(turnOn: Bool = false) {
        settingsTab = .sync
        openSettingsAction?()
        if turnOn, syncSetup == nil { syncSetup = SyncSetupFlow() }
    }

    /// S-077: the devices that sync and when the server last backed up this
    /// budget (`GET /v1/devices`).
    func loadSyncDevices() async {
        guard let (server, token) = syncDeviceConnection() else { return }
        do {
            let list = try await server.devices(token: token)
            syncDevices = list.devices
            serverBackupAt = list.lastSnapshotAt
            serverBackupKnown = true
            syncDevicesProblem = nil
        } catch {
            syncDevicesProblem = SyncDevices.message(for: error)
        }
    }

    func syncDeviceConnection() -> (SyncServer, DeviceToken)? {
        let context = container.mainContext
        guard let address = SyncState.current(in: context)?.serverURL ?? syncServerAddress,
              let server = try? SyncServer(address: address),
              let token = (try? syncKeychain.load()) ?? nil else { return nil }
        return (server, token)
    }

    /// Add a Device…: a code for another device to connect with.
    func addSyncDevice() async {
        guard !syncMakingCode, let (server, token) = syncDeviceConnection() else { return }
        syncMakingCode = true
        defer { syncMakingCode = false }
        do {
            syncDeviceCode = try await server.createDeviceCode(token: token)
            syncDevicesProblem = nil
        } catch {
            syncDevicesProblem = SyncDevices.message(for: error)
        }
    }

    /// Remove…: asks first. Removing this Mac signs it out.
    func confirmRemoveDevice(_ device: SyncDeviceList.Device, in window: NSWindow?) {
        if device.current {
            confirmSignOut(in: window)
        } else {
            Confirm.destructive("Remove \(device.name)?",
                                message: "That device will stop syncing and will need a new code to connect again. Its own data stays on it, and the cloud copy isn't changed.",
                                button: "Remove Device", window: window) { Task { await self.removeSyncDevice(device) } }
        }
    }

    func removeSyncDevice(_ device: SyncDeviceList.Device) async {
        guard let (server, token) = syncDeviceConnection() else { return }
        // A sync running now would write to the state this clears.
        await syncController?.idle()
        do {
            let signedOut = try await SyncDevices.remove(device.id, in: container.mainContext, tracker: syncTracker,
                                                         keychain: syncKeychain) { id throws(SyncServerError) in
                try await server.removeDevice(id: id, token: token)
            }
            if signedOut {
                signedOutOfSync()
                return
            }
            syncDevicesProblem = nil
        } catch {
            syncDevicesProblem = SyncDevices.message(for: error)
        }
        await loadSyncDevices()
    }

    /// This Mac was signed out: sync is off, and ad-hoc builds are allowed again (S-070).
    func signedOutOfSync() {
        if !Store.isOverridden { UserDefaults.standard.removeObject(forKey: SyncSetup.signingDefaultsKey) }
        syncDevices = nil
        syncDevicesProblem = nil
        syncStopProblem = nil
        syncDeviceCode = nil
        serverBackupAt = nil
        serverBackupKnown = false
        syncCloudHasData = nil
        syncProblem = nil
        syncNotice = nil
        syncNotices = SyncNotices()
        refreshSyncStatus()
    }
}

/// S-078: Stop Syncing, Sign Out and Delete Cloud Data.
extension AppModel {
    /// Stop Syncing, or Turn Sync Back On (which syncs at once).
    func setSyncStopped(_ stopped: Bool) async {
        if stopped { await syncController?.idle() }
        do {
            try SyncStop.setStopped(stopped, in: container.mainContext, tracker: syncTracker)
            syncStopProblem = nil
            syncStopResult = nil
        } catch {
            syncStopProblem = "BudgieMac couldn't save the sync settings. Try again."
        }
        refreshSyncStatus()
        if !stopped { syncNow() }
    }

    func confirmSignOut(in window: NSWindow?) {
        Confirm.destructive("Sign Out This Mac?",
                            message: "This Mac will stop syncing and be removed from your device list. Your budget stays on this Mac, and the cloud copy isn't changed. You'll need a new code to connect again.",
                            button: "Sign Out", window: window) { Task { await self.signOutThisMac(force: false, window: window) } }
    }

    /// Sign Out. Offline, it offers to sign out on this Mac only.
    func signOutThisMac(force: Bool, window: NSWindow?) async {
        guard !syncStopBusy else { return }
        syncStopBusy = true
        defer { syncStopBusy = false }
        await syncController?.idle()
        let context = container.mainContext
        let server = (SyncState.current(in: context)?.serverURL ?? syncServerAddress).flatMap { try? SyncServer(address: $0) }
        let token = (try? syncKeychain.load()) ?? nil
        do {
            try await SyncDevices.signOut(in: context, tracker: syncTracker, keychain: syncKeychain, force: force) { id throws(SyncServerError) in
                // Without its key this Mac can't ask the server: the same as already removed.
                guard let server, let token else { throw .server(status: 401, code: "bad_token", retryAfter: nil) }
                try await server.removeDevice(id: id, token: token)
            }
            signedOutOfSync()
        } catch {
            syncStopProblem = SyncDevices.message(for: error)
            guard error.kind == .offline else { return }
            DispatchQueue.main.async {
                Confirm.destructive("Sign Out on This Mac Only?",
                                    message: "BudgieMac couldn't reach the sync server, so it can't remove this Mac from your device list. Afterwards, remove this Mac in the device list on another of your devices, so it can no longer sync.",
                                    button: "Sign Out on This Mac Only", window: window) {
                    Task { await self.signOutThisMac(force: true, window: window) }
                }
            }
        }
    }

    /// Delete Cloud Data asks twice.
    func confirmDeleteCloudData(in window: NSWindow?) {
        Confirm.destructive("Delete Your Cloud Data?",
                            message: "This deletes the copy of your budget on the sync server and its nightly server backups. Your budget stays on this Mac. Sync stops here and on your other devices.",
                            button: "Continue", window: window) {
            DispatchQueue.main.async {
                Confirm.destructive("Delete Cloud Data Permanently?",
                                    message: "This can't be undone. Copies may remain in the server's own backups for up to 7 days.",
                                    button: "Delete Cloud Data", window: window) { Task { await self.deleteCloudData() } }
            }
        }
    }

    func deleteCloudData() async {
        guard !syncStopBusy, let (server, token) = syncDeviceConnection() else { return }
        syncStopBusy = true
        defer { syncStopBusy = false }
        await syncController?.idle()
        do {
            let deleted = try await SyncStop.deleteCloudData(in: container.mainContext, tracker: syncTracker) { () throws(SyncServerError) in
                try await server.deleteData(token: token)
            }
            syncStopProblem = nil
            syncStopResult = "Your cloud data was deleted. Your budget on this Mac is untouched. Copies may remain in the server's own backups for up to \(deleted.timeTravelRetentionDays) days."
            // This Mac did it: no notice saying another device did.
            let status = SyncStatus.read(in: container.mainContext)
            _ = syncNotices.next(status)
            showSyncStatus(status)
        } catch {
            syncStopProblem = SyncDevices.message(for: error)
        }
    }

    /// After the cloud data was deleted: back to Start or Join.
    func setUpSyncAgain() async {
        do {
            try SyncStop.setUpAgain(in: container.mainContext, tracker: syncTracker)
        } catch {
            syncStopProblem = "BudgieMac couldn't save the sync settings. Try again."
            return
        }
        syncStopProblem = nil
        syncStopResult = nil
        syncCloudHasData = nil
        syncNotice = nil
        refreshSyncStatus()
    }
}

/// S-079: restoring a backup, or Import Budgie Data, while synced.
extension AppModel {
    /// Sync is set up and started on this Mac (stopped too: changes are still recorded).
    var syncIsOn: Bool {
        ![.off, .notStarted].contains(SyncStatus.read(in: container.mainContext).state)
    }

    static let syncedReplaceWarning = SyncRestore.warning

    /// Before replacing everything while synced: the file must sync, and a
    /// sync first brings in what other devices added, so that's replaced too.
    /// Returns why not, or nil to go ahead. Offline, it goes ahead anyway.
    func prepareSyncedReplace(_ package: BudgieImport.Package) async -> String? {
        do {
            try SyncRestore.check(package)
        } catch {
            return SyncRestore.message(for: error)
        }
        if let syncController {
            await syncController.syncNow()
        }
        return nil
    }
}

extension SyncDeviceCode: Identifiable {
    public var id: String { code }
}

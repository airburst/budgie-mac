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

    private func syncDeviceConnection() -> (SyncServer, DeviceToken)? {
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
            Confirm.destructive("Sign Out This Mac?",
                                message: "This Mac will stop syncing and will need a new code to connect again. Your budget stays on this Mac, and the cloud copy isn't changed.",
                                button: "Sign Out", window: window) { Task { await self.removeSyncDevice(device) } }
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

extension SyncDeviceCode: Identifiable {
    public var id: String { code }
}

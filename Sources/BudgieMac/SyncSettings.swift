import AppKit
import BudgieMacKit
import SwiftData
import SwiftUI

/// S-073: turning sync on, one step at a time. Nothing is sent to the server
/// until the consent is agreed to and a code is entered.
@Observable
final class SyncSetupFlow: Identifiable {
    enum Step { case consent, connect }
    var step: Step = .consent
    var agreed = false
    var code = ""
    var deviceName = Host.current().localizedName ?? "Mac"
    var connecting = false
    var problem: String?
}

/// The consent wording, as Budgie's web app (`SyncConsentStep.tsx`), for a Mac.
enum SyncConsent {
    static let points: [(title: String, text: String)] = [
        ("What is uploaded", "All of your budget data: accounts, transactions, reconciliations, categories, payees, envelopes, budgets and scheduled transactions."),
        ("What stays on this Mac", "Bank text and import rules stay on this Mac, with your account order, shortcuts and other settings."),
        ("Where it goes", "To a sync server run on Cloudflare, in the EU."),
        ("Snapshots", "The server keeps a daily snapshot of your data for 30 days."),
        ("Who can read it", "Your data is encrypted in transit and when stored, but not end-to-end encrypted. The person who runs the sync server can read it."),
        ("Stopping and deleting", "You can stop syncing on this Mac at any time and keep your data here; the copy on the server stays until you delete it. You can sign this Mac out, or delete your data from the server, in Settings > Sync. Deleted data may remain in Cloudflare's backups for up to 7 days."),
    ]
    static let agreement = "I understand, and I agree to upload my data"
}

/// Settings > Sync.
struct SyncSettings: View {
    @Environment(AppModel.self) private var model
    @Query private var states: [SyncState]
    /// Whether Back Up Now worked, once pressed.
    @State private var backedUp: Bool?

    var body: some View {
        @Bindable var model = model
        let state = states.first
        Group {
            if model.syncServerAddress == nil {
                Section {
                    Text("Sync isn't available in this version of BudgieMac.").foregroundStyle(.secondary)
                }
            } else if let state, state.deviceID != nil {
                connected(state)
            } else {
                Section {
                    LabeledContent("Status", value: "Off")
                    LabeledContent("Turn on sync to keep your budget the same on this Mac, your phone and Budgie on the web.") {
                        Button("Turn On Sync…") { model.syncSetup = SyncSetupFlow() }
                    }
                } footer: {
                    Text("While sync is off, your data stays on this Mac.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(item: $model.syncSetup) { flow in SyncSetupSheet(flow: flow) }
        .sheet(item: $model.syncDeviceCode) { code in SyncDeviceCodeSheet(code: code) }
    }

    @ViewBuilder
    private func connected(_ state: SyncState) -> some View {
        let started = state.cursor != nil && state.cursor != "0" && model.syncRun == nil
        let status = model.syncRun?.operation == .join ? "Joining"
            : model.syncRun != nil || state.cursor == "0" ? "Uploading" : state.cursor == nil ? "Connected"
            : model.syncing ? "Syncing…" : model.syncStatus.state.label
        Section {
            LabeledContent("Status", value: status)
            LabeledContent("This Mac", value: state.deviceName ?? "Mac")
            if let host = state.serverURL.flatMap({ URL(string: $0)?.host() }) {
                LabeledContent("Server", value: host)
            }
            if started { startedRows(state) }
        }
        if started && model.syncStatus.state == .cloudDataDeleted {
            Section {
                LabeledContent("The cloud data was deleted, so sync has stopped on this Mac. Set it up again to upload this Mac's budget, or to join a budget another device has uploaded since.") {
                    Button("Set Up Again") { Task { await model.setUpSyncAgain() } }
                }
            }
        } else if started && model.syncStatus.state != .stopped {
            Section {
                LabeledContent("Send your changes and get other devices' now.") {
                    Button(model.syncing ? "Syncing…" : "Sync Now") { model.syncNow() }
                        .disabled(model.syncing)
                }
            } footer: {
                Text("BudgieMac syncs by itself when it opens, a few seconds after you make a change, and every 5 minutes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if model.syncRun == nil { devices(state) }
        if model.syncRun == nil { stopping(state, started: started) }
        if let run = model.syncRun {
            Section { SyncProgressPanel(run: run) }
        } else if state.cursor == nil {
            start(state)
        } else if state.cursor == "0" {
            // The first upload stopped before it finished (S-074).
            Section {
                LabeledContent("Your budget hasn't finished uploading.") {
                    Button("Continue Upload") { Task { await model.continueUpload() } }
                }
            } footer: { problem }
        }
    }

    /// S-076: once started: last sync, changes waiting, last error, and the server's backup.
    @ViewBuilder
    private func startedRows(_ state: SyncState) -> some View {
        let status = model.syncStatus
        LabeledContent("Last Synced", value: status.lastSyncedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
        LabeledContent("Changes Waiting", value: status.pendingCount.formatted())
        // Cloud data deleted has its own section with Set Up Again.
        if status.lastError != nil && status.state != .cloudDataDeleted {
            LabeledContent("Last Error") {
                Text(SyncStatus.notice(status.state, retryAt: status.retryAt) ?? SyncSettings.errorText(status))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        LabeledContent("Last Server Backup", value: SyncSettings.backupText(model.serverBackupAt, known: model.serverBackupKnown))
        if SyncSettings.backupIsLate(model.serverBackupAt, known: model.serverBackupKnown) {
            Label("That's more than 2 days ago, so the nightly server backup may be failing.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// S-077: the devices that sync, Remove…, and Add a Device….
    @ViewBuilder
    private func devices(_ state: SyncState) -> some View {
        Section {
            if let devices = model.syncDevices {
                ForEach(devices, id: \.id) { device in
                    LabeledContent {
                        Button(device.current ? "Sign Out…" : "Remove…") { model.confirmRemoveDevice(device, in: NSApp.keyWindow) }
                    } label: {
                        HStack(spacing: Space.sm) {
                            Text(device.name)
                            if device.current {
                                Text("This Mac")
                                    .font(.caption)
                                    .padding(.horizontal, Space.xs)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                            }
                        }
                        Text(SyncSettings.deviceDates(device))
                    }
                }
            } else if model.syncDevicesProblem == nil {
                LabeledContent("Checking…") { ProgressView().controlSize(.small) }
            }
            LabeledContent("To connect your phone or another computer, make a code here and enter it there.") {
                Button(model.syncMakingCode ? "Making a Code…" : "Add a Device…") { Task { await model.addSyncDevice() } }
                    .disabled(model.syncMakingCode)
            }
        } header: {
            Text("Devices")
        } footer: {
            if let problem = model.syncDevicesProblem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: state.deviceID) { await model.loadSyncDevices() }
    }

    /// S-078: the three ways to stop, and what each keeps and removes.
    @ViewBuilder
    private func stopping(_ state: SyncState, started: Bool) -> some View {
        let stopped = model.syncStatus.state == .stopped
        Section {
            if started && model.syncStatus.state != .cloudDataDeleted {
                stopRow(title: "Stop Syncing on This Mac",
                        keeps: "your budget on this Mac, this Mac's connection and the cloud copy. Changes you make are sent when you turn sync back on, with no code.",
                        removes: "nothing.") {
                    Button(stopped ? "Turn Sync Back On" : "Stop Syncing") { Task { await model.setSyncStopped(!stopped) } }
                }
            }
            stopRow(title: "Sign Out This Mac",
                    keeps: "your budget on this Mac and the cloud copy.",
                    removes: "this Mac's connection, and this Mac from your device list. You'll need a new code to connect again.") {
                Button("Sign Out…") { model.confirmSignOut(in: NSApp.keyWindow) }
            }
            stopRow(title: "Delete Cloud Data",
                    keeps: "your budget on this Mac.",
                    removes: "the copy of your budget on the sync server and its nightly server backups. Sync stops here and on your other devices.") {
                Button("Delete Cloud Data…", role: .destructive) { model.confirmDeleteCloudData(in: NSApp.keyWindow) }
            }
        } header: {
            Text("Stop Syncing")
        } footer: {
            if let problem = model.syncStopProblem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let result = model.syncStopResult {
                Text(result).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(model.syncStopBusy)
    }

    private func stopRow(title: String, keeps: String, removes: String, @ViewBuilder button: () -> some View) -> some View {
        LabeledContent {
            button()
        } label: {
            Text(title)
            Text("\(Text("Keeps:").bold()) \(keeps)\n\(Text("Removes:").bold()) \(removes)")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func deviceDates(_ device: SyncDeviceList.Device) -> String {
        let added = device.createdAt.formatted(date: .abbreviated, time: .omitted)
        let seen = device.lastSeenAt?.formatted(date: .abbreviated, time: .shortened) ?? "not yet"
        return "Added \(added), last seen \(seen)"
    }

    static func errorText(_ status: SyncStatusView) -> String {
        switch status.state {
        case .offline: "BudgieMac couldn't reach the sync server. It tries again by itself."
        case .cloudDataDeleted: "The cloud data was deleted, so this Mac has stopped syncing."
        default: "Sync failed (\(status.errorCode ?? "unknown")). BudgieMac tries again by itself."
        }
    }

    static func backupText(_ date: Date?, known: Bool) -> String {
        guard known else { return "Checking…" }
        guard let date else { return "None yet. The server makes one each night." }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func backupIsLate(_ date: Date?, known: Bool, now: Date = .now) -> Bool {
        guard known, let date else { return false }
        return now.timeIntervalSince(date) > 2 * 24 * 3600
    }

    /// After Connect: Start Sync when the cloud is empty (S-074); Join is S-075.
    @ViewBuilder
    private func start(_ state: SyncState) -> some View {
        Section {
            if model.syncCloudHasData == true {
                join
            } else if model.syncCheckingCloud {
                LabeledContent("Checking the cloud…") { ProgressView().controlSize(.small) }
            } else {
                LabeledContent(model.syncCloudHasData == false
                               ? "The cloud is empty. Start Sync uploads all of your budget from this Mac."
                               : "Start Sync uploads all of your budget from this Mac, if the cloud is empty.") {
                    Button("Start Sync") { Task { await model.startSync() } }
                }
            }
        } footer: { problem }
        .task(id: state.deviceID) { await model.checkCloud() }
    }

    /// Join (S-075): the cloud already holds a budget; this Mac's is replaced.
    @ViewBuilder
    private var join: some View {
        Text("Your budget is already in the cloud. Joining replaces the budget on this Mac with the cloud's; bank text and import rules stay on this Mac. Back up first to keep a copy of what's here.")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        LabeledContent {
            HStack {
                Button("Back Up Now") { backedUp = model.backUp() != nil }
                Button("Join…") { model.confirmJoin(in: NSApp.keyWindow) }
            }
        } label: {
            if let backedUp {
                Text(backedUp ? "Backed up." : "BudgieMac couldn't back up.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var problem: some View {
        if let problem = model.syncProblem {
            Label(problem, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Start or Join while it runs (S-074, S-075).
@Observable
final class SyncRun {
    let operation: SyncProgressText.Operation
    /// Nil until the server first answers.
    var progress: SyncProgress?

    init(_ operation: SyncProgressText.Operation, progress: SyncProgress? = nil) {
        self.operation = operation
        self.progress = progress
    }
}

/// What a running Start or Join has done: a spinner, a bar and the counts.
struct SyncProgressPanel: View {
    let run: SyncRun

    var body: some View {
        let view = SyncProgressText.describe(run.operation, run.progress)
        VStack(alignment: .leading, spacing: Space.md) {
            HStack(spacing: Space.md) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(view.title).font(.headline)
                    Text(view.detail).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if let fraction = view.fraction {
                ProgressView(value: fraction).accessibilityLabel(view.title)
            } else {
                ProgressView().progressViewStyle(.linear).accessibilityLabel(view.title)
            }
            if run.operation != .sync {
                Text("This can take a few minutes. Keep BudgieMac open until it finishes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Space.xs)
    }
}

/// Turn On Sync…: the consent, then Connect with a code.
struct SyncSetupSheet: View {
    @Bindable var flow: SyncSetupFlow
    @Environment(AppModel.self) private var model
    @FocusState private var codeFocused: Bool

    var body: some View {
        Group {
            switch flow.step {
            case .consent: consent
            case .connect: connect
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fitsContent()
        .noInitialFocus()
    }

    private var consent: some View {
        Form {
            Section {
                ForEach(SyncConsent.points, id: \.title) { point in
                    Text("\(Text(point.title + ".").bold().foregroundStyle(.primary)) \(point.text)")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SheetHeading(title: "Before You Turn On Sync",
                             text: "BudgieMac keeps your data on this Mac unless you turn on sync. Please read this first.")
            }
            Section {
                Toggle(SyncConsent.agreement, isOn: $flow.agreed).toggleStyle(.checkbox)
            }
        }
        .navigationTitle("Before You Turn On Sync")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { model.syncSetup = nil }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Continue") { model.agreeToSync() }
                    .disabled(!flow.agreed)
            }
        }
    }

    private var connect: some View {
        Form {
            Section {
                TextField("Code", text: $flow.code, prompt: Text("ABCD-EFGH"))
                    .focused($codeFocused)
                    .autocorrectionDisabled()
                TextField("Device Name", text: $flow.deviceName)
                if let problem = flow.problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SheetHeading(title: "Connect This Mac",
                             text: "Enter the invite code you were given, or a device code from a device that already syncs.")
            }
        }
        .disabled(flow.connecting)
        .navigationTitle("Connect This Mac")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { model.syncSetup = nil }
                    .disabled(flow.connecting)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(flow.connecting ? "Connecting…" : "Connect") { Task { await model.connectSync() } }
                    .disabled(flow.connecting || flow.code.trimmingCharacters(in: .whitespaces).isEmpty
                              || flow.deviceName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear { codeFocused = true }
    }
}

/// S-077: Add a Device…: the code, when it expires, and Copy.
struct SyncDeviceCodeSheet: View {
    let code: SyncDeviceCode
    @Environment(AppModel.self) private var model
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code.code, forType: .string)
                        copied = true
                    }
                } label: {
                    Text(code.code)
                        .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                        .accessibilityLabel("Device code \(code.code)")
                }
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(SyncDevices.expiry(code.expiresAt, now: context.date))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SheetHeading(title: "Add a Device",
                             text: "In Budgie on your phone or on the web, or in BudgieMac on another Mac, turn on sync and enter this code.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fitsContent()
        .noInitialFocus()
        .navigationTitle("Add a Device")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    model.syncDeviceCode = nil
                    Task { await model.loadSyncDevices() }
                }
            }
        }
    }
}

/// A sheet's title and what it's for, above its first section (a sheet shows no window title).
private struct SheetHeading: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).font(.headline).foregroundStyle(.primary)
            Text(text).font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .textCase(nil)
        .padding(.bottom, Space.xs)
    }
}

/// S-073: what Turn On Sync… does.
extension AppModel {
    /// The app's version, recorded with the consent.
    static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }

    /// The token's Keychain item. Test and snapshot runs use their own, never the real one.
    var syncKeychain: SyncKeychain {
        Store.isOverridden ? SyncKeychain(service: "net.fairhursts.budgiemac.sync.selftest") : .app
    }

    /// Continue: records the consent; nothing has been sent yet.
    func agreeToSync() {
        guard let flow = syncSetup, flow.agreed else { return }
        do {
            try SyncSetup.recordConsent(in: container.mainContext, appVersion: Self.appVersion)
            flow.step = .connect
        } catch {
            flow.problem = "BudgieMac couldn't save your agreement. Try again."
        }
    }

    /// Connect: enrols this Mac with the code. A refusal says why and changes nothing.
    func connectSync() async {
        guard let flow = syncSetup, let address = syncServerAddress, let server = try? SyncServer(address: address) else { return }
        flow.connecting = true
        flow.problem = nil
        defer { flow.connecting = false }
        do {
            let enrolment = try await SyncSetup.connect(
                code: flow.code, deviceName: flow.deviceName, serverAddress: address, in: container.mainContext,
                tracker: syncTracker, keychain: syncKeychain,
                enrol: { code, name throws(SyncServerError) in try await server.enrol(code: code, deviceName: name) },
                forget: { enrolment in try? await server.removeDevice(id: enrolment.deviceID, token: enrolment.token) })
            // S-070: build.sh now refuses ad-hoc signing, which would lose the token.
            if !Store.isOverridden { UserDefaults.standard.set(true, forKey: SyncSetup.signingDefaultsKey) }
            syncCloudHasData = enrolment.hasData
            syncProblem = nil
            syncSetup = nil
            refreshSyncStatus()
        } catch {
            flow.problem = SyncSetup.message(for: error)
        }
    }

    // MARK: S-074: Start

    /// The server and this Mac's token; nil (with the reason shown) without them.
    private func syncConnection() -> (server: SyncServer, token: DeviceToken)? {
        guard let address = SyncState.current(in: container.mainContext)?.serverURL ?? syncServerAddress,
              let server = try? SyncServer(address: address) else { return nil }
        guard let token = (try? syncKeychain.load()) ?? nil else {
            syncProblem = "BudgieMac can't find this Mac's sync key in your keychain. Sign this Mac out, then connect it again."
            return nil
        }
        return (server, token)
    }

    private func syncEngine(_ connection: (server: SyncServer, token: DeviceToken), run: SyncRun) -> SyncEngine {
        let engine = SyncEngine(context: container.mainContext, tracker: syncTracker, server: connection.server, token: connection.token)
        engine.onProgress = { [weak run] progress in run?.progress = progress }
        return engine
    }

    /// After a relaunch the enrol answer is gone: ask the server whether the
    /// cloud holds data, before this Mac has sent anything.
    func checkCloud() async {
        guard syncCloudHasData == nil, !syncCheckingCloud, syncRun == nil,
              SyncState.current(in: container.mainContext)?.cursor == nil, let connection = syncConnection() else { return }
        syncCheckingCloud = true
        defer { syncCheckingCloud = false }
        do {
            syncCloudHasData = try await SyncStart.serverHasData { cursor, push in
                try await connection.server.sync(cursor: cursor, push: push, token: connection.token)
            }
            syncProblem = nil
        } catch {
            syncProblem = SyncStart.message(for: error, uploading: false)
        }
    }

    /// Start Sync: uploads this Mac's budget to an empty cloud.
    func startSync() async {
        guard syncRun == nil, let connection = syncConnection() else { return }
        let run = SyncRun(.start)
        syncRun = run
        syncProblem = nil
        defer { syncRun = nil }
        do {
            try await SyncStart.start(in: container.mainContext, tracker: syncTracker, engine: syncEngine(connection, run: run),
                                      transport: { cursor, push in try await connection.server.sync(cursor: cursor, push: push, token: connection.token) },
                                      hasData: syncCloudHasData)
        } catch {
            if case SyncStartError.serverHasData = error { syncCloudHasData = true }
            let uploading = SyncState.current(in: container.mainContext)?.cursor != nil
            syncProblem = SyncStart.message(for: error, uploading: uploading)
        }
        showSyncStatus(SyncStatus.read(in: container.mainContext))
    }

    /// Join…: asks first, on the Settings window.
    func confirmJoin(in window: NSWindow?) {
        Confirm.destructive("Replace This Mac's Budget?",
                            message: "All the budget data on this Mac will be replaced with the cloud's. This can't be undone. Back up first if you need a copy.",
                            button: "Replace and Join", window: window) { Task { await self.joinSync() } }
    }

    /// Join, once confirmed: replaces this Mac's budget with the cloud's, then
    /// syncs once to send any fixes the apply made (none from the old data).
    func joinSync() async {
        guard syncRun == nil, let connection = syncConnection() else { return }
        let run = SyncRun(.join)
        syncRun = run
        syncProblem = nil
        defer { syncRun = nil }
        let engine = syncEngine(connection, run: run)
        do {
            try await engine.join()
        } catch {
            if case SyncStartError.cloudEmpty = error { syncCloudHasData = false }
            syncProblem = SyncStart.message(for: error, uploading: false)
            return
        }
        run.progress = nil
        _ = try? await engine.sync()
        showSyncStatus(SyncStatus.read(in: container.mainContext))
    }

    /// Continue Upload: carries on a first upload that stopped.
    func continueUpload() async {
        guard syncRun == nil, let connection = syncConnection() else { return }
        let run = SyncRun(.start)
        syncRun = run
        syncProblem = nil
        defer { syncRun = nil }
        do {
            try await syncEngine(connection, run: run).sync()
        } catch {
            syncProblem = SyncStart.message(for: error, uploading: true)
        }
        showSyncStatus(SyncStatus.read(in: container.mainContext))
    }
}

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
    }

    @ViewBuilder
    private func connected(_ state: SyncState) -> some View {
        Section {
            LabeledContent("Status", value: state.cursor == nil ? "Connected" : "On")
            LabeledContent("This Mac", value: state.deviceName ?? "Mac")
            if let host = state.serverURL.flatMap({ URL(string: $0)?.host() }) {
                LabeledContent("Server", value: host)
            }
        } footer: {
            if state.cursor == nil {
                Text(model.syncCloudHasData == true
                     ? "Your budget is already in the cloud. Next, this Mac joins it."
                     : "Next, start syncing from this Mac: it uploads your budget.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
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
            syncSetup = nil
        } catch {
            flow.problem = SyncSetup.message(for: error)
        }
    }
}

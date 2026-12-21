import AppKit
import BudgieMacKit
import SwiftData
import IOKit.pwr_mgt
import SwiftUI

/// Screenshot mode for agents.
///   APP_STORE=/tmp/test.store APP_SNAPSHOT=/tmp/shots ~/Applications/BudgieMac.app/Contents/MacOS/BudgieMac
/// writes <page>-light.png and <page>-dark.png for every sidebar page, and
/// settings-<tab>-light.png and settings-<tab>-dark.png for every Settings tab, then quits.
/// Each PNG gets a <page>-<mode>-layout.json with the grid probes (tools/check-layout.swift).
/// APP_SNAPSHOT_PAGES=accounts,budget limits the pages. Add "settings" to include Settings,
/// "import" for the import confirmation and banner, "add-account" for the Add Account sheet,
/// "register" for the Everyday Current and credit card registers and the Add Transaction sheet.
/// Add APP_ACCENT=<id> to see the pages in another accent.
enum Snapshot {
    static var requested: Bool { ProcessInfo.processInfo.environment["APP_SNAPSHOT"].map { !$0.isEmpty } ?? false }

    static func runIfRequested(model: AppModel, openSettings: OpenSettingsAction) {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["APP_SNAPSHOT"], !dir.isEmpty else { return }
        // Snapshots never run against the real database.
        guard Store.isOverridden else {
            print("SNAPSHOT refused: set APP_STORE to a file in /tmp")
            NSApp.terminate(nil)
            return
        }
        let only = env["APP_SNAPSHOT_PAGES"].map { Set($0.split(separator: ",").map(String.init)) }
        Task {
            // A sleeping display gives screencapture nothing. Declaring user
            // activity wakes it; the assertion keeps it on until the run quits.
            var activity: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity("Snapshots" as CFString, kIOPMUserActiveLocal, &activity)
            var awake: IOPMAssertionID = 0
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Snapshots" as CFString, &awake)
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? await Task.sleep(for: .seconds(1.5))
            for mode in ["light", "dark"] {
                NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                for page in SidebarItem.allCases where only?.contains(page.rawValue) ?? true {
                    model.sidebar = .page(page)
                    try? await Task.sleep(for: .seconds(0.8))
                    capture(to: "\(dir)/\(page.rawValue)-\(mode).png")
                    if page == .reports {
                        // The Net Worth readout, as on hover.
                        model.netWorthFocus = Budget.month(of: Day.today)
                        try? await Task.sleep(for: .seconds(0.5))
                        capture(to: "\(dir)/reports-focus-\(mode).png")
                        model.netWorthFocus = nil
                    }
                }
            }
            if only == nil || only?.contains("register") == true {
                // The first two open accounts by name: a credit card and a bank account in the seed data.
                let open = (try? model.container.mainContext.fetch(Account.openAccounts)) ?? []
                let shown = open.filter { $0.name == "Everyday Current" || $0.type == .creditCard }
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    for account in shown {
                        model.sidebar = .account(account.uuid)
                        try? await Task.sleep(for: .seconds(0.8))
                        capture(to: "\(dir)/register-\(account.type.rawValue)-\(mode).png")
                    }
                    if let current = shown.first(where: { $0.type == .bank }) {
                        // S-011: the register with reconciled rows hidden.
                        let context = model.container.mainContext
                        model.sidebar = .account(current.uuid)
                        Preferences.current(in: context).hideReconciled = true
                        try? await Task.sleep(for: .seconds(0.8))
                        capture(to: "\(dir)/register-filtered-\(mode).png")
                        Preferences.current(in: context).hideReconciled = false
                        try? await Task.sleep(for: .seconds(0.5))
                        model.transactionSheet = .add(account: current.uuid)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/add-transaction-\(mode).png", withSheet: true)
                        model.transactionSheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                        // A reconciled transaction, to show the edit warning.
                        if let reconciled = current.transactions.first(where: \.reconciled) {
                            model.transactionSheet = .edit(reconciled.persistentModelID)
                            try? await Task.sleep(for: .seconds(1))
                            capture(to: "\(dir)/edit-transaction-\(mode).png", withSheet: true)
                            model.transactionSheet = nil
                            try? await Task.sleep(for: .seconds(0.5))
                            // S-008: deleting it asks first. Cancel closes the alert.
                            model.selectedTransactions = [reconciled.persistentModelID]
                            model.deleteSelectedTransactions(undoManager: nil)
                            try? await Task.sleep(for: .seconds(1))
                            capture(to: "\(dir)/delete-reconciled-\(mode).png", withSheet: true)
                            for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) } }
                            model.selectedTransactions = []
                            try? await Task.sleep(for: .seconds(0.5))
                        }
                    }
                }
            }
            if only == nil || only?.contains("categories") == true {
                // S-016: Add Sub-category under Food, with Transfer offered as a type.
                let categories = (try? model.container.mainContext.fetch(Category.visibleCategories)) ?? []
                if let food = categories.first(where: { $0.name == "Food" && $0.parent == nil }) {
                    for mode in ["light", "dark"] {
                        NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                        model.sidebar = .page(.categories)
                        model.categorySheet = .add(parent: food.persistentModelID)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/add-category-\(mode).png", withSheet: true)
                        model.categorySheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                }
            }
            if only == nil || only?.contains("scheduled") == true {
                // M4: Edit Scheduled Transaction (monthly), and Record for the transfer.
                let schedules = (try? model.container.mainContext.fetch(FetchDescriptor<ScheduledTransaction>())) ?? []
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    model.sidebar = .page(.scheduled)
                    if let rent = schedules.first(where: { $0.payee == "Rent" }) {
                        model.scheduleSheet = .edit(rent.persistentModelID)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/edit-schedule-\(mode).png", withSheet: true)
                        model.scheduleSheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                    if let saver = schedules.first(where: { $0.transferToAccount != nil }) {
                        model.transactionSheet = .record(saver.persistentModelID)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/record-schedule-\(mode).png", withSheet: true)
                        model.transactionSheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                }
            }
            if only == nil || only?.contains("qif") == true {
                // S-055: a bank QIF with one row already in the register.
                // S-062: rows filled by a rule learned from that duplicate, a payee name,
                // a near payee, and one left blank.
                let open = (try? model.container.mainContext.fetch(Account.openAccounts)) ?? []
                if let current = open.first(where: { $0.name == "Everyday Current" }) {
                    let file = URL(fileURLWithPath: "/tmp/BudgieMac-snapshot.qif")
                    try? "!Type:Bank\nD25/10/2026\nPCORNER GROCER 0412\nT-81.02\n^\nD26/10/2026\nPBIG SUPERMARKET 22\nT-108.45\nMWeekly shop\n^\nD27/10/2026\nPEMPLOYER LTD\nT2345.67\n^\nD28/10/2026\nPCORNER GROCER 0413\nT-23.40\n^\nD29/10/2026\nPZETTLE_*THE NOODLE\nT-18.50\n^\n"
                        .write(to: file, atomically: true, encoding: .utf8)
                    for mode in ["light", "dark"] {
                        NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                        model.sidebar = .account(current.uuid)
                        model.openQif(file, account: current.uuid)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/qif-review-\(mode).png", withSheet: true)
                        model.qifReview = nil
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                }
            }
            if only == nil || only?.contains("budget") == true {
                // M5: templates (no envelopes), Add Envelope, Move Money.
                let context = model.container.mainContext
                let envelopes = (try? context.fetch(FetchDescriptor<Envelope>())) ?? []
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    model.sidebar = .page(.budget)
                    model.budgetMonth = "2026-10"
                    envelopes.forEach { $0.active = false }
                    try? await Task.sleep(for: .seconds(0.8))
                    capture(to: "\(dir)/budget-templates-\(mode).png")
                    envelopes.forEach { $0.active = true }
                    if let food = envelopes.first(where: { $0.name == "Groceries" }) {
                        model.envelopeSheet = .edit(food.persistentModelID)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/edit-envelope-\(mode).png", withSheet: true)
                        model.envelopeSheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                    model.movingMoney = true
                    try? await Task.sleep(for: .seconds(1))
                    capture(to: "\(dir)/move-money-\(mode).png", withSheet: true)
                    model.movingMoney = false
                    try? await Task.sleep(for: .seconds(0.5))
                }
            }
            if only == nil || only?.contains("forecast") == true {
                let open = (try? model.container.mainContext.fetch(Account.openAccounts)) ?? []
                if let current = open.first(where: { $0.name == "Everyday Current" }) {
                    for mode in ["light", "dark"] {
                        NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                        model.sidebar = .account(current.uuid)
                        model.forecastFor = current.uuid
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/forecast-\(mode).png")
                        // The hover readout, on the day of a future register entry.
                        model.forecastFocus = Day.parse("2026-11-20")
                        try? await Task.sleep(for: .seconds(0.5))
                        capture(to: "\(dir)/forecast-focus-\(mode).png")
                        model.forecastFor = nil
                    }
                }
            }
            if only == nil || only?.contains("reconcile") == true {
                // M3: the Reconcile… sheet, then the reconcile page with a pending statement.
                let open = (try? model.container.mainContext.fetch(Account.openAccounts)) ?? []
                if let current = open.first(where: { $0.name == "Everyday Current" }) {
                    for mode in ["light", "dark"] {
                        NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                        model.sidebar = .account(current.uuid)
                        model.reconcileSheet = ReconcileTarget(account: current.uuid)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/reconcile-start-\(mode).png", withSheet: true)
                        model.reconcileSheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                        model.startReconcile(current, date: Day.today, balance: Decimal(string: "4750")!)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/reconcile-\(mode).png")
                        model.stopReconcile(current)
                    }
                }
            }
            if only == nil || only?.contains("payees") == true {
                // S-019: Edit Payee for Corner Grocer.
                let payees = (try? model.container.mainContext.fetch(FetchDescriptor<Payee>())) ?? []
                if let grocer = payees.first(where: { $0.name == "Corner Grocer" }) {
                    for mode in ["light", "dark"] {
                        NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                        model.sidebar = .page(.payees)
                        model.payeeSheet = .edit(grocer.persistentModelID)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/edit-payee-\(mode).png", withSheet: true)
                        model.payeeSheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                }
            }
            if only == nil || only?.contains("add-account") == true {
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    model.accountSheet = .add
                    try? await Task.sleep(for: .seconds(1))
                    capture(to: "\(dir)/add-account-\(mode).png", withSheet: true)
                    model.accountSheet = nil
                    try? await Task.sleep(for: .seconds(0.5))
                    // S-010: Edit Account, and the Close Account confirmation.
                    let open = (try? model.container.mainContext.fetch(Account.openAccounts)) ?? []
                    if let card = open.first(where: { $0.type == .creditCard }) {
                        model.accountSheet = .edit(card.uuid)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/edit-account-\(mode).png", withSheet: true)
                        model.accountSheet = nil
                        try? await Task.sleep(for: .seconds(0.5))
                        model.closeAccount(card, undoManager: nil)
                        try? await Task.sleep(for: .seconds(1))
                        capture(to: "\(dir)/close-account-\(mode).png", withSheet: true)
                        for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) } }
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                }
            }
            if only == nil || only?.contains("import") == true {
                await captureImport(model: model, dir: dir)
            }
            if only == nil || only?.contains("about") == true {
                // The About panel stays open while the mode changes: closed, it doesn't come back.
                AboutPanel.show()
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    try? await Task.sleep(for: .seconds(1))
                    guard let panel = NSApp.windows.first(where: { $0.isVisible && !$0.canBecomeMain && !$0.isSheet && $0.frame.width < 600 }) else {
                        print("SNAPSHOT: no About panel")
                        break
                    }
                    capture(to: "\(dir)/about-\(mode).png", window: panel)
                    // S-058: What's New, opened by the About panel's link as a click opens it.
                    AboutPanel.creditsView()?.clicked(onLink: AboutPanel.releasesURL, at: 0)
                    try? await Task.sleep(for: .seconds(1))
                    if let whatsNew = NSApp.windows.first(where: { $0.isVisible && $0.title.hasPrefix("What's New") }) {
                        capture(to: "\(dir)/whats-new-\(mode).png", window: whatsNew)
                        whatsNew.close()
                    } else {
                        print("SNAPSHOT: the What's New link did not open its window")
                    }
                }
                NSApp.windows.first { $0.isVisible && !$0.canBecomeMain && !$0.isSheet && $0.frame.width < 600 }?.close()
            }
            if only == nil || only?.contains("settings") == true {
                let main = NSApp.windows.first { $0.canBecomeMain && !$0.isSheet }
                // S-073: show Settings > Sync as a build with a sync server has it.
                if model.syncServerAddress == nil { model.syncServerAddress = "https://sync.example.com" }
                openSettings()
                try? await Task.sleep(for: .seconds(1))
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    for tab in SettingsTab.allCases {
                        model.settingsTab = tab
                        try? await Task.sleep(for: .seconds(0.8))
                        let settings = NSApp.windows.first { $0.isVisible && $0 !== main && !$0.isSheet }
                        capture(to: "\(dir)/settings-\(tab.rawValue)-\(mode).png", window: settings)
                    }
                }
                // S-064: Import Rules before any import has taught anything.
                let context = model.container.mainContext
                for rule in (try? context.fetch(FetchDescriptor<ImportRule>())) ?? [] { context.delete(rule) }
                try? context.save()
                model.settingsTab = .importRules
                for mode in ["light", "dark"] {
                    NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                    try? await Task.sleep(for: .seconds(0.8))
                    let settings = NSApp.windows.first { $0.isVisible && $0 !== main && !$0.isSheet }
                    capture(to: "\(dir)/settings-importRules-empty-\(mode).png", window: settings)
                }
                await captureSyncSetup(model: model, dir: dir, main: main)
            }
            print("SNAPSHOT done \(dir)")
            // An open sheet refuses terminate, and the run would wait forever.
            for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
            NSApp.terminate(nil)
        }
    }

    /// S-073: Turn On Sync…: the consent (before and after ticking), Connect
    /// (empty, and after a wrong code), and the tab once connected.
    private static func captureSyncSetup(model: AppModel, dir: String, main: NSWindow?) async {
        model.settingsTab = .sync
        let settings = { NSApp.windows.first { $0.isVisible && $0 !== main && !$0.isSheet } }
        for mode in ["light", "dark"] {
            NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
            let flow = SyncSetupFlow()
            flow.deviceName = "Mark's MacBook Pro"
            model.syncSetup = flow
            try? await Task.sleep(for: .seconds(1))
            capture(to: "\(dir)/sync-consent-\(mode).png", window: settings(), withSheet: true)
            flow.agreed = true
            try? await Task.sleep(for: .seconds(0.5))
            capture(to: "\(dir)/sync-consent-agreed-\(mode).png", window: settings(), withSheet: true)
            flow.step = .connect
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/sync-connect-\(mode).png", window: settings(), withSheet: true)
            flow.code = "WXYZ-1234"
            flow.problem = SyncSetup.message(for: .server(.server(status: 400, code: "bad_code", retryAfter: nil)))
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/sync-connect-bad-code-\(mode).png", window: settings(), withSheet: true)
            model.syncSetup = nil
            try? await Task.sleep(for: .seconds(0.5))
        }
        // Connected, before Start or Join, the cloud empty (S-074). The snapshot store is in /tmp.
        model.syncCloudHasData = false
        let context = model.container.mainContext
        let state = SyncState.current(in: context) ?? SyncState()
        if state.modelContext == nil { context.insert(state) }
        state.deviceID = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
        state.deviceName = "Mark's MacBook Pro"
        state.serverURL = "https://sync.example.com"
        try? context.save()
        // S-077: the devices that sync.
        let now = Date.now
        model.syncDevices = [
            SyncDeviceList.Device(id: "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47", name: "Mark's MacBook Pro",
                                  createdAt: now.addingTimeInterval(-14 * 86400), lastSeenAt: now.addingTimeInterval(-60), current: true),
            SyncDeviceList.Device(id: "9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50", name: "Mark's iPhone",
                                  createdAt: now.addingTimeInterval(-13 * 86400), lastSeenAt: now.addingTimeInterval(-3 * 3600), current: false),
            SyncDeviceList.Device(id: "6a0e3f2b-1c4d-4e5f-8a9b-0c1d2e3f4a5b", name: "Budgie on the web",
                                  createdAt: now.addingTimeInterval(-86400), lastSeenAt: nil, current: false),
        ]
        for mode in ["light", "dark"] {
            NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-connected-\(mode).png", window: settings())
            // Start Sync, while it uploads.
            model.syncRun = SyncRun(.start, progress: SyncProgress(sent: 500, toSend: 1545))
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-uploading-\(mode).png", window: settings())
            model.syncRun = nil
            // S-075: the cloud has data: Join, its confirmation, and the download.
            model.syncCloudHasData = true
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-join-\(mode).png", window: settings())
            model.confirmJoin(in: settings())
            try? await Task.sleep(for: .seconds(1))
            capture(to: "\(dir)/sync-join-confirm-\(mode).png", window: settings(), withSheet: true)
            for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
            model.syncRun = SyncRun(.join, progress: SyncProgress(received: 1200))
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-downloading-\(mode).png", window: settings())
            model.syncRun = nil
            model.syncCloudHasData = false
        }
        // Started (S-076): up to date, then an error with a late server backup.
        let synced = Date.now.addingTimeInterval(-120)
        state.cursor = "1795343400000|accounts/x"
        state.lastSyncedAt = synced
        try? context.save()
        model.serverBackupKnown = true
        for mode in ["light", "dark"] {
            NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
            model.syncStatus = SyncStatusView(state: .synced, lastSyncedAt: synced)
            model.serverBackupAt = Date.now.addingTimeInterval(-8 * 3600)
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-on-\(mode).png", window: settings())
            model.syncStatus = SyncStatusView(state: .error, pendingCount: 3, lastSyncedAt: synced.addingTimeInterval(-3 * 86400),
                                              lastError: "server 500 internal", errorCode: "internal")
            model.serverBackupAt = Date.now.addingTimeInterval(-3 * 86400)
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-error-\(mode).png", window: settings())
            // S-078: stopped on this Mac, then the cloud data deleted.
            state.stopped = true
            try? context.save()
            model.syncStatus = SyncStatusView(state: .stopped, pendingCount: 2, lastSyncedAt: synced)
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-stopped-\(mode).png", window: settings())
            // The Stop Syncing section, at the bottom of the tab.
            scrollToEnd(settings())
            try? await Task.sleep(for: .seconds(0.5))
            capture(to: "\(dir)/settings-sync-stop-\(mode).png", window: settings())
            state.stopped = false
            try? context.save()
            model.syncStatus = SyncStatusView(state: .cloudDataDeleted, lastSyncedAt: synced, lastError: "the cloud data was deleted from this Mac",
                                              errorCode: "data_reset")
            model.syncStopResult = "Your cloud data was deleted. Your budget on this Mac is untouched. Copies may remain in the server's own backups for up to 7 days."
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/settings-sync-deleted-\(mode).png", window: settings())
            model.syncStopResult = nil
            model.syncStatus = SyncStatusView(state: .error, pendingCount: 3, lastSyncedAt: synced.addingTimeInterval(-3 * 86400),
                                              lastError: "server 500 internal", errorCode: "internal")
            // S-077: Add a Device….
            model.syncDeviceCode = SyncDeviceCode(code: "7KQ2-M9XD", expiresAt: Date.now.addingTimeInterval(SyncDevices.codeLifetime))
            try? await Task.sleep(for: .seconds(1))
            capture(to: "\(dir)/sync-device-code-\(mode).png", window: settings(), withSheet: true)
            model.syncDeviceCode = nil
            try? await Task.sleep(for: .seconds(0.5))
        }
        // The window's status item, and a notice.
        settings()?.close()
        for mode in ["light", "dark"] {
            NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
            model.syncStatus = SyncStatusView(state: .pending, pendingCount: 3, lastSyncedAt: synced)
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/sync-status-waiting-\(mode).png", window: main)
            model.syncStatus = SyncStatusView(state: .disconnected, lastSyncedAt: synced)
            model.syncNotice = SyncStatus.notice(.disconnected, retryAt: nil)
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/sync-notice-\(mode).png", window: main)
            model.syncNotice = nil
        }
        model.syncStatus = SyncStatusView(state: .off)
        model.serverBackupKnown = false
        model.serverBackupAt = nil
        model.syncCloudHasData = nil
        model.syncDevices = nil
        context.delete(state)
        try? context.save()
    }

    /// S-002: the Replace All Data confirmation and the banner after an import.
    private static func captureImport(model: AppModel, dir: String) async {
        let empty = #"{"manifest":{"formatVersion":1,"applicationVersion":"0.16.3","exportedAt":"2026-10-27T12:00:00.000Z"},"preferences":{},"accounts":[],"categories":[],"transactions":[],"accountReconciliations":[],"scheduledTransactions":[],"payees":[],"envelopes":[],"envelopeCategories":[],"budgetAllocations":[],"budgetTransfers":[]}"#
        guard let package = try? JSONDecoder().decode(BudgieImport.Package.self, from: Data(empty.utf8)) else { return }
        let context = model.container.mainContext
        let accounts = (try? context.fetchCount(FetchDescriptor<Account>())) ?? 0
        let transactions = (try? context.fetchCount(FetchDescriptor<Transaction>())) ?? 0
        model.sidebar = .page(.accounts)
        for mode in ["light", "dark"] {
            NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
            model.importFlow.confirm(ImportFlow.Pending(fileName: "budgie-export-2026-10-27.json", package: package,
                                                        accounts: accounts, transactions: transactions), in: model)
            try? await Task.sleep(for: .seconds(1))
            capture(to: "\(dir)/import-confirm-\(mode).png", withSheet: true)
            for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) } }
            model.importFlow.banner = "Imported 7 accounts and 1,234 transactions from Budgie."
            try? await Task.sleep(for: .seconds(0.8))
            capture(to: "\(dir)/import-banner-\(mode).png")
            model.importFlow.banner = nil
        }
    }

    /// Captures the real window with screencapture, so glass, sidebars, and
    /// materials look exactly as on screen. That needs Screen Recording
    /// permission for the app that started this one (your terminal, or Claude).
    /// Without it, falls back to drawing the view hierarchy, which leaves
    /// sidebars and glass blank.
    /// `withSheet` captures the window's attached sheet or alert (a window of its own) instead,
    /// in the fallback too.
    /// Set once screencapture has failed three times: no Screen Recording permission.
    private static var screencaptureFailed = false

    /// Scrolls a window's tallest scroll view to its end, to show what's below the fold.
    private static func scrollToEnd(_ window: NSWindow?) {
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        guard let content = window?.contentView,
              let scroll = scrollViews(content).max(by: { $0.frame.height < $1.frame.height }),
              let document = scroll.documentView else { return }
        let y = document.isFlipped ? max(0, document.frame.height - scroll.contentView.bounds.height) : 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private static func capture(to path: String, window: NSWindow? = nil, withSheet: Bool = false) {
        // Another app can hide this one while snapshots run (computer use hides
        // apps it does not control). Hidden windows cannot be captured.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        guard let window = window ?? NSApp.windows.first(where: { $0.canBecomeMain && !$0.isSheet }) else {
            print("SNAPSHOT no window")
            return
        }
        // Active, like a window someone is using: real accent colors and focus rings.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        let size = window.contentView?.bounds.size ?? .zero
        GridProbes.shared.write(to: path.replacingOccurrences(of: ".png", with: "-layout.json"), window: size)
        try? FileManager.default.removeItem(atPath: path)
        // The first capture of a run sometimes misses the window. Try three times.
        // The sheet or alert is a window of its own; both ways of capturing take it.
        let sheet = withSheet ? window.attachedSheet ?? NSApp.windows.first(where: { $0.isSheet && $0.isVisible }) : nil
        if withSheet, sheet == nil { print("SNAPSHOT no sheet for \(path), capturing the window") }
        let target = sheet ?? window
        // The first capture of a run sometimes misses the window. Try three
        // times, or once when screencapture has already failed this run.
        for _ in 1...(screencaptureFailed ? 1 : 3) {
            let shot = Process()
            shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = ["-x", "-o", "-l", String(target.windowNumber), path]
            try? shot.run()
            shot.waitUntilExit()
            if FileManager.default.fileExists(atPath: path) {
                print("SNAPSHOT \(path)")
                return
            }
            if !screencaptureFailed { Thread.sleep(forTimeInterval: 0.5) }
        }
        screencaptureFailed = true
        guard let view = target.contentView?.superview ?? target.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
            print("SNAPSHOT \(path) (fallback: no Screen Recording permission, sidebars and glass are blank)")
        }
    }
}

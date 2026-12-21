import BudgieMacKit
import SwiftData
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 280)
        } detail: {
            VStack(spacing: 0) {
                // S-076: a sync notice, above whichever page is open.
                if let notice = model.syncNotice {
                    SyncNoticeBanner(text: notice) { model.syncNotice = nil }
                }
                detail
            }
        }
        .sheet(item: Bindable(model).accountSheet) { mode in
            // No .noInitialFocus(): this sheet opens with focus in Name (S-004).
            NavigationStack { AccountSheet(mode: mode) }
        }
        .sheet(item: Bindable(model).transactionSheet) { mode in
            NavigationStack { TransactionSheet(mode: mode) }
        }
        .sheet(item: Bindable(model).reconcileSheet) { target in
            NavigationStack { ReconcileStartSheet(accountID: target.account) }
        }
        .sheet(item: Bindable(model).qifReview) { review in
            NavigationStack { QifReviewSheet(review: review) }
        }
        .modifier(ImportFlowModifier())
        .toolbar {
            ToolbarItem(placement: .status) { SyncStatusItem() }
        }
        .task {
            // S-052: the chosen appearance, before sync can hold things up
            // (the start page is set when the model is made).
            if !Snapshot.requested { model.applyAppearance() }
            AboutPanel.openWindowAction = openWindow
            SeedData.insertIfRequested(into: model)
            // S-015: a first launch with no data gets Budgie's default categories.
            if DefaultCategories.seedIfEmpty(model.container.mainContext) > 0 { try? model.container.mainContext.save() }
            // Transfers known only by their category get their other side.
            model.repairTransfers()
            // S-076: sync first (waiting at most 3 s), so auto-post sees what other devices posted.
            model.openSettingsAction = openSettings
            await model.startSyncing()
            // S-033: auto-post scheduled transactions that are due.
            model.autoPostScheduled()
            SelfTest.runIfRequested(model: model)
            Snapshot.runIfRequested(model: model, openSettings: openSettings)
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.sidebar ?? .page(.accounts) {
        case .page(.accounts):
            AccountsPage()
        case .page(.categories):
            CategoriesPage()
        case .page(.payees):
            PayeesPage()
        case .page(.scheduled):
            ScheduledPage()
        case .page(.budget):
            BudgetPage()
        case .page(.reports):
            ReportsPage()
        case .page(let page):
            ContentUnavailableView(page.title, systemImage: page.symbol)
                .navigationTitle(page.title)
        case .account(let uuid):
            RegisterPage(uuid: uuid)
        }
    }
}

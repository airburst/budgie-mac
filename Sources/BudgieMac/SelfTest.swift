import AppKit
import SwiftData
import BudgieMacKit

/// Self-test for agents: runs the app's real functions on a test store,
/// prints PASS or FAIL per check, and quits with exit code 0 or 1.
///   APP_STORE=/tmp/BudgieMac-self.store ~/Applications/BudgieMac.app/Contents/MacOS/BudgieMac --selftest
/// (tools/selftest.sh does this.) Add a check for every story with logic.
@MainActor
enum SelfTest {
    static var requested: Bool { CommandLine.arguments.contains("--selftest") }
    /// Read by AppDelegate.applicationWillTerminate.
    static var exitCode: Int32 = 0
    private static var failures = 0
    private static var count = 0

    static func runIfRequested(model: AppModel) {
        guard requested else { return }
        // Print each line at once, so a crash keeps the lines before it.
        setvbuf(stdout, nil, _IOLBF, 0)
        guard Store.isOverridden else {
            print("SELFTEST refused: set APP_STORE to a file in /tmp")
            finish(code: 1)
            return
        }
        Task {
            try? await Task.sleep(for: .seconds(0.5))
            let context = model.container.mainContext
            func accounts() -> [Account] { (try? context.fetch(FetchDescriptor<Account>())) ?? [] }

            let before = accounts().count
            var draft = AccountDraft(currency: "GBP")
            check("Add Account is disabled until Name is filled", !draft.canAdd())
            draft.name = "Self-test Account"
            check("Add Account is enabled once Name is filled", draft.canAdd())
            let undo = UndoManager()
            model.add(draft, undoManager: undo)
            check("Add Account adds one account", accounts().count == before + 1)
            check("the new account is selected", accounts().contains { model.sidebar == .account($0.uuid) })

            check("Undo is named Undo Add Account", undo.undoActionName == "Add Account")
            undo.undo()
            check("undoing Add Account removes it", accounts().count == before)
            model.add(draft, undoManager: nil)

            if let account = accounts().first(where: { model.sidebar == .account($0.uuid) }) {
                // S-001: a transaction survives a reload of the store.
                let transaction = Transaction(account: account, payee: "Corner Grocer", amount: Decimal(string: "-70.20")!)
                context.insert(transaction)
                try? context.save()
                let reloaded = try? BudgieSchema.container(url: Store.url)
                let uuid = transaction.uuid
                let found = try? reloaded?.mainContext.fetch(FetchDescriptor<Transaction>(predicate: #Predicate { $0.uuid == uuid })).first
                check("a saved transaction is there after reloading the store",
                      found?.payee == "Corner Grocer" && found?.amount == Decimal(string: "-70.20")! && found?.account?.uuid == account.uuid)

                account.softDeleted = true
                try? context.save()
                let open = (try? context.fetch(Account.openAccounts)) ?? []
                check("deleting an account hides it from lists", !open.contains { $0.uuid == account.uuid })
            }
            // S-006: adding a transaction updates the balance at once and can be undone.
            let wallet = model.add(AccountDraft(currency: "GBP").named("Self-test Wallet"), undoManager: nil)
            // Accounts can be put in any order, which is remembered and can be undone.
            _ = model.add(AccountDraft(currency: "GBP").named("Self-test Alpha"), undoManager: nil)
            _ = model.add(AccountDraft(currency: "GBP").named("Self-test Zulu"), undoManager: nil)
            if let last = model.orderedAccounts.last, model.orderedAccounts.count > 1 {
                let undoMove = UndoManager()
                let before = model.orderedAccounts.map(\.uuid)
                model.setAccountOrder(AccountOrder.moving(model.orderedAccounts, from: [model.orderedAccounts.count - 1], to: 0), undoManager: undoMove)
                check("dragging the last account to the top puts it first", model.orderedAccounts.first === last)
                model.moveAccount(last, by: -1, undoManager: undoMove)
                check("Move Account Up does nothing at the top", model.orderedAccounts.first === last)
                check("Undo is named Undo Move Account", undoMove.undoActionName == "Move Account")
                undoMove.undo()
                check("undoing the move restores the order", model.orderedAccounts.map(\.uuid) == before)
            }
            var spend = TransactionDraft()
            spend.payee = "Self-test Café"
            spend.withdrawal = "3.40"
            let undoAdd = UndoManager()
            let added = try? model.addTransaction(spend, to: wallet, undoManager: undoAdd)
            check("Add Transaction updates the balance at once", wallet.balance == Decimal(string: "-3.40")!)
            check("the new transaction is selected", added.map { model.selectedTransactions == [$0.persistentModelID] } ?? false)
            check("Undo is named Undo Add Transaction", undoAdd.undoActionName == "Add Transaction")
            undoAdd.undo()
            check("undoing Add Transaction removes it", wallet.balance == 0)
            // S-007: changing the amount updates the running balance and the account totals.
            if let kept = try? model.addTransaction(spend, to: wallet, undoManager: nil) {
                var change = TransactionDraft(kept)
                change.withdrawal = "10"
                let undoEdit = UndoManager()
                try? model.edit(kept, with: change, undoManager: undoEdit)
                let rows = Register.rows(Register.fetch(wallet, in: context), openingBalance: wallet.openingBalance)
                check("editing the amount updates the running balance", rows.last?.balance == -10)
                check("editing the amount updates the account total", Money.totals([wallet]).first?.amount == -10)
                undoEdit.undo()
                check("Undo Edit Transaction puts the amount back", kept.amount == Decimal(string: "-3.40")!)
                // S-081: changing the category and amount teaches the payee's defaults, and Undo puts them back.
                let cafe = (try? context.fetch(FetchDescriptor<Payee>()))?.first { $0.name == "Self-test Café" }
                let treat = Category(name: "Self-test Treats")
                context.insert(treat)
                var recategorized = TransactionDraft(kept)
                recategorized.category = treat
                recategorized.withdrawal = "4.10"
                let undoDefaults = UndoManager()
                try? model.edit(kept, with: recategorized, undoManager: undoDefaults)
                check("saving a new category and amount makes them the payee's defaults",
                      cafe?.category === treat && cafe?.amount == Decimal(string: "-4.10")!)
                var next = TransactionDraft()
                if let cafe { next.fill(from: cafe, autofill: true, locale: Locale(identifier: "en_US_POSIX")) }
                check("the next transaction for the payee fills in the new ones", next.category === treat && next.withdrawal == "4.10")
                // Opening Edit Transaction loads the payee; that must not fill in the payee's defaults.
                var reopened = TransactionDraft(kept, locale: Locale(identifier: "en_US_POSIX"))
                reopened.withdrawal = "99.00"
                if let cafe { reopened.payeeChanged(in: [cafe], autofill: true, locale: Locale(identifier: "en_US_POSIX")) }
                check("editing a transaction keeps its amount, not the payee's default", reopened.withdrawal == "99.00")
                var adjustment = TransactionDraft()
                adjustment.deposit = "12.34"
                adjustment.keepsAmount = true
                if let cafe { adjustment.fill(from: cafe, autofill: true, locale: Locale(identifier: "en_US_POSIX")) }
                check("an Auto Balance adjustment keeps its amount when a payee is picked", adjustment.deposit == "12.34" && adjustment.withdrawal.isEmpty)
                undoDefaults.undo()
                check("Undo Edit Transaction puts the payee's defaults back", cafe?.category == nil && cafe?.amount == Decimal(string: "-3.40")!)
                context.delete(treat)
                context.delete(kept)
            }
            // S-008: deleting asks nothing and Undo restores it.
            if let doomed = try? model.addTransaction(spend, to: wallet, undoManager: nil) {
                let undoDelete = UndoManager()
                model.selectedTransactions = [doomed.persistentModelID]
                model.deleteSelectedTransactions(undoManager: undoDelete)
                check("deleting an unreconciled transaction asks nothing", wallet.balance == 0)
                check("Undo is named Undo Delete Transaction", undoDelete.undoActionName == "Delete Transaction")
                undoDelete.undo()
                check("Undo Delete Transaction restores it", wallet.balance == Decimal(string: "-3.40")!)
                for transaction in wallet.transactions { context.delete(transaction) }
                try? context.save()
            }
            // S-009: marking as cleared changes the cleared balance, and Undo puts it back.
            if let row = try? model.addTransaction(spend, to: wallet, undoManager: nil) {
                let undoClear = UndoManager()
                model.selectedTransactions = [row.persistentModelID]
                check("the menu offers Mark as Cleared for an uncleared row", model.clearingTitle == "Mark as Cleared")
                model.toggleCleared(model.selectedTransactionRows, undoManager: undoClear)
                check("Mark as Cleared changes the cleared balance", wallet.clearedBalance == Decimal(string: "-3.40")!)
                check("Undo is named Undo Mark as Cleared", undoClear.undoActionName == "Mark as Cleared")
                undoClear.undo()
                check("Undo Mark as Cleared puts it back", !row.cleared && wallet.clearedBalance == 0)
                model.selectedTransactions = []
                context.delete(row)
                try? context.save()
            }
            spend.withdrawal = ""
            check("an empty amount is refused", (try? model.addTransaction(spend, to: wallet, undoManager: nil)) == nil)

            // S-010: editing and closing an account, each undoable.
            var rename = AccountDraft(wallet)
            rename.name = "Self-test Purse"
            let undoAccount = UndoManager()
            model.save(rename, to: wallet, undoManager: undoAccount)
            check("Edit Account renames the account", wallet.name == "Self-test Purse")
            undoAccount.undo()
            check("Undo Edit Account puts the name back", wallet.name == "Self-test Wallet")
            model.setClosed(wallet, true, undoManager: undoAccount)
            let openNow = (try? context.fetch(Account.openAccounts)) ?? []
            check("a closed account leaves the sidebar", !openNow.contains { $0.uuid == wallet.uuid })
            undoAccount.undo()
            check("Undo Close Account reopens it", !wallet.softDeleted)

            // S-016 and S-017: add, refuse a duplicate, delete with Undo.
            let undoCategory = UndoManager()
            var newCategory = CategoryDraft()
            newCategory.name = "Self-test Hobbies"
            check("Add Category adds it", model.save(newCategory, editing: nil, undoManager: undoCategory))
            check("a duplicate sibling name is refused", !model.save(newCategory, editing: nil, undoManager: nil))
            if let hobbies = ((try? context.fetch(Category.visibleCategories)) ?? []).first(where: { $0.name == "Self-test Hobbies" }) {
                model.setDeleted(hobbies, undoManager: undoCategory)
                check("Delete Category hides it", hobbies.softDeleted)
                undoCategory.undo()
                check("Undo Delete Category brings it back", !hobbies.softDeleted)
            }

            // M3: reconcile the self-test wallet against a statement of -10.
            if let shop = try? model.addTransaction(spend.with(withdrawal: "10"), to: wallet, undoManager: nil) {
                model.startReconcile(wallet, date: Day.today, balance: -10)
                let reconcile = Reconcile(pendingOn: wallet)
                check("Next saves the pending statement", reconcile?.statementBalance == -10)
                check("the matching row starts ticked", model.reconcileTicked.contains(shop.persistentModelID) && model.reconcileAutoMatched)
                check("Finish is allowed when the difference is zero", reconcile?.isBalanced(ticked: model.reconcileTicked) == true)
                // S-024: a row added while reconciling arrives ticked; editing an amount moves the difference.
                if let extra = try? model.addTransaction(spend.with(withdrawal: "5"), to: wallet, undoManager: nil) {
                    check("a transaction added while reconciling arrives ticked", model.reconcileTicked.contains(extra.persistentModelID))
                    check("the new row unbalances the statement", reconcile?.difference(ticked: model.reconcileTicked) == 5)
                    var change = TransactionDraft(extra)
                    change.withdrawal = "2"
                    try? model.edit(extra, with: change, undoManager: nil)
                    check("editing an amount updates the difference", reconcile?.difference(ticked: model.reconcileTicked) == 2)
                    // S-023: an adjustment for the difference balances it.
                    var adjustment = TransactionDraft()
                    adjustment.payee = "Reconciliation adjustment"
                    adjustment.deposit = "2"
                    _ = try? model.addTransaction(adjustment, to: wallet, undoManager: nil)
                    check("an adjustment for the difference balances it", reconcile?.difference(ticked: model.reconcileTicked) == 0)
                }
                if let reconcile { model.finishReconcile(reconcile, undoManager: nil) }
                check("Finish reconciles and clears the pending statement", wallet.pendingReconcileDate == nil && wallet.lastReconciled != nil)
            }

            // S-014: a transaction filed under "Transfer > <account name>" lands in both registers.
            let pot = Account(name: "Self-test Pot")
            let transferParent = Category(name: "Self-test Transfer", kind: .transfer)
            let toPot = Category(name: "Self-test Pot", kind: .transfer, parent: transferParent)
            context.insert(pot)
            context.insert(transferParent)
            context.insert(toPot)
            var move = spend.with(withdrawal: "40")
            move.category = toPot
            let undoMove = UndoManager()
            if let sent = try? model.addTransaction(move, to: wallet, undoManager: undoMove) {
                let arrived = Transfers.partner(of: sent, in: context)
                check("a transfer category adds the other half to the named account",
                      arrived?.account === pot && arrived?.amount == 40 && pot.balance == 40)
                undoMove.undo()
                check("Undo Add Transaction takes both halves away", pot.transactions.isEmpty)
            }
            var standing = ScheduleDraft(account: wallet)
            standing.payee = "Self-test Standing Order"
            standing.withdrawal = "40"
            standing.category = toPot
            standing.nextDue = Day.parse("2030-01-20")!
            standing.recurrence.frequency = .monthly
            standing.recurrence.monthDays = [20]
            model.save(standing, editing: nil, undoManager: nil)
            let potRows = Forecast.rows(for: pot, schedules: (try? context.fetch(FetchDescriptor<ScheduledTransaction>())) ?? [],
                                        through: Day.parse("2030-01-31")!)
            check("a schedule with a transfer category shows as a deposit in the other account's forecast",
                  potRows.count == 1 && potRows.first?.amount == 40, "\(potRows.map { "\(Day.string($0.date)) \($0.amount)" })")

            // M4: add a schedule, record it, skip it, pause it.
            var scheduleDraft = ScheduleDraft(account: wallet)
            scheduleDraft.payee = "Self-test Subscription"
            scheduleDraft.withdrawal = "9.99"
            scheduleDraft.nextDue = Day.parse("2030-01-15")!
            scheduleDraft.recurrence.frequency = .monthly
            scheduleDraft.recurrence.monthDays = [15]
            model.save(scheduleDraft, editing: nil, undoManager: nil)
            let schedules = (try? context.fetch(FetchDescriptor<ScheduledTransaction>())) ?? []
            if let subscription = schedules.first(where: { $0.payee == "Self-test Subscription" }) {
                check("a new schedule shows its frequency", subscription.frequencyLabel == "Monthly")
                let before = wallet.transactions.count
                try? model.record(subscription, as: Scheduling.draft(for: subscription))
                check("Record posts to the register and moves the due date on",
                      wallet.transactions.count == before + 1 && subscription.nextDueDate.map(Day.string) == "2030-02-15")
                Scheduling.skip(subscription, in: context)
                check("Skip moves the due date on without recording", wallet.transactions.count == before + 1
                      && subscription.nextDueDate.map(Day.string) == "2030-03-15")
                // Recording into an account being reconciled joins the list and re-matches.
                model.startReconcile(wallet, date: Day.today, balance: Reconcile(account: wallet, statementDate: Day.today, statementBalance: 0).openingBalance - 9.99)
                model.reconcileTicked = []
                model.reconcileAutoMatched = false
                try? model.record(subscription, as: Scheduling.draft(for: subscription, on: Day.today))
                let recorded = wallet.transactions.first { $0.payee == "Self-test Subscription" && $0.date == Day.today }
                check("a recorded schedule joins a reconcile under way and is matched",
                      recorded.map { Reconcile(pendingOn: wallet)?.eligible.contains($0) == true && model.reconcileTicked.contains($0.persistentModelID) } == true
                      && model.reconcileAutoMatched)
                model.stopReconcile(wallet)
                model.setActive(subscription, false, undoManager: nil)
                check("a paused schedule is left out of the 7-day summary",
                      Scheduling.dueSoon([subscription], today: Day.parse("2030-03-12")!).count == 0)
                context.delete(subscription)
                try? context.save()
            }

            // M5: assigning and moving money keep Available to Budget honest, with Undo.
            let month = "2031-01"
            let first = Envelope(name: "Self-test A"), second = Envelope(name: "Self-test B")
            context.insert(first)
            context.insert(second)
            try? context.save()
            let startATB = Budget.summary(for: month, in: context).availableToBudget
            let undoBudget = UndoManager()
            model.assign(100, to: first, in: month, undoManager: undoBudget)
            let assigned = Budget.summary(for: month, in: context)
            check("assigning lowers Available to Budget and fills the envelope",
                  assigned.availableToBudget == startATB - 100 && assigned.lines.first { $0.envelope === first }?.available == 100)
            model.moveMoney(30, from: first, to: second, in: month, notes: "", undoManager: nil)
            let moved = Budget.summary(for: month, in: context)
            check("moving money changes both envelopes but not Available to Budget",
                  moved.availableToBudget == assigned.availableToBudget
                  && moved.lines.first { $0.envelope === second }?.available == 30)
            undoBudget.undo()
            check("Undo Assign puts the amount back", Budget.assigned(to: first, in: month) == 0)
            Envelopes.delete(first, context: context)
            Envelopes.delete(second, context: context)
            try? context.save()

            // S-051: search narrows the register; clearing it shows everything again.
            let walletRows = Register.rows(Register.fetch(wallet, in: context), openingBalance: wallet.openingBalance)
            check("search narrows the register", !walletRows.isEmpty
                  && walletRows.filter { Register.matches($0.transaction, "no such payee") }.isEmpty
                  && walletRows.contains { Register.matches($0.transaction, $0.transaction.payee) })
            check("an empty search shows every row", walletRows.filter { Register.matches($0.transaction, "") }.count == walletRows.count)

            // S-055: a QIF row that's already there is a duplicate; the new one imports.
            if let qif = try? Qif.parse("!Type:Bank\nD01/02/2031\nPSelf-test QIF\nT-12.34\n^") {
                let before = wallet.transactions.count
                model.importQif(Qif.match(qif.rows, existing: wallet.transactions, lastReconciled: nil), into: wallet, undoManager: nil)
                check("QIF rows import into the account", wallet.transactions.count == before + 1)
                let again = Qif.match(qif.rows, existing: wallet.transactions, lastReconciled: nil)
                check("importing the same QIF again flags it as a duplicate", again.first?.status == .duplicate)
                // S-060: and says which transaction it matched.
                let added = wallet.transactions.first { $0.payee == "Self-test QIF" }
                check("a duplicate names the transaction it matched", added != nil && again.first?.matched?.uuid == added?.uuid)
                check("an imported transaction keeps its bank text", added?.bankText == "Self-test QIF")
            }

            // S-061: an import learns from the transactions you entered, and the next one fills in.
            if let category = try? context.fetch(FetchDescriptor<Category>()).first(where: { !$0.softDeleted && $0.kind == .expense }) {
                let typed = Transaction(account: wallet, date: Day.parse("2031-03-01")!, payee: "Self-test Cafe", amount: Decimal(string: "-4.20")!, category: category)
                context.insert(typed)
                let first = (try? Qif.parse("!Type:Bank\nD02/03/2031\nPSUMUP *SELFTEST CAF\nT-4.20\n^"))?.rows ?? []
                model.importQif(Qif.match(first, existing: wallet.transactions, lastReconciled: nil), into: wallet, undoManager: nil)
                check("a duplicate teaches its bank text", typed.bankText == "SUMUP *SELFTEST CAF")
                let next = ImportRuleBook(context: context).suggestion(for: "SumUp  *SELFTEST CAF", amount: Decimal(string: "-3.80")!)
                check("the next import fills in the payee and category it learned", next?.payee == "Self-test Cafe" && next?.category === category && next?.source == .rule)
                model.importQif(Qif.match(first, existing: wallet.transactions, lastReconciled: nil), into: wallet, undoManager: nil)
                let rules = (try? context.fetch(FetchDescriptor<ImportRule>()))?.filter { $0.payee == "Self-test Cafe" } ?? []
                check("importing the same file again learns nothing new", rules.count == 1 && rules.first?.count == 1)

                // S-062: a new row imports with the payee and category the sheet shows, adding no payee.
                let later = (try? Qif.parse("!Type:Bank\nD01/04/2031\nPSUMUP *SELFTEST CAF\nT-3.80\n^"))?.rows ?? []
                let matches = Qif.match(later, existing: wallet.transactions, lastReconciled: nil)
                let choices = model.qifChoices(for: matches, in: wallet)
                check("the review sheet fills a new row from what it learned", choices[0]?.payee == "Self-test Cafe" && choices[0]?.category === category)
                model.importQif(matches, choices: choices, into: wallet, undoManager: nil)
                let imported = wallet.transactions.first { $0.bankText == "SUMUP *SELFTEST CAF" && $0.amount == Decimal(string: "-3.80")! }
                check("the row imports with the payee and category shown", imported?.payee == "Self-test Cafe" && imported?.category === category)
                let payees = (try? context.fetch(FetchDescriptor<Payee>())) ?? []
                check("no payee is added for bank text that matched a payee", !payees.contains { $0.name.uppercased().contains("SELFTEST CAF") })

                // S-063: recategorising an imported transaction changes what the next import suggests; Undo changes it back.
                if let imported, let other = try? context.fetch(FetchDescriptor<Category>()).first(where: { !$0.softDeleted && $0.kind == .expense && $0 !== category }) {
                    var draft = TransactionDraft(imported, locale: Locale(identifier: "en_US_POSIX"))
                    draft.category = other
                    let undoEdit = UndoManager()
                    undoEdit.groupsByEvent = false
                    undoEdit.beginUndoGrouping()
                    try? model.edit(imported, with: draft, undoManager: undoEdit)
                    undoEdit.endUndoGrouping()
                    let afterEdit = ImportRuleBook(context: context).suggestion(for: "SUMUP *SELFTEST CAF", amount: -2)
                    check("recategorising an imported transaction changes the next suggestion", afterEdit?.category === other)
                    undoEdit.undo()
                    let afterUndo = ImportRuleBook(context: context).suggestion(for: "SUMUP *SELFTEST CAF", amount: -2)
                    check("Undo Edit Transaction puts the suggestion back", afterUndo?.category === category && imported.category === category)
                }

                // S-064: deleting a rule in Settings stops it filling the next import; Undo brings it back.
                let undoDelete = UndoManager()
                undoDelete.groupsByEvent = false
                let cafeRules = (try? context.fetch(FetchDescriptor<ImportRule>()))?.filter { $0.bankText == "SELFTEST CAF" } ?? []
                undoDelete.beginUndoGrouping()
                for rule in cafeRules { model.deleteImportRule(rule, undoManager: undoDelete) }
                undoDelete.endUndoGrouping()
                let afterDelete = ImportRuleBook(context: context).suggestion(for: "SUMUP *SELFTEST CAF", amount: -2)
                check("a deleted rule no longer fills the next import", afterDelete?.source != .rule && afterDelete?.source != .ruleForAmount)
                check("Undo is named Undo Delete Rule", undoDelete.undoActionName == "Delete Rule")
                undoDelete.undo()
                let restored = ImportRuleBook(context: context).suggestion(for: "SUMUP *SELFTEST CAF", amount: -2)
                check("Undo Delete Rule brings the rule back", restored?.source == .rule && restored?.category === category)
            }

            // S-005: a register of 2,000 transactions opens in under 300 ms.
            let big = Account(name: "Self-test Big Register")
            context.insert(big)
            let start = Day.parse("2020-01-01")!
            for index in 0..<2_000 {
                context.insert(Transaction(account: big, date: start.addingTimeInterval(Double(index) * 86_400),
                                           payee: "Payee \(index % 40)", amount: Decimal(index % 7) - 3))
            }
            try? context.save()
            let clock = ContinuousClock()
            var rows: [RegisterRow] = []
            let elapsed = clock.measure {
                rows = Register.rows(Register.fetch(big, in: context), openingBalance: big.openingBalance)
            }
            check("a 2,000-transaction register loads in under 300 ms", rows.count == 2_000 && elapsed < .milliseconds(300),
                  "\(rows.count) rows in \(elapsed)")
            check("the register's last running balance is the account balance", rows.last?.balance == big.balance)

            check("account names are cleaned", AccountName.clean("  Joint   Account ") == "Joint Account")

            // S-052: preferences persist and apply at once.
            model.preferences.appearance = .dark
            model.applyAppearance()
            check("Dark appearance applies at once", NSApp.appearance?.name == .darkAqua)
            model.preferences.appearance = .system
            model.applyAppearance()
            check("System appearance follows the Mac", NSApp.appearance == nil)
            model.preferences.startupPage = "budget"
            model.openStartPage()
            check("the start page opens", model.sidebar == .page(.budget))
            model.preferences.startupPage = nil

            // S-050: an account shortcut that clashes with a menu shortcut is refused.
            check("⌘N can't open an account", Shortcuts.problem(with: KeyShortcut("n", .command, "x")) != nil)
            model.setShortcut(AccountShortcut(key: "9", ctrl: true, accountUUID: wallet.uuid), for: wallet.uuid)
            check("an account shortcut is saved", model.preferences.accountShortcuts.contains { $0.accountUUID == wallet.uuid })
            model.setShortcut(nil, for: wallet.uuid)

            // S-054: restore replaces the data with a backup, without a relaunch.
            let folder = URL(fileURLWithPath: "/tmp/BudgieMac-selftest-backups", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            // S-065: what imports learned, as rule and bank text lines, before the backup.
            func learning() -> [String] {
                let rules = ((try? context.fetch(FetchDescriptor<ImportRule>())) ?? []).map { "\($0.bankText) \($0.payee) \($0.category?.uuid.uuidString ?? "-") \($0.count)" }
                let texts = ((try? context.fetch(FetchDescriptor<Transaction>())) ?? []).compactMap { transaction in
                    transaction.bankText.map { "\(transaction.uuid) \($0)" }
                }
                return (rules + texts).sorted()
            }
            let learnedBefore = learning()
            if let backup = try? Backups.write(BudgieExport.data(from: context), to: folder) {
                let count = (try? context.fetchCount(FetchDescriptor<Transaction>())) ?? 0
                _ = try? model.addTransaction(spend.with(withdrawal: "1"), to: wallet, undoManager: nil)
                let restored = try? model.restoreNow(backup)
                check("restoring a backup brings the data back", restored != nil
                      && ((try? context.fetchCount(FetchDescriptor<Transaction>())) ?? 0) == count)
                check("backups are listed newest first", Backups.list(folder).first?.url.lastPathComponent == backup.lastPathComponent)
                check("restoring a backup keeps import rules and bank text", !learnedBefore.isEmpty && learning() == learnedBefore)
            }

            // S-067: a store from 1.2.4 opens, and nothing is marked for sync until sync is on.
            if let old = ProcessInfo.processInfo.environment["APP_OLD_STORE"], old.hasPrefix("/tmp/"),
               let oldContainer = try? BudgieSchema.container(url: URL(fileURLWithPath: old)) {
                let oldContext = oldContainer.mainContext
                check("a store from 1.2.4 opens with all its rows",
                      (try? oldContext.fetchCount(FetchDescriptor<Account>())) == 3
                      && (try? oldContext.fetchCount(FetchDescriptor<Transaction>())) == 4
                      && (try? oldContext.fetchCount(FetchDescriptor<BudgetTransfer>())) == 1)
                check("nothing in a 1.2.4 store is marked for sync",
                      (try? oldContext.fetchCount(FetchDescriptor<Transaction>(predicate: #Predicate { $0.syncDirty }))) == 0
                      && (try? oldContext.fetchCount(FetchDescriptor<SyncState>())) == 0)
            } else {
                check("a store from 1.2.4 opens", false, "set APP_OLD_STORE to a copy in /tmp (tools/selftest.sh does)")
            }
            check("nothing is marked for sync while sync is off",
                  (try? context.fetchCount(FetchDescriptor<Transaction>(predicate: #Predicate { $0.syncDirty }))) == 0
                  && (try? context.fetchCount(FetchDescriptor<Account>(predicate: #Predicate { $0.syncDirty }))) == 0
                  && (try? context.fetchCount(FetchDescriptor<SyncDeletedRow>())) == 0)
            // The app's autosave runs the save hook: an edit left unsaved is marked once autosave saves it.
            let syncState = SyncState()
            syncState.enabled = true
            context.insert(syncState)
            try? context.save()
            // A payee: Restore above replaced every row, so `wallet` is gone.
            let autosaved = Payee(name: "Self-test Autosave")
            context.insert(autosaved)
            // Autosave took about 14 s here; allow a minute.
            for _ in 0..<240 where context.hasChanges { try? await Task.sleep(for: .seconds(0.25)) }
            let autosavedUUID = autosaved.uuid
            let storeContext = ModelContext(model.container)
            let stored = ((try? storeContext.fetch(FetchDescriptor<Payee>())) ?? []).first { $0.uuid == autosavedUUID }
            check("autosave marks an unsaved edit for sync", stored?.syncDirty == true && stored?.syncUnsealed == true,
                  context.hasChanges ? "autosave didn't save in a minute" : stored == nil ? "not in the store" : "saved but not marked")
            // S-069: the row in the server's format reads back the same, and seals to a valid clock.
            let sentPayload = SyncCodec.payload(of: autosaved)
            let readBack = sentPayload.flatMap { try? SyncCodec.fields(table: "payees", publicId: "?", data: $0.jsonData) }
            check("a row in the server's format reads back unchanged", readBack != nil && readBack == sentPayload && readBack?.publicId == autosavedUUID)
            check("an import rule never has a payload", SyncCodec.payload(of: ImportRule(bankText: "X", isDeposit: false, payee: "X", category: nil)) == nil)
            let sealed = HLC.seal(current: autosaved.syncHLC, deviceID: "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47", editMs: HLC.milliseconds(.now))
            check("a changed row seals to a valid clock", sealed.map { HLC($0.text) == $0 } == true)
            context.delete(autosaved)
            try? context.save()
            check("deleting a row with sync on keeps its delete to send",
                  ((try? context.fetch(FetchDescriptor<SyncDeletedRow>())) ?? []).contains { $0.uuid == autosavedUUID && $0.tableName == "payees" })
            // S-071: one sync round against a scripted server: local changes go, a pulled row arrives clean.
            syncState.deviceID = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
            syncState.cursor = "0"
            let toSend = Payee(name: "Self-test Sync")
            context.insert(toSend)
            try? context.save()
            let pulledID = UUID()
            let pulledText = pulledID.uuidString.lowercased()
            let pulledFields = try? SyncCodec.fields(table: "payees", publicId: pulledText, [
                "publicId": pulledText, "createdAt": "2026-11-22 10:00:00", "updatedAt": "2026-11-22 10:00:00",
                "deletedAt": NSNull(), "name": "Self-test Pulled", "categoryPublicId": NSNull(), "amount": NSNull(),
            ])
            let other = HLC(wall: 1_795_342_800_000, counter: 0, deviceID: "9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50")
            let pulled = other.flatMap { hlc in pulledFields.map { SyncEnvelope(hlc: hlc, payload: $0) } }
            var pushed: [SyncEnvelope] = []
            let engine = SyncEngine(context: context, tracker: model.syncTracker, transport: { _, push in
                pushed += push
                return SyncResponse(formatVersion: SyncContract.formatVersion, cursor: "1:1", more: false, pull: pulled.map { [$0] } ?? [], rejected: [])
            })
            let synced = (try? await engine.sync()) != nil
            check("a sync sends the changes made here, deletes included",
                  synced && Set(pushed.map(\.publicId)) == [toSend.uuid, autosavedUUID] && pushed.first { $0.publicId == autosavedUUID }?.deleted == true)
            let pulledRow = ((try? context.fetch(FetchDescriptor<Payee>())) ?? []).first { $0.uuid == pulledID }
            try? context.save()
            check("a sync brings in other devices' rows, clean and not sent back", pulledRow != nil && pulledRow?.syncDirty == false
                  && (try? context.fetchCount(FetchDescriptor<Payee>(predicate: #Predicate { $0.syncDirty }))) == 0
                  && (try? context.fetchCount(FetchDescriptor<SyncDeletedRow>(predicate: #Predicate { $0.syncDirty }))) == 0)
            check("a sync stores the server's cursor", SyncState.current(in: context)?.cursor == "1:1" && SyncState.current(in: context)?.lastSyncedAt != nil)
            context.delete(toSend)
            if let pulledRow { context.delete(pulledRow) }
            try? context.save()
            // S-072: two stores in /tmp auto-post the same scheduled transaction offline; after syncing, one transaction.
            let autoPostServer = SelfTestSyncServer()
            var autoPostStores: [(container: ModelContainer, tracker: SyncTracker, engine: SyncEngine)] = []
            for (index, device) in ["3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47", "9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50"].enumerated() {
                let url = URL(fileURLWithPath: "/tmp/BudgieMac-self-sync-\(index).store")
                for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
                guard let container = try? BudgieSchema.container(url: url) else { continue }
                let tracker = SyncTracker(context: container.mainContext)
                let state = SyncState()
                state.enabled = true
                state.deviceID = device
                state.cursor = "0"
                container.mainContext.insert(state)
                try? container.mainContext.save()
                autoPostStores.append((container, tracker, SyncEngine(context: container.mainContext, tracker: tracker, transport: autoPostServer.transport(device))))
            }
            let gymDue = Day.parse("2026-11-20")!
            var gymID: UUID?
            if autoPostStores.count == 2 {
                let first = autoPostStores[0].container.mainContext
                let gymAccount = Account(name: "Self-test Current")
                let gym = ScheduledTransaction(account: gymAccount, payee: "Self-test Gym", amount: -30, rrule: "FREQ=MONTHLY")
                gym.nextDueDate = gymDue
                gym.autoPost = true
                first.insert(gymAccount); first.insert(gym)
                try? first.save()
                gymID = AutoPostID.id(for: gym, due: gymDue, leg: .account)
                _ = try? await autoPostStores[0].engine.sync()
                _ = try? await autoPostStores[1].engine.sync()
                for store in autoPostStores {
                    Scheduling.autoPost(today: gymDue, in: store.container.mainContext)
                    try? store.container.mainContext.save()
                }
                for index in [0, 1, 0] { _ = try? await autoPostStores[index].engine.sync() }
            }
            let postedIDs = autoPostStores.map { store in
                ((try? ModelContext(store.container).fetch(FetchDescriptor<Transaction>())) ?? []).map(\.uuid)
            }
            check("the same auto-posted transaction from two Macs is one transaction after syncing",
                  gymID != nil && postedIDs.count == 2 && postedIDs.allSatisfy { $0 == [gymID!] } && autoPostServer.count("transactions") == 1,
                  "\(postedIDs.map(\.count)) transactions, \(autoPostServer.count("transactions")) on the server")
            autoPostStores.removeAll()
            for index in 0..<2 {
                for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: "/tmp/BudgieMac-self-sync-\(index).store" + suffix) }
            }
            // S-070: the app keeps a device token in the Keychain (a test service, never the real token).
            let keychain = SyncKeychain(service: "net.fairhursts.budgiemac.sync.selftest")
            try? keychain.save(DeviceToken("self-test-token"))
            check("the device token is kept in the Keychain", (try? keychain.load()) == DeviceToken("self-test-token"))
            try? keychain.delete()
            check("signing out removes the device token", (try? keychain.load()) == .some(nil))
            check("the sync state has no token", !Schema([SyncState.self]).entities.flatMap(\.attributes).contains { $0.name.lowercased().contains("token") })
            context.delete(syncState)
            for record in (try? context.fetch(FetchDescriptor<SyncDeletedRow>())) ?? [] { context.delete(record) }
            try? context.save()

            // S-073: connecting needs consent first, and a wrong code changes nothing.
            var enrolCalls = 0
            @MainActor func refused() async -> SyncSetupError? {
                do {
                    _ = try await SyncSetup.connect(code: "WXYZ-1234", deviceName: "Self-test Mac", serverAddress: "https://sync.example.com",
                                                    in: context, tracker: model.syncTracker, keychain: model.syncKeychain) { _, _ throws(SyncServerError) in
                        enrolCalls += 1
                        throw SyncServerError.server(status: 400, code: "bad_code", retryAfter: nil)
                    }
                    return nil
                } catch {
                    return error
                }
            }
            check("connecting before agreeing is refused, with nothing sent", (await refused()) == .consentRequired && enrolCalls == 0)
            try? SyncSetup.recordConsent(in: context, appVersion: AppModel.appVersion)
            check("agreeing records the time and app version, and sync stays off",
                  SyncState.current(in: context).map { $0.consentAt != nil && $0.consentAppVersion == AppModel.appVersion && !$0.enabled } == true)
            let badCode = await refused()
            check("a wrong code says so and changes nothing", badCode == .server(.server(status: 400, code: "bad_code", retryAfter: nil))
                  && enrolCalls == 1 && SyncState.current(in: context)?.deviceID == nil && (try? model.syncKeychain.load()) == .some(nil)
                  && SyncSetup.message(for: badCode!).contains("Nothing has been changed"))
            if let setupState = SyncState.current(in: context) { context.delete(setupState) }
            try? context.save()

            // S-074: Start on a store in /tmp uploads every live row, and only the deleted rows they refer to.
            let startPath = "/tmp/BudgieMac-self-start.store"
            for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: startPath + suffix) }
            if let startContainer = try? BudgieSchema.container(url: URL(fileURLWithPath: startPath)) {
                let startContext = startContainer.mainContext
                let startTracker = SyncTracker(context: startContext)
                let startServer = SelfTestSyncServer()
                let startDevice = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
                let current = Account(name: "Self-test Current"), closed = Account(name: "Self-test Closed")
                let old = BudgieMacKit.Category(name: "Self-test Old"), unused = BudgieMacKit.Category(name: "Self-test Unused")
                for model in [current, closed, old, unused] as [any PersistentModel] { startContext.insert(model) }
                startContext.insert(Transaction(account: current, payee: "Self-test Coop", amount: -5, category: old))
                try? startContext.save()
                for row in [old, unused] { row.softDeleted = true }
                closed.softDeleted = true
                let startState = SyncState()
                startState.consentAt = .now
                startState.enabled = true
                startState.deviceID = startDevice
                startContext.insert(startState)
                try? startContext.save()
                let startEngine = SyncEngine(context: startContext, tracker: startTracker, transport: startServer.transport(startDevice))
                var progressSeen = false
                startEngine.onProgress = { progress in progressSeen = progressSeen || progress.toSend == 3 }
                let started = (try? await SyncStart.start(in: startContext, tracker: startTracker, engine: startEngine,
                                                          transport: startServer.transport(startDevice), hasData: nil)) != nil
                check("Start uploads every live row, and only the deleted rows they refer to",
                      started && progressSeen && startServer.count("accounts") == 1 && startServer.count("transactions") == 1
                      && startServer.count("categories") == 1 && closed.syncHLC == nil && unused.syncHLC == nil,
                      "\(startServer.count("accounts")) accounts, \(startServer.count("categories")) categories")
                let again = (try? await SyncStart.start(in: startContext, tracker: startTracker, engine: startEngine,
                                                        transport: startServer.transport(startDevice), hasData: false)) == nil
                check("Start runs once", again && startServer.count("accounts") == 1)
                // S-076: Sync Now with a change waiting sends it, and the status becomes Up to date.
                let controller = SyncController(context: startContext, tracker: startTracker) { startEngine }
                startContext.insert(Payee(name: "Self-test Coop"))
                try? startContext.save()
                let waiting = controller.status
                let synced = await controller.syncNow()
                check("Sync Now sends a change waiting, and the status becomes Up to date",
                      waiting.state == .pending && waiting.pendingCount == 1 && synced.state == .synced && synced.pendingCount == 0
                      && startServer.count("payees") == 1 && synced.indicator?.label == "Synced",
                      "\(waiting.state) \(waiting.pendingCount), then \(synced.state)")
                // S-078: Stop Syncing sends nothing but still records changes; turning it back on sends them.
                try? SyncStop.setStopped(true, in: startContext, tracker: startTracker)
                startContext.insert(Payee(name: "Self-test Tesco"))
                try? startContext.save()
                let paused = await controller.syncNow()
                let payeesWhileStopped = startServer.count("payees")
                try? SyncStop.setStopped(false, in: startContext, tracker: startTracker)
                let resumed = await controller.syncNow()
                check("Stop Syncing sends nothing; Turn Sync Back On sends what changed meanwhile",
                      paused.state == .stopped && paused.pendingCount == 1 && payeesWhileStopped == 1
                      && resumed.state == .synced && startServer.count("payees") == 2,
                      "\(paused.state) \(paused.pendingCount), \(payeesWhileStopped), then \(resumed.state)")
                // S-079: restore a backup while synced; the store that Joins below must match it.
                let backupPackage = try? BudgieImport.read(BudgieExport.data(from: startContext))
                startContext.insert(Payee(name: "Self-test Aldi"))
                try? startContext.save()
                _ = await controller.syncNow()
                var restoredSynced = false
                if let backupPackage, (try? SyncRestore.check(backupPackage)) != nil,
                   (try? BudgieImport.replaceAll(in: startContext, with: backupPackage)) != nil {
                    restoredSynced = await controller.syncNow().state == .synced
                }
                func payeeNames(_ context: ModelContext) -> [String] {
                    ((try? context.fetch(FetchDescriptor<Payee>())) ?? []).map(\.name).sorted()
                }
                let restoredPayees = payeeNames(startContext)
                check("restoring a backup while synced sends it as changes",
                      restoredSynced && !restoredPayees.contains("Self-test Aldi") && restoredPayees.count == 2
                      && startServer.liveCount("payees") == 2, "\(restoredPayees), \(startServer.liveCount("payees")) live on the server")
                // S-075: a second store in /tmp with its own budget joins that cloud.
                let joinPath = "/tmp/BudgieMac-self-join.store"
                for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: joinPath + suffix) }
                if let joinContainer = try? BudgieSchema.container(url: URL(fileURLWithPath: joinPath)) {
                    let joinContext = joinContainer.mainContext
                    let joinTracker = SyncTracker(context: joinContext)
                    let joinDevice = "9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50"
                    let mine = Account(name: "Self-test Mine")
                    joinContext.insert(mine)
                    joinContext.insert(Transaction(account: mine, payee: "Self-test Tesco", amount: -9))
                    let joinState = SyncState()
                    joinState.consentAt = .now
                    joinState.enabled = true
                    joinState.deviceID = joinDevice
                    joinContext.insert(joinState)
                    try? joinContext.save()
                    let joinEngine = SyncEngine(context: joinContext, tracker: joinTracker, transport: startServer.transport(joinDevice))
                    let joined = (try? await joinEngine.join()) != nil
                    _ = try? await joinEngine.sync()
                    // Visible accounts: the restore above also sent the backup's closed (soft-deleted) one.
                    let names = ((try? joinContext.fetch(FetchDescriptor<Account>())) ?? []).filter { !$0.softDeleted }.map(\.name)
                    check("Join replaces this Mac's budget with the cloud's, and sends none of the old one",
                          joined && names == ["Self-test Current"] && startServer.liveCount("accounts") == 1 && startServer.count("transactions") == 1,
                          "\(names)")
                    check("a store that Joins after a restore matches it", payeeNames(joinContext) == restoredPayees, "\(payeeNames(joinContext))")
                    // S-077: removing another device asks first and revokes only it; removing this Mac signs it out.
                    try? model.syncKeychain.save(DeviceToken("self-test-token"))
                    var revoked: [String] = []
                    let phone = SyncDeviceList.Device(id: startDevice, name: "Self-test Phone", createdAt: .now, lastSeenAt: nil, current: false)
                    let window = NSApp.mainAppWindow
                    model.confirmRemoveDevice(phone, in: window)
                    try? await Task.sleep(for: .seconds(0.5))
                    let asked = window?.attachedSheet != nil
                    if let window, let sheet = window.attachedSheet { window.endSheet(sheet) }
                    check("removing a device asks first", asked && revoked.isEmpty)
                    let other = try? await SyncDevices.remove(startDevice, in: joinContext, tracker: joinTracker,
                                                              keychain: model.syncKeychain) { id throws(SyncServerError) in revoked.append(id) }
                    check("removing another device revokes only it", other == false && revoked == [startDevice]
                          && SyncState.current(in: joinContext)?.deviceID == joinDevice)
                    let me = try? await SyncDevices.remove(joinDevice, in: joinContext, tracker: joinTracker,
                                                           keychain: model.syncKeychain) { id throws(SyncServerError) in revoked.append(id) }
                    let after = SyncState.current(in: joinContext)
                    check("removing this Mac signs it out and keeps its budget",
                          me == true && revoked.last == joinDevice && after?.deviceID == nil && after?.enabled == false
                          && (try? model.syncKeychain.load()) == .some(nil)
                          && ((try? joinContext.fetch(FetchDescriptor<Account>())) ?? []).filter { !$0.softDeleted }.count == 1)
                }
                for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: joinPath + suffix) }
            }
            for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: startPath + suffix) }

            // S-049: the menu bar has every shortcut, and items that can't apply are off.
            model.sidebar = .page(.accounts)
            model.selectedTransactions = []
            try? await Task.sleep(for: .seconds(0.5))
            func items(_ menu: NSMenu?) -> [NSMenuItem] {
                (menu?.items ?? []).flatMap { [$0] + items($0.submenu) }
            }
            let menuItems = items(NSApp.mainMenu)
            func item(_ title: String) -> NSMenuItem? { menuItems.first { $0.title == title } }
            for shortcut in Shortcuts.builtIn where !["Undo", "Redo", "Close Window", "Quit", "Hide", "Minimize", "Settings…", "Previous Month", "Next Month"].contains(shortcut.title) {
                let title = shortcut.title == "Find" ? "Find in Register" : shortcut.title
                let found = item(title)
                // AppKit stores arrow keys as function-key characters.
                let key = ["↑": "\u{F700}", "↓": "\u{F701}"][shortcut.key] ?? shortcut.key
                check("menu has \(title) \(shortcut.symbols)", found?.keyEquivalent.lowercased() == key,
                      "found \(found.map { "'\($0.keyEquivalent)'" } ?? "nothing")")
            }
            for title in ["New Transaction", "Reconcile…", "Forecast", "Edit Transaction…", "Delete Transaction", "Mark as Cleared"] {
                check("\(title) is off with no account open", item(title)?.isEnabled == false)
            }

            // S-058: Help > What's New opens a window with this version's notes, not the Markdown file.
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            let notes = AboutPanel.changelog.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map(Changelog.init)
            check("What's New has notes for \(version)", notes?.releases.first?.version == version && notes?.releases.first?.changes.isEmpty == false,
                  "first is \(notes?.releases.first?.version ?? "nothing")")
            item("What's New in BudgieMac").map { $0.menu?.performActionForItem(at: $0.menu!.index(of: $0)) }
            try? await Task.sleep(for: .seconds(1))
            let whatsNew = NSApp.windows.first { $0.isVisible && $0.title == "What's New in BudgieMac" }
            check("Help > What's New opens the What's New window", whatsNew != nil)
            whatsNew?.close()

            print(failures == 0 ? "SELFTEST PASS \(count) checks" : "SELFTEST FAIL \(failures) of \(count) checks")
            finish(code: failures == 0 ? 0 : 1)
        }
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        count += 1
        if !ok { failures += 1 }
        print(ok ? "PASS \(name)" : "FAIL \(name)\(detail.isEmpty ? "" : ": \(detail)")")
    }

    /// Quits through NSApp.terminate, never exit(), and closes sheets first:
    /// an open sheet refuses terminate, and the run would wait forever.
    static func finish(code: Int32) {
        exitCode = code
        for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
        NSApp.terminate(nil)
    }
}

/// S-072: a sync server in memory for the self-test: last write wins by clock,
/// and each device's pull is everything newer than its cursor written by others.
@MainActor
private final class SelfTestSyncServer {
    private var rows: [String: (envelope: SyncEnvelope, seq: Int, device: String)] = [:]
    private var seq = 0

    func transport(_ device: String) -> SyncTransport {
        { [self] cursor, push in
            seq += 1
            for envelope in push {
                let key = "\(envelope.tbl)/\(envelope.publicId)"
                if let stored = rows[key], !(stored.envelope.hlc < envelope.hlc) { continue }
                rows[key] = (envelope, seq, device)
            }
            let after = Int(cursor) ?? 0
            let pull = rows.values.filter { $0.seq > after && $0.device != device }.sorted { $0.seq < $1.seq }.map(\.envelope)
            return SyncResponse(formatVersion: SyncContract.formatVersion, cursor: String(seq), more: false, pull: pull, rejected: [])
        }
    }

    func count(_ table: String) -> Int { rows.values.filter { $0.envelope.tbl == table }.count }
    func liveCount(_ table: String) -> Int { rows.values.filter { $0.envelope.tbl == table && !$0.envelope.deleted }.count }
}

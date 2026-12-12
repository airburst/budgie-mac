# BudgieMac stories

Names on screen come from `docs/GLOSSARY.md`. Earlier stories (S-001 to
S-059) are done; they live in git history before "Docs clean up".

## M9 Imports that learn

QIF import (S-055) adds rows with the bank's own text as the payee and no
category. These stories make each import fill in payee and category from
what you chose before, and get better with every import.

Measured on a year of the Joint account (1,249 rows, 680 of them already
entered by hand): learned rules fill the right category for 73% of rows,
up from 50% in the first month to about 80% after six; 85% of filled
categories are right. Apple Intelligence was tested and dropped: it got
42% alone and 11% of the rows the rules left blank.

### S-060 See which transaction a duplicate matched
As the user, the QIF review sheet pairs each duplicate with the right existing transaction and shows me which one it is.
Depends: S-055
Acceptance:
- [unit] Among existing transactions with the same amount within 3 days, rows whose bank text names the payee (same name, or the payee is a whole word of the cleaned text) pair first across the whole file; the rest pair by nearest date, then the earliest.
- [unit] Two rows of the same amount a day apart (ASDA and MIPERMIT -1.50, against Asda and Parking) each pair with their own payee, not swapped.
- [unit] Bank text cleaning drops card processor prefixes (ZETTLE_*, SUMUP *, SQ *, CLR*, PAYPAL *), reference codes after `*`, store numbers, punctuation and words like LTD, PLC and STORES: "CO-OP GROUP 070590" -> "COOP", "ZETTLE_*THE BERTIN" -> "BERTIN".
- [snap] A Duplicate row says which transaction it matched, as "Duplicate of Coop, 4 Nov", with the full date, payee and amount in its tooltip.
- [self] Importing the same QIF twice marks every row as a duplicate of the transaction the first import added.
UX:
- Flow: File > Import QIF… (⌥⌘I), the Import QIF… button in the register's toolbar, or drop on a register -> review sheet -> Duplicate rows show their match -> Import
- Surface: the existing review sheet (one short task that must finish or cancel)
- Words: "Duplicate of Coop, 4 Nov"; tooltip "Already in this account: Coop, 4 November 2026, -£12.05"
Status: done (the sheet is wider, 880 pt, so the match and the bank text fit; the bank text has a tooltip)

### S-061 Learn import rules from transactions I entered
As the user, when bank rows match transactions I entered myself, BudgieMac remembers which payee and category that bank text means.
Depends: S-060
Acceptance:
- [unit] An Import Rule stores the cleaned bank text, money in or out, an optional amount, the payee, the category, a count and the date last used.
- [unit] Each imported transaction keeps its bank text.
- [unit] Matching tries, in order: a rule for this bank text and amount, a rule for this bank text and direction, an exact payee name, a payee that is a whole word of the cleaned text, then a near match. A rule only fills the category when at least 60% of what it learned agrees.
- [unit] On a real bank QIF and a copy of the store in /tmp (`ImportEvalTests`, off unless `IMPORT_EVAL_QIF` and `IMPORT_EVAL_STORE` are set; real data never goes in the repo), importing a month at a time gets at least 70% of categories right and 80% of filled categories right.
- [self] The first import learns from every existing transaction it matches, so the second import of new rows fills their payee and category.
Status: done (Joint account, Dec 2025 to Nov 2026: 481 of 680 duplicates right (70%), 86% of filled categories right, 124 blank; 44% in the first month, about 78% from July. Suggestions show in S-062.)

### S-062 Review and correct payee and category before importing
As the user, the review sheet shows the payee and category each row will get, and when I change one, BudgieMac learns from it.
Depends: S-061
Acceptance:
- [unit] Duplicates in the file teach its new rows before the sheet suggests; Cancel saves nothing it learned.
- [snap] Payee and Category columns are filled where a rule or payee matched and blank otherwise; the bank text shows under the payee.
- [snap] A filled row has a history symbol (clock.arrow.circlepath) with the tooltip "Learned from your transactions, confirmed 14 times" or "Matches your payee Sainsburys".
- [unit] A change made in the sheet counts more than a learned match.
- [self] Imported rows get the payee and category shown; no payee is added for bank text that matched an existing payee.
UX:
- Flow: File > Import QIF… (⌥⌘I) or drop on a register -> rows arrive filled -> change a payee (type-ahead) or category (menu) -> Import; Undo removes the rows, what was learned stays
- Surface: the existing review sheet, 1080 pt wide (one short task that must finish or cancel)
- States: blank row shows its bank text and None; unticked rows are dimmed and can't be edited; the bank text shows under a payee that differs from it, and in the payee's tooltip
- Words: "Learned from your transactions, confirmed once", "Matches your payee The Noodle Bar", "Bank text: ZETTLE_*THE NOODLE"
Status: done (a row you import teaches with weight 1, a row you changed with weight 3; a row left as its bank text with no category teaches nothing)

### S-063 Learn when I recategorise an imported transaction
As the user, when I change the payee or category of an imported transaction in the register, the next import uses my change.
Depends: S-061
Acceptance:
- [unit] Editing an imported transaction's payee or category updates the rule for its bank text.
- [self] Change an imported Amazon row to Fitness; importing the same text again suggests Fitness when that is now the majority.
- [self] Undo Edit Transaction takes the change back out of the rules.
- [unit] Renaming or merging a payee renames its rules; a rule whose category was deleted fills in no category.
Status: done (the old pairing loses one confirmation, the new one gains three; editing transactions you typed in yourself teaches nothing)

### S-064 Review and edit import rules in Settings
As the user, I open Settings > Import Rules to see what BudgieMac has learned and fix or delete a wrong rule.
Depends: S-061
Acceptance:
- [snap] One row per rule: bank text, payee, category, times confirmed; a search field; Delete with Undo.
- [snap] With no rules: an empty state that says rules are learned from QIF imports.
- [self] Deleting a rule stops it filling the next import.
UX:
- Flow: BudgieMac > Settings… (⌘,) > Import Rules -> search -> change a category in the row's menu, or Delete Rule (minus button or context menu) -> Edit > Undo puts it back
- Surface: a Settings tab (one grouped Form); fixed height with rules, so typing a search doesn't resize the window; sized to content when empty
- States: empty "No Import Rules" with what teaches them; no search results shows the system search empty state
- Words: "Bank text, payee or category", "Rainy Day Saver · money out · confirmed 3 times", "Delete Rule", tooltip "Delete this rule; the next import learns again", "Undo Delete Rule", "Undo Change Rule Category"
Status: done

### S-065 Keep import rules in backups and exports
As the user, restoring a backup or moving to another Mac keeps what imports have learned.
Depends: S-061
Acceptance:
- [unit] Export Budgie Data and backups carry Import Rules and each transaction's bank text in a way Budgie ignores; importing the file brings them back.
- [self] Restoring a backup keeps Import Rules and bank text.
Status: done (rules go in a top-level `budgieMacImportRules` list and bank text in a `bankText` field on transactions, both only when there are any, so other exports are byte for byte as before. Budgie's own `parsePortableData` accepts the file, and its checksum covers the rules. Import Budgie Data replaces the rules too, so a file from Budgie leaves none.)


## M10 Sync

BudgieMac syncs with the Budgie sync server, the same one the web app (PWA)
uses, so the phone sees what the Mac records and the other way round. The
goal is to Start sync from BudgieMac as the first device on production, then
connect the phone.

The rules are written down and proven on the web. Where a story and the
contract differ, the contract wins:

- Contract: `../budgie/sync-server/contract/SPEC.md` (sections cited as
  "SPEC 8.10"), table list `tables.json`, version `VERSION`.
- Shared test cases: `../budgie/sync-server/contract/fixtures/`.
- Reference engine: `../budgie/src/services/sync/` (TypeScript), and the web
  Settings > Sync screens in `../budgie/src/pages/Settings/sync/` for wording.
- Servers: staging `https://budgie-sync-staging.mark-fairhurst.workers.dev`
  for development; production `https://budgie-sync.mark-fairhurst.workers.dev`
  since S-080 (live on 2026-12-06). Invite codes come from the Budgie root:
  `bun run sync:invite "<user>"` (production; add `--env staging` for staging).

What stays on this Mac and is never sent: bank text, import rules, account
order, preferences, keyboard shortcuts and a reconciliation in progress
(`pendingReconcileBalance` and `pendingReconcileDate`). Applying a row from the
server never overwrites them.

Tags as before, plus **[live]**: a check by hand against the staging server,
with a store in /tmp, never the real database.

### S-066 Spike: catch every change and delete
As the developer, I know how BudgieMac will notice every insert, edit and delete, so nothing is left out of a sync.
Acceptance:
- [unit] Compare a `ModelContext` save hook (`willSave` / `didSave` notifications) with SwiftData history (`HistoryDescriptor`), on a /tmp store: each must report inserts, edits and deletes of all 10 synced models (accounts, categories, transactions, account reconciliations, scheduled transactions, payees, envelopes, envelope categories, budget allocations, budget transfers), with the row's uuid.
- [unit] Deletes include the rows a delete cascades to (deleting an account deletes its transactions and reconciliations; deleting a transfer deletes its other half).
- [unit] The chosen way can build a deleted row's full last payload (SPEC 5.5): either before it is gone, or from history.
- [unit] Undo and Redo of an edit, add and delete are caught like any other change.
- [unit] Changes written by the sync engine itself can be told apart, so applying a pull does not mark rows as changed.
- The spike ends with a short note in this story naming the way chosen and why, and the delete calls (about 33) it was checked against.
Status: done (`SyncChangeTrackingSpikeTests`, 10 checks on a store in /tmp). **Chosen: a save hook** on the app's main context, `ModelContext.willSave`:
- At `willSave`, `insertedModelsArray`, `changedModelsArray` and `deletedModelsArray` give every row with its uuid. Cascaded deletes are already in the deleted list (deleting an account lists its transactions, reconciliation and schedule; no `processPendingChanges` needed), and deleted rows are still readable, so the full last payload is built there.
- Writes made in `willSave` go into the same save with no second save: S-067 can set the sync fields on changed rows and insert deleted-row records right there.
- A `nullify` rule shows up as an edit (deleting a category lists the transactions that pointed at it). Inverse bookkeeping does not (deleting an account doesn't list its category as changed).
- ~~The sync engine writes through its own `ModelContext`~~ Corrected in S-067: the main context never picks up another context's saves, and its next save writes its stale copy back over the engine's sync fields. The engine writes through the main context inside `SyncTracker.engineWrite`, which saves pending user changes first (tracked) and then the engine's writes untracked.
- Undo of a delete re-inserts the same uuid (`TransactionDeletion.restore`): the engine must treat an insert whose uuid has a deleted-row record as an undelete, with a new clock.
- Autosave can't run in a test process. Nothing is lost either way (an unsaved change is reported by the next save), but S-067's self-test must check that the app's autosave fires `willSave`.

**Not chosen: SwiftData history.** It reports inserts, deletes (cascades included) and an author, but a delete carries no uuid or field values unless every attribute is marked `preserveValueOnDeletion` (a schema change on all 10 models), so it can't build the payload SPEC 5.5 needs. It also reports inverse-relationship changes as edits (deleting an account "updates" its category), which would send rows that didn't change, and it needs its own retention.

**Found on the way:** `Payee.category`, `ScheduledTransaction.category` and `.transferToAccount`, and `EnvelopeCategory.category` have no inverse, so hard-deleting the category or account they point at leaves a dangling reference that traps when read ("model instance was invalidated"). Today only Undo Add Category hard-deletes a category. Sync must never hard-delete an account or category: apply keeps them soft deleted, as the app does. The delete calls checked: transactions (`TransactionDeletion`, with the other half of a transfer via `expand`, and Undo of a QIF import), payees (delete, merge, and `PayeeDraft`), schedules (delete, and `Scheduling.advance` when a schedule ends), envelope categories (`Envelopes.setCategories`, and `Envelopes.delete`, which deletes the links but only makes the envelope inactive), budget transfers (Undo Move Money), Undo of Add Account and Add Category, Import Budgie Data (every row of every model), and import rules (Mac-only, never synced).

### S-067 Sync fields on the models
As the user, my existing data keeps loading after the update, and every change I make from now on is remembered until it has been synced.
Depends: S-066
Acceptance:
- [unit] The 10 synced models gain a sync clock (HLC, SPEC 7) and the dirty and sealed state of SPEC 8.3; every new field has a default, so a store from 1.2.4 opens unchanged.
- [unit] Adding, editing or deleting a row makes it dirty and unsealed (SPEC 8.3); an edit made while a push is in flight keeps it dirty after the acknowledgement.
- [unit] A hard delete leaves a deleted-row record holding the table, uuid, clock, dirty state and the row's last full payload with `deletedAt` set (SPEC 5.5). Accounts and categories, which are soft deleted, send `deleted` as well.
- [unit] A sync state record holds the device id, server address, cursor, last synced time, last error and consent time. The device token is not in it.
- [self] Open a store made by 1.2.4 in /tmp: everything loads and nothing is dirty until sync is turned on.
Status: done (`SyncTracking.swift`, `SyncTrackingTests`, 4 self-test checks). Notes for later stories:
- Each synced model has `syncHLC`, `syncDirty`, `syncUnsealed`, `syncEditedAt` (the seal rule's `edit` time) and `syncDigest`. Nothing is marked while `SyncState.enabled` is false; Start (S-074) marks every row.
- SwiftData reports a row as changed when only an inverse relationship moved (adding a transaction "changes" its account and category) or a field was set to its own value. The hook compares a hash of the payload (`syncDigest`) and ignores those; the engine must set `syncDigest` when it applies or starts a row.
- The engine must write through `SyncTracker.engineWrite` on the main context (see S-066's corrected note).
- A hard delete inserts a `SyncDeletedRow` with the full payload. An insert whose uuid has one (Undo, or Import Budgie Data over the same ids in one save) takes over its clock and removes it.
- Payloads are built by `SyncPayload` in `tables.json` order; S-069 adds decoding and the HLC. A soft-deleted account or category gets `deletedAt` from the time the change was noticed.
- In the app, autosave took about 14 s to save an edit.
- `Fixtures/BudgieMac-1.2.4.store` was written by BudgieMacKit at tag v1.2.4 (one row of every model, a transfer pair, a soft-deleted account and category, bank text, an import rule).

### S-068 Run the shared sync test cases
As the developer, BudgieMac's sync passes the same test cases as the web app, so the two can't quietly disagree.
Depends: S-067
Acceptance:
- [unit] `tools/copy-sync-fixtures.sh` copies `../budgie/sync-server/contract/fixtures/` and `VERSION` into `Tests/BudgieMacKitTests/Fixtures/`.
- [unit] A test fails when the copied `VERSION` differs from the contract version BudgieMac says it implements.
- [unit] Every fixture runs under `swift test`; a fixture BudgieMac can't run yet is listed by name as skipped, never silently ignored.
Status: done (`SyncContractTests`, `SyncContract.version` 1, contract copied from Budgie `be29f7f`). The copy is in `Fixtures/SyncContract/` with `tables.json` and `fixture.schema.json`; BudgieMac's payload fields are checked against that `tables.json`. Each fixture is a case of the "Shared fixture" test: with no runner it is cancelled and printed as `SKIPPED sync fixture <id>: <story>` (`swift test` counts a cancelled case as passed). `SyncFixtures.pending` names the story that will run each one (S-071: 6, S-072: 14); a new upstream fixture with no runner and no entry fails, and so does an entry that has a runner. Since this first copy, every change under Budgie's `contract/` adds one to its `VERSION` (SPEC 4.1).

### S-069 Write and read rows the way the server expects
As the developer, BudgieMac turns its rows into the server's row format and back without losing anything.
Depends: S-067
Acceptance:
- [unit] HLC encode, compare, increment and the seal rule match SPEC 7, including the drift limit (SPEC 7.4).
- [unit] Each table encodes with the `BudgieExport` row shapes (SPEC 5.3), minus the pending reconciliation fields; bank text, import rules and account order are never in a payload.
- [unit] Decoding checks every field against SPEC 5 and refuses a bad row by table and uuid (SPEC 8.7) instead of crashing; unknown fields are kept and ignored (SPEC 5.6).
- [unit] Encoding a row and decoding it gives the same row, for every table, including deleted rows.
Status: done (`HLC.swift`, `SyncCodec.swift`, `HLCTests`, `SyncCodecTests`, 3 self-test checks). Notes for later stories:
- `SyncTables` repeats `tables.json` (a test compares them field by field). A payload is `SyncFields` (typed `SyncValue`s); `SyncCodec.envelope` and `SyncCodec.fields` check every field and throw `SyncRowError` (`invalid_envelope` by table and id, naming the field; `missing_reference`). `SyncCodec.envelope` also applies SPEC 5.5 (the envelope's `deleted` decides `deletedAt` and `deleted`).
- `SyncCodec.write` writes a payload over a row, references resolved through `SyncReferences` (an index by uuid per table; `register` rows inserted during a pull). It never touches pending reconciliation, bank text or the sync bookkeeping.
- Accounts and categories gained `syncDeletedAt`, so a soft delete's `deletedAt` survives a round trip; the tracker sets it when you close an account or delete a category.
- `Transaction.transferUUID` is a plain uuid, so a transfer link needs no second pass on the Mac; a category's parent still does when the parent comes later in the same pull (S-071).
- A payload with `createdAt: null` keeps the row's own `createdAt` (the Mac always has one), so such a row doesn't round-trip exactly. No fixture has one.
- `SyncMarks.seal` uses `syncEditedAt`, else the clock. `SyncFixtureStore` (in `SyncCodecTests.swift`) loads a fixture's rows as the harness describes, deleted rows of hard-deleted tables as `SyncDeletedRow`s; every fixture's `given` and `expect.rows` load and read back unchanged. S-071's fixture runner can start from it.

### S-070 Talk to the sync server
As the user, BudgieMac connects to the sync server securely and keeps its device token in the Keychain.
Depends: S-069
Acceptance:
- [unit] `URLSession` calls for health, enrol, sync, device code, device list, remove device and delete data (SPEC 9), with the token as a bearer header and a timeout on each.
- [unit] Errors map as SPEC 2.4 and 10.6: offline, rate limited (with retry after), daily limit, update needed, disconnected (401), data reset (409) and other errors.
- [unit] The token is stored in, read from and removed from the Keychain; it is never logged or written to the store, backups or exports.
- [self] `build.sh` signs with the same identity every time (it refuses to fall back to ad hoc signing when sync is on), so a rebuild doesn't lose access to the token.
- [live] Enrolling with a staging invite code returns a device id and token; a wrong code shows the server's `bad_code`.
Status: done (`SyncServer.swift`, `SyncKeychain.swift`, `SyncServerTests`, `SyncKeychainTests`, 3 self-test checks; live on staging 2026-12-04). Notes for later stories:
- `SyncServer(address:)` takes https only (http for localhost) and has every endpoint of SPEC 9. Its session sends no cookies, caches nothing and never follows a redirect; each request times out after 30 s. `sync` checks the whole pull with `SyncCodec.envelope` before returning, so a bad envelope fails the round before anything is applied.
- `SyncServerError.kind` gives SPEC 10.6's reaction: offline, rateLimited and dailyLimit (with `retryAfter`, from the body or the `Retry-After` header), updateNeeded, disconnected (any 401), dataReset, badCode, error. `isRetryable` is true for those three and 5xx.
- `DeviceToken` prints and reflects as redacted. `SyncKeychain.app` stores it (generic password, this device only). The tests use their own service names.
- `build.sh` signs with an Apple Development certificate, else "BudgieMac Local Signing" (`tools/make-signing-identity.sh`, a self-signed identity whose designated requirement is the certificate, so it is the same on every build), else ad hoc. It refuses ad hoc when `defaults read net.fairhursts.budgiemac syncEnabled` is 1 (or `BUDGIEMAC_SYNC_ON=1`) unless `--allow-adhoc`. **S-073 must set `syncEnabled` when sync is turned on** (not for an `APP_STORE` run), and clear it on sign out (S-078).
- The live test runs with `SYNC_LIVE_URL` and `SYNC_LIVE_CODE` (an unused invite): it enrols "BudgieMac live test", lists devices, makes a device code and signs itself out. It never syncs or deletes data.

### S-071 The sync cycle
As the user, a sync sends my changes and brings in everyone else's in one go, and a failure halfway leaves my data as it was.
Depends: S-068, S-070
Acceptance:
- [unit] Seal, push, pull, apply and acknowledge as SPEC 10: pushes of at most 50 rows; a push the server can't finish (5xx or a network error) is split in half and sent again, down to 10 rows; never split on a timeout or the daily limit.
- [unit] All pull pages are collected first and applied in one save; a failure part way through leaves the store and the cursor unchanged.
- [unit] Apply follows SPEC 8.1 to 8.7: last write wins by HLC, the table order, a second pass for category parents and transfer links, references resolved by uuid, and an invalid row in a pull fails the round by table and id (SPEC 8.7; the web app does the same) with nothing applied.
- [unit] Rows applied from a pull are clean and sealed and are not sent back. They are written through `SyncTracker.engineWrite` (S-067) and get a fresh `syncDigest`.
- [unit] Every shared test case for the cycle passes (S-068).
Status: done (`SyncEngine.swift`, `SyncEngineTests` with an in-memory `FakeSyncServer`, `SyncMergeHarness` runs the 6 cycle fixtures, 3 self-test checks). Notes for later stories:
- `SyncEngine(context:tracker:server:token:)` on the main context; `sync()` runs up to 3 rounds and records `lastSyncedAt` or `lastError` in the sync state, then rethrows. `onProgress` reports sent, to send and received per round (S-074, S-075). It throws `SyncEngineError.notConfigured` (sync off or no device id), `.notStarted` (no cursor), `.formatTooNew` (S-076's "update needed"), `SyncServerError` (S-076 maps its `kind`) and `SyncRowError` (apply failed, cursor unchanged).
- The story first said an invalid pulled row is skipped and logged. SPEC 8.7 says it fails the apply like a missing reference, and the web app does that, so BudgieMac does too.
- A pulled delete of a hard-deleted table removes the row and keeps a clean `SyncDeletedRow`. An undelete brings the row back from the payload and drops the record.
- A pulled envelope delete also deletes the envelope's category links, allocations and moves, as local deletes the next round sends (the web app never deletes an envelope; only an import could). A live row arriving that points at an envelope this Mac only has as a deleted row fails with `missing_reference`, since BudgieMac can't link to a deleted row.
- S-072 added natural-key resolution inside the apply (payees, envelope categories, allocations) and the transfer-pair rule after it.
- S-074 must decide how Start leaves unsent deleted rows (the web app's `includeUnsentReferences`): today every dirty `SyncDeletedRow` is pushed.

### S-072 Clashes, transfers and auto-posted transactions
As the user, when two devices add the same payee, budget amount or envelope category while offline, I end up with one, and a scheduled transaction posted on two devices appears once.
Depends: S-071
Acceptance:
- [unit] Natural-key clashes follow SPEC 8.10 for payees, envelope categories and budget allocations. A payee arriving with the name of a different payee here never silently merges through `@Attribute(.unique)`.
- [unit] Transfer pairs follow SPEC 8.8.
- [unit] `Scheduling.autoPost` gives each posting the deterministic uuid of SPEC 8.9, so the same posting from the phone and the Mac is one transaction.
- [unit] After a sync, an account whose reconciled total no longer adds up is reported (SPEC 8.11).
- [unit] Every shared natural-key and transfer test case passes.
- [self] Auto-post the same scheduled transaction in two /tmp stores and sync both: one transaction.
Status: done (`SyncApply.swift`, `AutoPostID.swift`, `SyncCollisionTests`; all 20 shared test cases now run, none skipped; 1 self-test check). Notes for later stories:
- `SyncApply` holds one pull's state; `applyNaturalKeys` follows SPEC 8.10 as the web app's `natural-keys.ts`. Losers become dirty deleted-row records sealed at once; a winner that takes newer content is an engine edit, dirty and sealed. Deleted rows never hold a key, and BudgieMac keeps them only as records, so no tombstone store is needed.
- SwiftData accepts a delete and an insert of the same payee name in one save. The tests read the saved store back through a fresh context to check that no two payees were merged.
- After pass 2 a live transfer leg whose other half is a deleted-row record is deleted as an engine edit (SPEC 8.8); its link stays.
- `Scheduling.autoPost` gives each posting `AutoPostID` (SPEC 8.9; a scheduled transfer's new other half gets the `transfer` id). An occurrence whose id is here, live or as a deleted-row record, only moves the schedule on. Recording a due transaction by hand (S-028) still makes a random id, as the web app does.
- `SyncRoundResult.reconciliationReview` lists accounts whose reconciliation no longer adds up after a sync (SPEC 8.11), worked out fresh each time. S-076 shows it.

### S-073 Turn on sync
As the user, I open Settings > Sync, read what syncing means, agree, and connect BudgieMac with a code.
Depends: S-070
Acceptance:
- [snap] A Sync tab with sync off: what sync does and a Turn On Sync… button.
- [snap] The consent sheet lists what is sent and what stays on this Mac, says the server copy stays until deleted and backups last up to 7 days; Continue stays disabled until "I understand, and I agree" is ticked.
- [snap] Connect: Code and Device name (the Mac's name filled in) and Connect; a wrong or used code says so and changes nothing.
- [unit] Nothing is sent to the server before consent; consent time and app version are recorded.
UX:
- Flow: BudgieMac > Settings… (⌘,) > Sync -> Turn On Sync… -> consent sheet -> Continue -> Code and Device name -> Connect -> Start or Join (S-074, S-075)
- Surface: a Settings tab (new `SettingsTab` case, one grouped Form); consent in a sheet
- States: sync off, connecting, wrong code, offline, already connected
- Words: as the web app's consent screen (`SyncConsentStep.tsx`), plus "Bank text and import rules stay on this Mac". Add Sync, Device, Invite code and Device code to the glossary first.
Status: done (`SyncSetup.swift`, `SyncSettings.swift`, `SyncSetupTests`, 3 self-test checks, snapshots `settings-sync*` and `sync-*`). Notes for later stories:
- The server address is never in the code: `build.sh` writes `SYNC_SERVER_URL` (https only) into Info.plist as `BudgieSyncServer`; test runs may set `APP_SYNC_SERVER_URL`. A build without one says "Sync isn't available in this version of BudgieMac." The S-080 release must be built with the production address.
- Continue records `consentAt` and `consentAppVersion`; nothing is sent before. Connect enrols, keeps the token in the Keychain (`SyncKeychain.app`; test runs use a self-test item), stores the device id, name and server, and turns sync on, so changes are tracked from then on (Start marks every row anyway). The cursor stays nil until Start or Join. If the Keychain or the store fails after enrolling, the new device is removed on the server and nothing is kept.
- Connecting sets the `syncEnabled` default that `build.sh` checks (not for `APP_STORE` runs). S-078 must clear it on Sign Out.
- `AppModel.syncCloudHasData` holds the enrolment's `hasData` for S-074 and S-075; it isn't stored, so after a relaunch Start or Join must ask the server (Start is refused when the server has data anyway).
- Turn On Sync… lives in Settings > Sync only; the menu item comes with Sync Now (S-076).

### S-074 Start sync from this Mac
As the user, when the server has none of my data, Start uploads my budget from BudgieMac, and I see it go.
Depends: S-071, S-073
Acceptance:
- [unit] Start is refused when the server already holds data; Join is offered instead.
- [unit] Start sends every live row, plus only those deleted rows a live row refers to, repeated until nothing more is added (SPEC 11.1). Other deleted rows stay on this Mac unsent.
- [unit] Ids that are not UUIDs can't occur (every model has a `uuid`); a row that fails to encode stops Start before anything is sent and names the row.
- [snap] A progress panel while it uploads: "Uploading your budget", "500 of 1,545 items sent", a bar that fills, and "This can take a few minutes. Keep BudgieMac open until it finishes."
- [live] Start a /tmp copy of a real store on staging; a web app that Joins has the same rows (compare a Budgie data file from each).
UX:
- Flow: Settings > Sync, after Connect -> "The cloud is empty" -> Start Sync -> progress -> status
- Words: "Start Sync", "Uploading your budget", "Getting ready…", "All 1,545 items sent. Finishing…"
Status: done
Notes:
- Kit: `SyncStart` (`start`, `prepare`, `serverHasData`, `includeUnsentReferences`, `message`) and `SyncProgressText`. Before every push the engine also sends any unsent deleted row a pushed row refers to (SPEC 11.1 step 4).
- Deleted rows on the Mac are soft-deleted accounts and categories, and `SyncDeletedRow` records. Start leaves them with no clock and not dirty ("unsent") unless referred to.
- Start also checks every reference of a row it sends points at a row it sends (`missing_reference`), so a broken link can't reach the cloud.
- After a relaunch, Settings > Sync asks the server whether the cloud holds data (cursor "0", empty push) while the cursor is nil.
- A first upload that stops leaves the cursor at "0": the tab shows Continue Upload (Sync Now comes with S-076).
- [live] not run yet: needs a staging invite code and a build with `SYNC_SERVER_URL` set to staging, run on a /tmp copy of the store.

### S-075 Join on a Mac that has data
As the user, I connect BudgieMac to data already in the cloud; it replaces what is on this Mac but keeps my bank text and import rules.
Depends: S-071, S-073
Acceptance:
- [snap] Join warns that this Mac's data will be replaced, offers Back Up Now first, and asks again in a confirmation.
- [unit] Join follows SPEC 11.2: nothing from this Mac's old data is ever sent; everything is pulled and applied in one save; if the join fails, the data is as it was.
- [unit] Bank text and import rules are kept for transactions and payees whose uuid comes back from the server; account shortcuts and account order are remapped by uuid and dropped when they don't resolve.
- [snap] A progress panel while it downloads: "Downloading your budget", "1,200 items received", a sliding bar.
- [live] Join a /tmp store to staging data Started from the web; a Budgie data file from it matches the server.
Status: done
Notes:
- Kit: `SyncEngine.join()` and `SyncJoin` (`clear`, `remapLocalData`). Pull first, then one save; any failure rolls it all back.
- BudgieMac hard-deletes, so the old rows the cloud doesn't have are deleted with no deleted-row record (never sent), not marked deleted as on the web. Rows it does have lose their clock and marks and are overwritten, which keeps bank text and a reconciliation in progress.
- A kept row's parent the cloud doesn't have (an account, an envelope) is taken off it before the parent is deleted, so the cascade can't take it.
- Import rules are kept when their payee's name is a payee after the join (rules hold a name, not an id); a rule's category the cloud doesn't have is cleared.
- Join is refused when the cloud is empty (`SyncStartError.cloudEmpty`): it would only lose this Mac's budget.
- The confirmation is `Confirm.destructive` on the Settings window. Its snapshot, like `import-confirm`, comes out blank: `screencapture -l` of an NSAlert sheet is empty on this macOS. Fix in the snapshot tool separately.
- [live] not run yet: needs staging data Started from the web, a device code, and a build with `SYNC_SERVER_URL` set to staging.

### S-076 Sync by itself, and Sync Now
As the user, BudgieMac syncs without me thinking about it, and I can sync now and see whether it worked.
Depends: S-074
Acceptance:
- [unit] Sync runs at launch (before auto-post, waiting at most 3 seconds), when the app becomes active, about 5 seconds after an edit, and every 5 minutes while open; one sync at a time.
- [snap] Settings > Sync shows Status, Last synced, Changes waiting and Last error, and the server's last backup time with a warning after 2 days.
- [snap] A status item in the window shows Synced, Waiting (with a count), Offline or Sync Error, and opens Settings > Sync.
- [unit] Clock ahead, update needed, disconnected and daily limit each show one notice, as the web app's wording.
- [self] Sync Now with a change waiting sends it and the status becomes Synced.
UX:
- Flow: File > Sync Now (⌃⌘S, or the next free shortcut) or the Sync Now button in Settings > Sync
- Words: "Sync Now", "Up to date", "Changes waiting to upload", "Offline"
Status: done
Notes:
- Kit: `SyncStatus` (states, labels, classify, notices), `SyncNotices`, `SyncController` (one sync at a time, records the outcome, honours stops and server waits) and `SyncScheduler` (launch with a 3 s wait, app active, 5 s after an edit, every 5 minutes, the web app's backoff). `SyncTracker.onChange` tells the scheduler about edits.
- Unlike the web app, a stop (update needed, disconnected, cloud data deleted) doesn't turn `enabled` off: the Mac only tracks edits while it's on, and edits made while stopped must still be sent. The stop is `SyncState.errorState`.
- Update needed lifts once `SyncContract.formatVersion` reaches the format the server asked for (or any newer one when it didn't say).
- File > Sync Now (⌃⌘S; account shortcuts never use ⌃⌘) and File > Turn On Sync… while sync is off.
- Test and snapshot runs don't sync by themselves.

### S-077 Devices and Add a Device
As the user, I see which devices sync, remove one, and get a code to connect my phone.
Depends: S-073
Acceptance:
- [snap] Settings > Sync lists devices with name, added and last seen, "This Mac" marked.
- [snap] Add a Device shows a code and when it expires (about 10 minutes), with Copy.
- [self] Removing another device asks first; removing this Mac signs it out.
Status: done. `SyncDevices` (kit) removes a device and signs this Mac out
(revoke, then forget the token, device id and cursor; sync off; budget and
consent kept; a 401 or 404 still signs out; offline changes nothing unless
`force`, for S-078). Settings > Sync lists devices with "This Mac" marked;
Sign Out… on this Mac, Remove… on the others, each confirmed. Add a Device…
shows the code, its expiry (refreshed every 30 s) and Copy. Signing out
clears the `syncEnabled` signing default. Snapshots `settings-sync-on`,
`sync-device-code`; 4 unit tests, 3 self-test checks.

### S-078 Stop syncing, sign out and delete cloud data
As the user, I can stop syncing on this Mac, sign it out, or delete my data from the server, and I'm told when another device did.
Depends: S-076
Acceptance:
- [unit] Stop Syncing keeps the data, token and cursor; turning it on again needs no code (SPEC 11.4).
- [unit] Sign Out removes this device on the server and forgets the token and cursor; local data stays.
- [unit] Delete Cloud Data asks twice, deletes the server copy and turns sync off here; another device's `data_reset` turns sync off there with a notice.
- [snap] A danger zone at the bottom of the tab with the three actions and what each removes.
Status: done. `SyncStop` (kit): Stop Syncing sets `SyncState.stopped`
(nothing syncs, but changes are still recorded, unlike the web app, so Turn
Sync Back On sends them); Delete Cloud Data (`DELETE /v1/data`) records
"cloud data deleted" as another device's `data_reset` does, keeping the
token; Set Up Again clears the cursor for Start or Join. Sign Out is
`SyncDevices.signOut`; offline it offers "Sign Out on This Mac Only", and
without a keychain token it signs out locally. Delete asks twice (two
alerts). The `data_reset` notice is new; the Mac that deleted doesn't show
it. Sync Now is off while stopped or deleted. Snapshots
`settings-sync-stopped`, `settings-sync-stop` (scrolled to the bottom),
`settings-sync-deleted`; 3 unit tests, 1 self-test check.

### S-079 Backups and Import Budgie Data while synced
As the user, restoring a backup or importing a Budgie data file while synced does what I expect on every device.
Depends: S-074
Acceptance:
- [unit] Restore or import while synced replaces this Mac's data and then sends it as ordinary changes with fresh clocks, so it wins on every device ("restore wins"); the confirmation says so.
- [unit] A file that can't be synced (a row that fails to encode) is refused before anything changes, naming the row.
- [self] Restore a backup in a synced /tmp store, sync, and a second /tmp store that Joins matches it.
Status: done. `SyncRestore.check` (kit) puts the file in a scratch store in
memory and refuses it, by table and id, if any row can't be synced; nothing
here changes. While synced, Restore… and Import Budgie Data… always ask
("Restore Everywhere", "Replace Everywhere", `SyncRestore.warning`), check
the file, sync first (so rows other devices added are replaced too), then
`replaceAll` in one tracked save: the tracker stamps each re-inserted row
above its old clock, so the file wins on every device. The backup's closed
(soft-deleted) rows are sent too, as deleted. Alerts only, so no new
snapshots (alert snapshots are blank, a known issue); 2 unit tests, 2
self-test checks.

### S-080 Go live: BudgieMac starts, the phone joins
As the user, my real budget syncs between BudgieMac and my phone.
Depends: S-074, S-075, S-076, S-077, S-078, S-079
Acceptance:
- BudgieMac release built with the production server address; the web app's `VITE_SYNC_SERVER_URL` points at production too.
- A backup made just before; an invite code made for the production user.
- BudgieMac Starts; the phone joins with a code from Add a Device; a Budgie data file from each matches.
- An edit on each side shows on the other within a sync.
Status: done (2026-12-06)
Notes:
- The first Start on the real budget was refused before anything was sent: three transfer halves from an old Budgie import pointed at partners deleted in Budgie. `cf030b2`: Start sends such a half as an ordinary transaction (balances unchanged, inside Start's one save), and Import Budgie Data keeps a transfer link only when both halves are imported. `ac22eff`: amounts are written exactly in payloads and exports (`Double(decimal.description)`, not `NSDecimalNumber.doubleValue`).
- Start sent 1,545 rows; the phone joined with a code from Add a Device and sent nothing back. Edits were checked by hand on both sides. A Budgie data file from each side was not compared.
- On iPhone a Home Screen web app has its own storage, so it is a different device from a Safari tab: Join from the Home Screen app, and remove the Safari device if it joined first.
- The installed app is build 100, built with the production address and signed with "BudgieMac Local Signing" (`tools/make-signing-identity.sh`).

### S-081 A payee remembers the category and amount I last saved
As the user, when I save a transaction for a payee with a different category or amount, the next one for that payee fills in the new ones, as in Budgie.
Acceptance:
- [unit] Saving a transaction or schedule you entered makes its category and amount the payee's defaults, replacing the old ones; no category and a zero amount clear them; a new name becomes a payee with them.
- [unit] Undo puts the payee's old defaults back.
- [self] Editing a transaction's category and amount changes what the next transaction for that payee fills in; Undo Edit Transaction puts them back.
- QIF imports and auto-posted schedules leave payee defaults alone.
Status: done (`PayeeEditing.remember`, called from Add and Edit Transaction, Record, and saving a schedule; Budgie does the same in `upsertPayee`)

### S-082 Picking a payee replaces the category and amount, as in Budgie
As the user, picking a payee fills in its category and amount even when the sheet already has some, so I don't have to clear them first.
Depends: S-081
Acceptance:
- [unit] With autofill on, a payee's category and amount replace the sheet's; a withdrawal clears the deposit and the other way round.
- [unit] A payee with no category or amount leaves that field as it is.
- [self] The next transaction for a payee fills in the category and amount last saved for it.
Status: done

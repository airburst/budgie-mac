# BudgieMac

Personal finance for the Mac: a native SwiftUI rewrite of
[Budgie](https://github.com/airburst/budgie). Swift 6 + SwiftUI + SwiftData,
no server, no account. Your data stays on your Mac, in
`~/Library/Application Support/BudgieMac/`.

BudgieMac reads and writes Budgie's data file, so you can move between the
Electron app, the web app and this one with no data loss. It installs next to
`Budgie.app`, not over it (bundle id `net.fairhursts.budgiemac`).

## Features

- **Accounts**: bank, credit card, loan, investment, cash; multi-currency, with totals kept per currency
- **Transactions**: a register with running balance, payee autofill, categories, transfers between accounts, search, filters and Undo
- **Categories and payees**: hierarchical categories, type-ahead, rename and merge
- **Scheduled transactions**: full repeat rules, record or skip, automatic recording at launch
- **Reconciliation**: tick against a statement, with automatic matching and Auto Balance
- **Forecasting**: an account's projected balance from its scheduled transactions
- **Envelope budgeting**: monthly assignments, templates, moving money, copy last month
- **Reports**: spending by category, income vs expenses, net worth, summary figures
- **Import and export**: Budgie data files both ways; QIF import with duplicates flagged (or drop a `.qif` on a register)
- **Backups**: automatic on quit, manual create and restore, pruned by age
- **A Mac app**: every command in the menu bar with a shortcut, light and dark mode, a choice of accent colour

## Requirements

- macOS 26 or later
- Xcode 26 (the SwiftUI and SwiftData macro plugins ship with Xcode, not the
  Command Line Tools)

There is no Xcode project. The app is a Swift package that `build.sh` wraps in
an `.app` bundle.

## Quick Start

```bash
./build.sh --open    # build, install to ~/Applications/BudgieMac.app, and relaunch
```

## Scripts

| Command                                                              | Description                                                       |
| -------------------------------------------------------------------- | ----------------------------------------------------------------- |
| `./build.sh`                                                         | Release build, signed and installed to `~/Applications`           |
| `./build.sh --debug`                                                 | Debug build                                                       |
| `./build.sh --open`                                                  | Build, then quit the running copy and open the new one            |
| `swift test --scratch-path ~/Library/Developer/BudgieMac/test-build` | Unit tests for `BudgieMacKit` (Swift Testing)                     |
| `tools/selftest.sh`                                                  | Runs the app's real actions against a throwaway store in `/tmp`   |
| `tools/snap.sh`                                                      | Light and dark snapshots of every page to `/tmp/BudgieMac-shots/` |
| `tools/grid-lint.sh`                                                 | Checks spacing values sit on the 4 pt grid                        |
| `tools/make_icon.sh`                                                 | Compiles `Icon/AppIcon.icon` (`build.sh` runs it when needed)     |
| `bun run release`                                                    | Test, build and publish a GitHub release (see below)              |

For `swift` commands, prefix `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`
if `xcode-select -p` points at the Command Line Tools. `build.sh` does this by
itself.

Build products go to `~/Library/Developer/BudgieMac`, outside the repo. The
self-test, snapshots and sample data refuse to run unless `APP_STORE` points
into `/tmp`, so they never touch your real data.

## Releasing

Releases are built on this Mac, not in CI, and published to GitHub Releases
with `gh`.

```bash
bun run release                  # recommends a level from the commits, then asks
bun run release minor            # or major / patch: skips the question
bun run release patch --dry-run  # everything up to the zip; nothing committed or published
bun run release patch --yes      # no questions: uses the notes as shown and publishes (needs a level)
```

`tools/release.ts`:

1. Refuses unless you're on a clean `main` that's level with `origin/main`, and `gh` is signed in.
2. Picks the next version from `Info.plist.in` (the single source of the version). It recommends
   patch when every commit since the last tag is a fix or tidy-up, major when one says "breaking",
   and minor otherwise.
3. Uses the version's section in `CHANGELOG.md` as the release notes, or drafts one from the commit
   subjects. You can accept, edit (`$EDITOR`) or stop.
4. Runs the unit tests and the grid lint, builds to `~/Library/Developer/BudgieMac/release/<version>/`,
   runs the self-test on that build, and zips it with `ditto` plus a SHA-256 file.
5. Commits the version and changelog as `Release x.y.z`, tags `vx.y.z`, pushes `main` and the tag
   together, then creates a draft release with the zip attached and publishes it.

If anything fails before the commit, the version files go back as they were.

## Updates

At every launch, and when the app comes forward after a day, BudgieMac asks
GitHub for the [latest release](https://github.com/airburst/budgie-mac/releases/latest).
When there's a newer version it shows the update alert, or a notification if
BudgieMac is behind other apps. **Install and Relaunch** downloads it, checks
it, puts it in place of the running app and reopens. **Later** reminds you again
a day on. **BudgieMac > Check for Updates…** checks at any time and always
answers. Turn automatic checks off in Settings > General.

Install and Relaunch checks the zip against the release's `.sha256` file, then
checks that the app inside is BudgieMac at that version with an intact
signature. Only then does it replace the running copy, in one step. Quitting
takes the usual backup. The app downloads the file itself, so the new version
isn't quarantined and opens without the "damaged" warning. If BudgieMac can't
write to its folder, or a check fails, it offers the download instead.

The check is one request to GitHub's public API. Nothing about you or your
budget is sent.

To try it, run an older pretend version:
`APP_PRETEND_VERSION=0.1.0 ~/Applications/BudgieMac.app/Contents/MacOS/BudgieMac`.
Runs with `APP_STORE` in `/tmp` save nothing, and only check at launch when
they pretend like this. The relaunch after installing keeps the same store. To try installing, run a
copy from a scratch folder so your real copy isn't replaced.

## First launch of a downloaded copy

BudgieMac isn't signed with an Apple Developer ID or notarised, so macOS stops
a copy downloaded from a release the first time, saying it's "damaged" or
can't be checked. Either:

- open **System Settings > Privacy & Security**, scroll to the message about
  BudgieMac and click **Open Anyway**, or
- run `xattr -d com.apple.quarantine ~/Applications/BudgieMac.app` (use the
  folder you put it in).

You do this once. Updates are downloaded by the app itself, so they aren't
quarantined. You don't need a certificate or any Keychain setup to use sync:
see below.

## Signing

Releases are signed with "BudgieMac Local Signing", a self-signed certificate
that lives only in the maintainer's login keychain. The sync token's Keychain
item may be read only by an app signed with that certificate (its signature
names the certificate by fingerprint, so your Mac doesn't need to trust or
hold it). Every release is signed the same way, so updates read the token
without asking.

`tools/release.ts` always signs with that identity and refuses to run without
it. **Keep a backup:** in Keychain Access, find "BudgieMac Local Signing"
under My Certificates, export it as a `.p12` with a strong password and keep
it in a password manager. Restore it with
`security import BudgieMac.p12 -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign`.
Without it the next release has a different signature, and every Mac with
sync on asks for its password once (choose **Always Allow**) or has to sign
in to sync again.

`build.sh` signs with `SIGN_IDENTITY` when set, else your Apple Development
certificate (Xcode > Settings > Accounts), else "BudgieMac Local Signing". If
you have none of these it makes a "BudgieMac Local Signing" of your own the
first time (`tools/make-signing-identity.sh`). `--allow-adhoc` signs ad hoc
instead. Your own identity has a different fingerprint from the releases', so
switching between your builds and a downloaded release asks for the Keychain
password once.

## Docs

- [Changelog](CHANGELOG.md)
- [Architecture](ARCHITECTURE.md)
- [Brief](docs/BRIEF.md)
- [Glossary](docs/GLOSSARY.md)
- [Working on the app (agent notes)](CLAUDE.md)

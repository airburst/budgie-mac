#!/bin/zsh
# Runs the in-app self-test against a fresh store in /tmp. Exit code 0 when every check passed.
# Usage: tools/selftest.sh [path/to/BudgieMac.app]    (default: the installed copy)
set -u
rm -rf ~/Library/Saved\ Application\ State/net.fairhursts.budgiemac.savedState
store=/tmp/BudgieMac-self.store
rm -f $store $store-shm $store-wal
# S-067: a copy of a store made by 1.2.4, to check it still opens.
old=/tmp/BudgieMac-old.store
rm -f $old $old-shm $old-wal
cp "${0:A:h}/../Tests/BudgieMacKitTests/Fixtures/BudgieMac-1.2.4.store" $old
app=${1:-$HOME/Applications/BudgieMac.app}
APP_STORE=$store APP_OLD_STORE=$old "$app/Contents/MacOS/BudgieMac" --selftest

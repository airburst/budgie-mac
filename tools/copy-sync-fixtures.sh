#!/bin/zsh
# S-068: copies the sync contract's shared test cases from Budgie, so BudgieMac
# runs the same fixtures as the web app. Replaces the whole copy, so a fixture
# removed upstream goes here too. Then update SyncContract.version if VERSION moved.
# Usage: tools/copy-sync-fixtures.sh [path/to/budgie]    (default: ../budgie)
set -eu
here=${0:A:h}
budgie=${1:-$here/../../budgie}
contract=$budgie/sync-server/contract
target=$here/../Tests/BudgieMacKitTests/Fixtures/SyncContract
[[ -f $contract/VERSION ]] || { echo "No contract at $contract" >&2; exit 1; }
rm -rf $target
mkdir -p $target/fixtures
cp $contract/VERSION $contract/tables.json $contract/fixture.schema.json $target/
cp $contract/fixtures/*.json $contract/fixtures/README.md $target/fixtures/
echo "Copied contract version $(cat $contract/VERSION) ($(ls $target/fixtures/*.json | wc -l | tr -d ' ') fixtures) from $(git -C $budgie rev-parse --short HEAD)"

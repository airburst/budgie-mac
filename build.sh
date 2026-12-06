#!/bin/zsh
# Builds BudgieMac and installs it to ~/Applications/BudgieMac.app.
# Build products live in ~/Library/Developer/BudgieMac, outside the repo
# (and outside Dropbox or iCloud, which would try to sync them).
#
# Usage: ./build.sh            release build, install
#        ./build.sh --debug    debug build, install
#        ./build.sh --open     install, then quit the running copy and open the new one
#        ./build.sh --allow-adhoc   sign ad hoc: make no signing identity, even when sync is on
set -euo pipefail
# The SwiftUI and SwiftData macro plugins ship with Xcode, not the Command Line Tools.
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == */CommandLineTools && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
here=${0:A:h}
name="BudgieMac"
scratch="$HOME/Library/Developer/$name/build"
config=release
[[ " $* " == *" --debug "* ]] && config=debug
out=""
args=("$@")
for (( i = 1; i <= $#args; i++ )); do
  [[ "${args[i]}" == --out ]] && out="${args[i+1]:?--out needs a folder}"
done

# Sign with SIGN_IDENTITY when set (- for ad hoc), else your Apple Development
# certificate (Xcode > Settings > Accounts), else "BudgieMac Local Signing",
# which tools/make-signing-identity.sh makes the first time it's needed.
identity="${SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  identity=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 -o '"Apple Development: [^"]*"' | tr -d '"' || true)
fi
if [[ -z "$identity" ]] && security find-identity -p codesigning 2>/dev/null | grep -q '"BudgieMac Local Signing"'; then
  identity="BudgieMac Local Signing"
fi
# None yet: make one, so every build has the same signature and the Keychain
# keeps handing the sync token to the new build. --allow-adhoc skips this.
if [[ -z "$identity" && " $* " != *" --allow-adhoc "* ]]; then
  echo "No signing identity yet: making \"BudgieMac Local Signing\" in your login keychain (once)."
  if "$here/tools/make-signing-identity.sh" && security find-identity -p codesigning 2>/dev/null | grep -q '"BudgieMac Local Signing"'; then
    identity="BudgieMac Local Signing"
  else
    echo "Couldn't make a signing identity; signing ad hoc."
  fi
fi
[[ -n "$identity" ]] || identity=-
# S-070: once sync is on, the device token is in the Keychain, which only
# hands it to an app with the same signature. An ad-hoc signature changes
# with every build, so refuse it rather than make macOS ask for the login
# password after every rebuild. The app sets syncEnabled when you turn sync on.
sync_on="${BUDGIEMAC_SYNC_ON:-$(defaults read net.fairhursts.budgiemac syncEnabled 2>/dev/null || echo 0)}"
if [[ "$identity" == - && "$sync_on" == 1 && " $* " != *" --allow-adhoc "* ]]; then
  echo "Sync is on, so BudgieMac needs the same signature on every build, and there is no signing identity."
  echo "Run tools/make-signing-identity.sh once (or sign in to Xcode for an Apple Development certificate),"
  echo "or add --allow-adhoc and expect macOS to ask for your login password when the new build reads its sync token."
  exit 1
fi

swift build -c $config --package-path "$here" --scratch-path "$scratch" 2>&1 | grep -E "error|warning|Build complete" | grep -v "^\[" || true
bin="$scratch/$config/$name"
[[ -x "$bin" ]] || { echo "build failed"; exit 1; }
# swift build can report success while an edited file failed to compile. Catch that.
stale=$(find "$here/Sources" -name '*.swift' -newer "$bin" | head -1)
if [[ -n "$stale" ]]; then
  echo "build failed: binary is older than $stale"
  swift build -c $config --package-path "$here" --scratch-path "$scratch" 2>&1 | grep -E "error" | head -20
  exit 1
fi

dest="${out:-$HOME/Applications}"
app="$dest/$name.app"
mkdir -p "$dest"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/$name"
build="${BUILD_NUMBER:-$(git -C "$here" rev-list --count HEAD 2>/dev/null || date +%Y%m%d%H%M)}"
# S-073: the sync server this build uses, from SYNC_SERVER_URL (https only).
# Unset: the build has no sync, and Settings > Sync says so. Never hard-coded.
sync_server="${SYNC_SERVER_URL:-}"
if [[ -n "$sync_server" && "$sync_server" != https://* ]]; then
  echo "SYNC_SERVER_URL must start with https://"
  exit 1
fi
sed -e "s/__BUILD__/$build/" -e "s|__SYNC_SERVER__|${sync_server}|" "$here/Info.plist.in" > "$app/Contents/Info.plist"
# The icon: Icon/AppIcon.icon -> Resources/Assets.car + AppIcon.icns, rebuilt when it changed.
if [[ -d "$here/Icon/AppIcon.icon" ]]; then
  car="$here/Resources/Assets.car"
  if [[ ! -f "$car" || -n "$(find "$here/Icon/AppIcon.icon" -newer "$car" | head -1)" ]]; then
    "$here/tools/make_icon.sh"
  fi
  cp -X "$car" "$here/Resources/AppIcon.icns" "$app/Contents/Resources/"
fi
# S-058: the changelog the About panel links to.
cp -X "$here/CHANGELOG.md" "$app/Contents/Resources/"
xattr -cr "$app"
codesign --force --sign "$identity" "$app" 2>&1 | grep -v "replacing existing signature" || true
echo "$([[ -n $out ]] && echo built || echo installed) $app (signed: ${identity})"

if [[ -z "$out" && " $* " == *" --open "* ]]; then
  osascript -e "quit app \"$name\"" 2>/dev/null || true
  sleep 0.5
  open "$app"
fi

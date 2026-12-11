#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app_name="Desktop Dock Preview"
bundle_id="com.sd0116baka.desktop-dock-preview"
destination="/Applications/$app_name.app"
derived_data="$repo/build/DerivedData"
product="$derived_data/Build/Products/Debug/macos-dock-cc-v2.app"

if ! identity="$(git -C "$repo" config --local --get desktopdock.signingIdentity)" ||
   [[ -z "$identity" || "$identity" == "-" ]]; then
    echo "Set desktopdock.signingIdentity in this checkout to the Apple Development signing identity used for the installed fork." >&2
    exit 1
fi

designated_requirement() {
    codesign --display --requirements - "$1" 2>&1 | sed -n 's/^[# ]*designated => //p'
}

xcodebuild -project "$repo/macos-dock-cc-v2.xcodeproj" -scheme macos-dock-cc-v2 \
    -configuration Debug -derivedDataPath "$derived_data" -arch "$(uname -m)" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual build

stage_dir="$(mktemp -d /Applications/.desktop-dock-install.XXXXXX)"
trap 'rmdir "$stage_dir" 2>/dev/null || true' EXIT
staged="$stage_dir/$app_name.app"
ditto "$product" "$staged"

plist="$staged/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$bundle_id" "$plist"
plutil -replace CFBundleDisplayName -string "$app_name" "$plist"
plutil -replace CFBundleName -string "$app_name" "$plist"
plutil -replace SUEnableAutomaticChecks -bool false "$plist"
find "$staged/Contents/Resources" -name InfoPlist.strings -delete

codesign --force --sign "$identity" "$staged"
codesign --verify --strict "$staged"
new_requirement="$(designated_requirement "$staged")"
if [[ "$new_requirement" != *'anchor apple generic'* || "$new_requirement" != *"identifier \"$bundle_id\""* ]]; then
    echo "The staged app was not signed with the expected Apple signing identity and fork bundle identifier." >&2
    exit 1
fi

if [[ -e "$destination" ]]; then
    old_requirement="$(designated_requirement "$destination")"
    if [[ "$old_requirement" != cdhash\ * && "$old_requirement" != "$new_requirement" ]]; then
        echo "The signing requirement differs from the installed fork. The installed app was left in place." >&2
        exit 1
    fi

    pid="$(ps -axo pid=,comm= | awk -v app="$destination/Contents/MacOS/macos-dock-cc-v2" 'index($0, app) && !found { print $1; found = 1 }')"
    if [[ -n "$pid" ]]; then
        kill -TERM "$pid"
        for attempt in {1..30}; do
            if ! kill -0 "$pid" 2>/dev/null; then break; fi
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            echo "The installed fork is still running. Quit it before updating." >&2
            exit 1
        fi
    fi

    backup_root="$HOME/Library/Application Support/$app_name/Backups"
    mkdir -p "$backup_root"
    backup="$(mktemp -d "$backup_root/Fork-before-install.XXXXXX")/$app_name.app"
    mv "$destination" "$backup"
fi

if ! mv "$staged" "$destination"; then
    if [[ -n "${backup:-}" ]]; then mv "$backup" "$destination"; fi
    exit 1
fi

open -a "$destination"

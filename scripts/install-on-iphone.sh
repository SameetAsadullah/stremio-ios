#!/bin/bash
# Builds origin/main from a separate clean checkout and installs it over the app on each device.
# Usage: install-on-iphone.sh <device-id>[,<device-id>...] [days-left]
# With days-left, it skips each device whose installed build has more than that many days left.
# One build serves every device: the free profile holds all devices registered to the Apple ID.
# The launchd agent runs a copy in ~/Library/Application Support/stremio-ios, because launchd jobs
# cannot read ~/Documents without a privacy prompt. Run scripts/setup-auto-reinstall.sh after a change.
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# launchd sets no locale. devicectl then prints "?" in place of "•" and other non-ASCII text.
export LC_ALL=en_US.UTF-8

IFS=',' read -ra DEVICES <<< "${1:?usage: install-on-iphone.sh <device-id>[,<device-id>...] [days-left]}"
DAYS_LEFT="${2:-0}"
BUNDLE_ID="com.sameetasadullah.stremio"
REPO_URL="https://github.com/SameetAsadullah/stremio-ios.git"
BASE="$HOME/Library/Application Support/stremio-ios"
CHECKOUT="$BASE/checkout"
DERIVED="$BASE/DerivedData"
APP="$DERIVED/Build/Products/Debug-iphoneos/Stremio.app"
# Expiry of the build installed on a device, in seconds since 1970.
expires_file() { echo "$BASE/expires-$1"; }
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"

log() { echo "$(date '+%F %T') $1"; }
notify() { osascript -e "display notification \"$1\" with title \"Stremio reinstall\"" >/dev/null 2>&1 || true; }
fail() { log "FAILED: $1"; notify "Failed: $1"; exit 1; }
profile_field() { security cms -D -i "$1" 2>/dev/null | plutil -extract "$2" raw -o - - 2>/dev/null; }
profile_devices() { security cms -D -i "$1" 2>/dev/null | plutil -extract ProvisionedDevices json -o - - 2>/dev/null; }

# A free profile lasts 7 days from its creation and Xcode reuses it until then.
# Removing the cached one makes Xcode fetch a new profile, so each install gets 7 full days.
remove_cached_profile() {
    for profile in "$PROFILES"/*.mobileprovision; do
        [[ -f "$profile" ]] || continue
        [[ "$(profile_field "$profile" Name)" == "iOS Team Provisioning Profile: $BUNDLE_ID" ]] && rm -f "$profile"
    done
    return 0
}

build() {
    xcodebuild -project "$CHECKOUT/Stremio.xcodeproj" -scheme Stremio -configuration Debug \
        -destination "$1" -derivedDataPath "$DERIVED" -allowProvisioningUpdates "${@:2}" -quiet build
}

# Fails when the device cannot be reached, for example when it is locked and idle or on another
# network. The time limit stops a device that never answers, for example one without its
# developer disk image.
reachable() { xcrun devicectl --timeout 30 device info details --device "$1" >/dev/null 2>&1; }

device_name() {
    xcrun devicectl --timeout 30 device info details --device "$1" 2>/dev/null | sed -n 's/^ *• Device Name: //p' | head -1 | grep . || echo "$1"
}

# The agent runs every 30 minutes, so a device that cannot be reached is only logged. It notifies
# when the installed build has less than 6 hours left.
due=()
for device in "${DEVICES[@]}"; do
    file=$(expires_file "$device")
    hours_left=-1
    [[ -f "$file" ]] && hours_left=$(( ($(cat "$file") - $(date +%s)) / 3600 ))
    (( DAYS_LEFT > 0 && hours_left > DAYS_LEFT * 24 )) && continue
    if ! reachable "$device"; then
        log "$device: cannot be reached, skipped"
        if [[ -f "$file" ]] && (( hours_left < 6 )); then
            notify "$device: the app expires in $hours_left h. Unlock the phone on the same Wi-Fi as the Mac."
        fi
        continue
    fi
    due+=("$device")
done
(( ${#due[@]} > 0 )) || exit 0

log "start for ${due[*]}"
xcodebuild -checkFirstLaunchStatus || fail "Xcode needs its update to finish. Open Xcode once."

mkdir -p "$BASE"
[[ -d "$CHECKOUT/.git" ]] || git clone -q "$REPO_URL" "$CHECKOUT" || fail "git clone"
git -C "$CHECKOUT" fetch -q origin main || fail "git fetch"
git -C "$CHECKOUT" reset -q --hard origin/main
# Frameworks/ holds 1.3 GB of downloads. Keep it, and let bootstrap.sh fetch only what is missing.
git -C "$CHECKOUT" clean -qfdx -e Frameworks/
commit=$(git -C "$CHECKOUT" rev-parse --short HEAD)
"$CHECKOUT/scripts/bootstrap.sh" || fail "framework download"

(cd "$CHECKOUT" && xcodegen generate --quiet) || fail "xcodegen"
remove_cached_profile
# After a new sign-in, the team has no registered devices, and a build for any iPhone cannot
# register one. A build for the device itself registers it. Each registration needs a new profile,
# because Xcode skips registration while a cached one exists.
unregistered=()
if build "generic/platform=iOS"; then
    devices=$(profile_devices "$APP/embedded.mobileprovision")
    for device in "${due[@]}"; do
        [[ "$devices" == *"\"$device\""* ]] || unregistered+=("$device")
    done
else
    unregistered=("${due[@]}")
fi
if (( ${#unregistered[@]} > 0 )); then
    for device in "${unregistered[@]}"; do
        name=$(device_name "$device")
        log "$name: registering with the team"
        remove_cached_profile
        build "id=$device" -allowProvisioningDeviceRegistration \
            || fail "registration of $name. Is it unlocked and on the same Wi-Fi?"
    done
    remove_cached_profile
    build "generic/platform=iOS" || fail "build of $commit. Check the Apple ID in Xcode → Settings → Accounts."
fi
expiry=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$(profile_field "$APP/embedded.mobileprovision" ExpirationDate)" +%s) \
    || fail "could not read the profile expiry of $commit"
until_text=$(date -r "$expiry" '+%-d %b %H:%M')

# A device that is away or locked keeps its old build and is tried again on the next run.
failed=()
for device in "${due[@]}"; do
    name=$(device_name "$device")
    if xcrun devicectl device install app --device "$device" "$APP"; then
        echo "$expiry" > "$(expires_file "$device")"
        log "$name: installed $commit, runs until $until_text"
        notify "$name: installed $commit. It runs until $until_text."
    else
        failed+=("$name")
        log "FAILED: $name: install. Is the device on the same Wi-Fi and unlocked?"
        notify "$name: install failed. Is it on the same Wi-Fi and unlocked?"
    fi
done
(( ${#failed[@]} == 0 ))

#!/bin/sh
# Create a separate, provisioned development build. This does not launch it.
set -eu
if [ "$#" -ne 2 ]; then
    echo 'Usage: sh sign-probe.sh PROBE.provisionprofile "Apple Development: Your Name (...)"' >&2
    exit 2
fi
case "$2" in
    "Apple Development:"*) ;;
    *) echo 'Use an Apple Development identity.' >&2; exit 2 ;;
esac
tools_dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
bundle="$work/TrackpadProbe.app"
security cms -D -i "$1" -o "$work/profile.plist"
read_value() { /usr/libexec/PlistBuddy -c "Print :Entitlements:$1" "$work/profile.plist"; }
if [ "$(read_value com.apple.developer.hid.virtual.device)" != true ]; then
    echo 'The provisioning profile must grant the virtual HID device capability.' >&2
    exit 1
fi
app_id=$(read_value com.apple.application-identifier)
team_id=$(read_value com.apple.developer.team-identifier)
bundle_id=${app_id#*.}
case "$bundle_id" in
    *\**|dev.hideden.jika-mac|dev.hideden.jika-mac.dev)
        echo 'Use an explicit, dedicated probe app ID.' >&2; exit 1 ;;
esac

mkdir -p "$bundle/Contents/MacOS"
info="$bundle/Contents/Info.plist"
plutil -create xml1 "$info"
plutil -insert CFBundleIdentifier -string "$bundle_id" "$info"
plutil -insert CFBundleExecutable -string TrackpadProbe "$info"
plutil -insert CFBundlePackageType -string APPL "$info"
plutil -insert CFBundleVersion -string 1 "$info"
plutil -insert CFBundleShortVersionString -string 1.0 "$info"
entitlements="$work/probe.entitlements"
plutil -create xml1 "$entitlements"
plutil -insert 'com\.apple\.application-identifier' -string "$app_id" "$entitlements"
plutil -insert 'com\.apple\.developer\.team-identifier' -string "$team_id" "$entitlements"
plutil -insert 'com\.apple\.developer\.hid\.virtual\.device' -bool YES "$entitlements"
cp "$1" "$bundle/Contents/embedded.provisionprofile"
xcrun swiftc -D DEBUG -D JIKA_EXPERIMENTAL_TRACKPAD "$tools_dir/../../JIKA/MacVirtualTrackpad.swift" \
    "$tools_dir/Probe.swift" -o "$bundle/Contents/MacOS/TrackpadProbe"
codesign --sign "$2" --entitlements "$entitlements" "$bundle"
codesign --verify --strict "$bundle"
echo "$bundle/Contents/MacOS/TrackpadProbe"

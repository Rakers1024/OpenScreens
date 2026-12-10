#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p dist
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mac_app=build/macOS/Build/Products/Release/OpenScreens.app
ios_app=build/iOS/Build/Products/Release-iphoneos/OpenScreens.app

minimum_version() {
    xcrun vtool -show-build "$1" | awk -v platform="$2" '
        $1 == "platform" { matching = ($2 == platform) }
        matching && $1 == "minos" { print $2 }
    '
}

test "$(lipo -archs "$mac_app/Contents/MacOS/OpenScreens")" = arm64
test "$(minimum_version "$mac_app/Contents/MacOS/OpenScreens" MACOS)" = 15.0
test "$(lipo -archs "$ios_app/OpenScreens")" = arm64
test "$(minimum_version "$ios_app/OpenScreens" IOS)" = 17.0

mkdir -p "$work/dmg" "$work/ipa/Payload"
ditto "$mac_app" "$work/dmg/OpenScreens.app"
# This compatibility build has no Sparkle feed or distribution signing keys.
plist="$work/dmg/OpenScreens.app/Contents/Info.plist"
for key in SUFeedURL SUPublicEDKey SUEnableAutomaticChecks SURequireSignedFeed SUScheduledCheckInterval SUVerifyUpdateBeforeExtraction; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$plist"
done
codesign --force --sign - "$work/dmg/OpenScreens.app"
codesign --verify --deep --strict "$work/dmg/OpenScreens.app"
ln -s /Applications "$work/dmg/Applications"
hdiutil create -ov -volname OpenScreens -srcfolder "$work/dmg" -format UDZO dist/OpenScreens-macOS-arm64.dmg
hdiutil verify dist/OpenScreens-macOS-arm64.dmg

ditto "$ios_app" "$work/ipa/Payload/OpenScreens.app"
output="$PWD/dist/OpenScreens-iOS-arm64.ipa"
(cd "$work/ipa" && zip -qry "$output" Payload)
unzip -tq "$output"

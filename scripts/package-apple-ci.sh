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

verify_binary() {
    local binary=$1 platform=$2 expected_minimum=$3
    local architecture minimum
    architecture=$(lipo -archs "$binary")
    minimum=$(minimum_version "$binary" "$platform")
    echo "$binary ($platform): $architecture, minimum $minimum"
    test "$architecture" = arm64
    test "$minimum" = "$expected_minimum"
}

verify_binary "$mac_app/Contents/MacOS/OpenScreens" MACOS 13.0
verify_binary "$ios_app/OpenScreens" IOS 17.0

mkdir -p "$work/dmg" "$work/ipa/Payload"
ditto "$mac_app" "$work/dmg/OpenScreens.app"
# This compatibility build has no Sparkle feed or distribution signing keys.
plist="$work/dmg/OpenScreens.app/Contents/Info.plist"
for key in SUFeedURL SUPublicEDKey SUEnableAutomaticChecks SURequireSignedFeed SUScheduledCheckInterval SUVerifyUpdateBeforeExtraction; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$plist"
done
# Xcode strips Sparkle's headers from the embedded framework.
codesign --force --sign - "$work/dmg/OpenScreens.app/Contents/Frameworks/Sparkle.framework"
codesign --force --sign - "$work/dmg/OpenScreens.app"
codesign --verify --deep --strict "$work/dmg/OpenScreens.app"
ln -s /Applications "$work/dmg/Applications"
hdiutil create -ov -volname OpenScreens -srcfolder "$work/dmg" -format UDZO dist/OpenScreens-macOS-arm64.dmg
hdiutil verify dist/OpenScreens-macOS-arm64.dmg

ditto "$ios_app" "$work/ipa/Payload/OpenScreens.app"
output="$PWD/dist/OpenScreens-iOS-arm64.ipa"
(cd "$work/ipa" && zip -qry "$output" Payload)
unzip -tq "$output"

#!/bin/bash
set -euo pipefail
plist=build/Tidalock.app/Contents/Info.plist
version=${1:?Missing version}
feed=appcast.xml
if [[ "$version" == *-beta.* ]]; then feed=appcast_beta.xml; fi
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "${GITHUB_RUN_NUMBER:?}" "$plist"
plutil -insert SUPublicEDKey -string "$(cat Release/PublicKey)" "$plist"
plutil -insert SUFeedURL -string "https://raw.githubusercontent.com/amebalabs/tidalock/main/docs/$feed" "$plist"
plutil -insert SURequireSignedFeed -bool YES "$plist"
plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$plist"
plutil -insert SUEnableAutomaticChecks -bool YES "$plist"
plutil -insert SUSendsSystemProfile -bool NO "$plist"
plutil -lint "$plist"
lipo -verify_arch arm64 build/Tidalock.app/Contents/MacOS/Tidalock

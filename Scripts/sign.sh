#!/bin/bash
# Sign the nested programs before the framework and the app that embed them.
set -euo pipefail
app=${1:?Expected an app bundle}
identity=${2:?Specify a signing identity or - for a development build}
framework="$app/Contents/Frameworks/Sparkle.framework"
version="$framework/Versions/B"
flags=(--force --sign "$identity")
if [[ "$identity" == - || ${3:-} == development ]]; then
  flags+=(--timestamp=none)
else
  flags+=(--options runtime --timestamp)
fi
for target in "$version"/XPCServices/{Installer,Downloader}.xpc \
  "$version/Autoupdate" "$version/Updater.app" "$framework" "$app"; do
  codesign "${flags[@]}" "$target"
done
codesign --verify --deep --strict "$app"

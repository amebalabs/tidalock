#!/bin/bash
set -euo pipefail
credentials=(--apple-id "${APPLE_ID:?}" --password "${APPLE_APP_SPECIFIC_PASSWORD:?}" --team-id "${TEAM_ID:?}")
unset APPLE_ID APPLE_APP_SPECIFIC_PASSWORD TEAM_ID
xcrun notarytool submit build/signed.zip "${credentials[@]}" --wait --timeout 45m \
  --output-format json > build/submission.json
id=$(plutil -extract id raw build/submission.json)
status=$(plutil -extract status raw build/submission.json)
echo "Apple notarization $id $status"
if [[ $status != Accepted ]]; then
  xcrun notarytool log "$id" "${credentials[@]}" || true
  exit 1
fi
app=build/Tidalock.app
ditto -x -k build/signed.zip build
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict --deep "$app"
syspolicy_check distribution "$app"
mkdir -p dist
ditto -c -k --keepParent "$app" dist/Tidalock.zip
(cd dist && shasum -a 256 Tidalock.zip > SHA256SUMS)

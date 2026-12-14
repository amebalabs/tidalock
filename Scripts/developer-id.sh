#!/bin/bash
set -euo pipefail
app=build/Tidalock.app
[[ ${TEAM_ID:?} =~ ^[A-Z0-9]{10}$ ]]
identity=$(security find-identity -v -p codesigning signing_temp.keychain |
  awk -v team="($TEAM_ID)" '/Developer ID Application:/ && index($0, team) {print $2}')
if ! [[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]; then
  echo "Expected one Developer ID Application identity for this team" >&2
  exit 1
fi
bash Scripts/sign.sh "$app" "$identity"
codesign --verify --strict -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM_ID\" and identifier \"com.melonamin.tidalock\"" "$app"
ditto -c -k --keepParent "$app" build/signed.zip

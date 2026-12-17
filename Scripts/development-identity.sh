#!/bin/bash
# Only use local Apple Development identities. Developer ID is selected
# separately in the release workflow after the build job has finished.
set -euo pipefail
requested=${TIDALOCK_SIGN_IDENTITY:-}
if [[ ${GITHUB_ACTIONS:-} == true || "$requested" == - ]]; then
  echo -
  exit 0
fi

# Resolve by fingerprint so duplicate names and Keychain ordering don't
# change which certificate signs the next build.
identities=$(security find-identity -v -p codesigning |
  awk '$1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ &&
       $3 == "\"Apple" && $4 == "Development:" {print toupper($2)}' |
  LC_ALL=C sort -u)

if [[ -n "$requested" ]]; then
  requested=$(printf '%s' "$requested" | tr '[:lower:]' '[:upper:]')
  if ! [[ "$requested" =~ ^[A-F0-9]{40}$ ]] || ! grep -Fxq "$requested" <<< "$identities"; then
    echo "TIDALOCK_SIGN_IDENTITY must be a valid Apple Development SHA-1 fingerprint or - for ad hoc signing." >&2
    exit 1
  fi
  identities=$requested
elif [[ -z "$identities" ]]; then
  echo "No Apple Development identity found. Ad hoc builds can prompt for Keychain access after changes." >&2
  echo -
  exit 0
fi

# find-identity -v and codesign --verify can both accept revoked certificates.
# Match each identity to its public leaf, then check revocation before signing.
tmp=$(mktemp -d "${TMPDIR:-.}/tidalock-certs.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
security find-certificate -a -c "Apple Development:" -Z -p |
  awk -v dir="$tmp" '
    /^SHA-1 hash: / && length($3) == 40 && $3 ~ /^[[:xdigit:]]+$/ {file = dir "/" toupper($3) ".pem"}
    /^-----BEGIN CERTIFICATE-----/ {writing = (file != "")}
    writing {print > file}
    /^-----END CERTIFICATE-----/ && writing {close(file); file = ""; writing = 0}
  '

while read -r identity; do
  cert="$tmp/$identity.pem"
  if [[ -s "$cert" ]] && security verify-cert -q -p codeSign -R ocsp -R require -c "$cert"; then
    if [[ "$identities" != "$identity" ]]; then
      echo "Multiple Apple Development identities found. Using $identity. Set TIDALOCK_SIGN_IDENTITY to choose another." >&2
    fi
    echo "$identity"
    exit 0
  fi
  echo "Skipping Apple Development identity ${identity:0:8}… that failed certificate verification." >&2
done <<< "$identities"

echo "No selected Apple Development certificate passed revocation checks. Check network access or renew the certificate in Xcode." >&2
exit 1

#!/bin/bash
# Exercise the real Makefile selection and signing commands without access
# to the developer's Keychain or any private keys.
set -euo pipefail
tmp=$(mktemp -d "${TMPDIR:-.}/tidalock-sign-test.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/Scripts"
cp Makefile AudioInput.entitlements "$tmp"
cp Scripts/{development-identity,sign}.sh "$tmp/Scripts/"
cd "$tmp"
unset GITHUB_ACTIONS TIDALOCK_SIGN_IDENTITY MAKEFLAGS MAKEOVERRIDES
export PATH="$PWD:$PATH"

cat > security <<'STUB'
#!/bin/bash
case "$*" in
  "find-identity -v -p codesigning") cat identities ;;
  "find-certificate -a -c Apple Development: -Z -p") cat certs ;;
  "verify-cert -q -p codeSign -R ocsp -R require -c "*)
    cert=${!#}
    id=$(basename "$cert" .pem)
    grep -Fxq "$id" "$cert" && ! grep -Fxq "$id" rejected ;;
  *) exit 1 ;;
esac
STUB
cat > codesign <<'STUB'
#!/bin/bash
echo "$*" >> calls
STUB
chmod +x security codesign

first=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
second=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
release=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC
stamp=build/development-identity
echo "  1) $release \"Developer ID Application: Example (TEAM)\"" > identities
make -s "$stamp" 2>message
[[ $(cat "$stamp") == - ]]
grep -q 'Ad hoc' message

cat >> identities <<EOF
  2) $second "Apple Development: Example (TEAM)"
  3) $first "Apple Development: Example (TEAM)"
  4) $first "Apple Development: Example (TEAM)"
     4 valid identities found
EOF
for id in "$second" "$first"; do
  printf 'SHA-1 hash: %s\n-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "$id" "$id"
done > certs
touch rejected
make -s "$stamp" 2>message
[[ $(cat "$stamp") == "$first" ]]
touch -t 200001010000 "$stamp"
touch reference
make -s "$stamp" 2>message
[[ "$stamp" -ot reference ]]
echo "$first" > rejected
make -s "$stamp" 2>message
[[ $(cat "$stamp") == "$second" ]]
if make -s "$stamp" TIDALOCK_SIGN_IDENTITY="$first" 2>message; then exit 1; fi
grep -q 'revocation checks' message
echo "$second" >> rejected
if make -s "$stamp" 2>message; then exit 1; fi
grep -q 'revocation checks' message
[[ $(cat "$stamp") == "$second" ]]
: > rejected
make -s "$stamp" TIDALOCK_SIGN_IDENTITY="$second"
[[ $(cat "$stamp") == "$second" ]]
if make -s "$stamp" TIDALOCK_SIGN_IDENTITY="$release" 2>message; then exit 1; fi
grep -q 'valid Apple Development' message
rm identities
if make -s "$stamp" 2>message; then exit 1; fi
[[ $(cat "$stamp") == "$second" ]]
make -s "$stamp" TIDALOCK_SIGN_IDENTITY=-
[[ $(cat "$stamp") == - ]]
[[ $(GITHUB_ACTIONS=true bash Scripts/development-identity.sh) == - ]]

bash Scripts/sign.sh Tidalock.app "$first" development
[[ $(grep -c -- "--sign $first --timestamp=none " calls) == 7 ]]
grep -Fxq -- "--verify --deep --strict Tidalock.app" calls
bash Scripts/sign.sh Tidalock.app "$release"
[[ $(grep -c -- "--sign $release --options runtime --timestamp " calls) == 7 ]]
grep -Fq -- '--entitlements AudioInput.entitlements Tidalock.app' calls
grep -Fq -- 'Tidalock.app/Contents/PlugIns/TidalockMicrophone.driver' calls
echo "PASS local identity selection, revocation checks, incremental builds and release signing flags"

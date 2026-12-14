#!/bin/bash
# Generate a single-item feed. The private seed only enters the
# Sparkle signing tool through stdin. Do not enable shell tracing here.
set -euo pipefail
directory=${1:?Expected a release directory}
info=${2:?Expected the signed bundle plist}
url=${3:?Expected archive URL}
archive="$directory/Tidalock.zip"
feed="$directory/appcast.xml"
sign_update() {
  printf '%s' "${SPARKLE_PRIVATE_KEY:?Missing update signing seed}" | base64 -D |
    env -u SPARKLE_PRIVATE_KEY build/sparkle/bin/sign_update --ed-key-file - "$@"
}
version=$(plutil -extract CFBundleShortVersionString raw "$info")
build=$(plutil -extract CFBundleVersion raw "$info")
os=$(plutil -extract LSMinimumSystemVersion raw "$info")
identifier=$(plutil -extract CFBundleIdentifier raw "$info")
signature=$(sign_update -p "$archive")
bytes=$(stat -f %z "$archive")
cat >"$feed" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Tidalock</title>
    <sparkle:bundleIdentifier>$identifier</sparkle:bundleIdentifier>
    <item>
      <title>Tidalock $version</title>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$os</sparkle:minimumSystemVersion>
      <enclosure url="$url" length="$bytes" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
sign_update --disable-signing-warning "$feed"
sign_update --verify "$feed"
sign_update --verify "$archive" "$signature"

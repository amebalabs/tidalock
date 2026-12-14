#!/bin/bash
# Download the official binary once. Do not extract or run unverified code.
set -euo pipefail
version=2.10.1
sha=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
mkdir -p build
tmp=$(mktemp -d build/dependency.XXXXXXXX)
trap 'rm -r "$tmp"' EXIT
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 3 \
  "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" \
  -o "$tmp/package.tar.xz"
echo "$sha  $tmp/package.tar.xz" | shasum -a 256 --check
mkdir "$tmp/sparkle"
tar -xf "$tmp/package.tar.xz" -C "$tmp/sparkle" ./Sparkle.framework ./bin ./LICENSE
test -x "$tmp/sparkle/bin/sign_update"
test -f "$tmp/sparkle/Sparkle.framework/Sparkle"
if test -e build/sparkle; then mv build/sparkle "$tmp/old"; fi
mv "$tmp/sparkle" build/sparkle
touch build/sparkle/.verified

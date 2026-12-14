#!/bin/bash
set -euo pipefail
tag=${GITHUB_REF_NAME:?}
version=$(ruby Scripts/version.rb "$tag" "$GITHUB_RUN_NUMBER" main)
notes="docs/release-notes/$tag.md"
(cd dist && shasum -a 256 -c SHA256SUMS)
args=()
if [[ "$version" == *-beta.* ]]; then
  args+=(--prerelease)
else
  cp dist/appcast.xml main/docs/appcast.xml
  mkdir -p main/Casks
  cat > main/Casks/tidalock.rb <<CASK
cask "tidalock" do
  version "$version"
  sha256 "$(awk '{print $1}' dist/SHA256SUMS)"

  url "https://github.com/amebalabs/tidalock/releases/download/v#{version}/Tidalock.zip"
  name "Tidalock"
  desc "Share desktops over Thunderbolt between Macs and Omarchy"
  homepage "https://github.com/amebalabs/tidalock"

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "Tidalock.app"
end
CASK
  git -C main add Casks/tidalock.rb docs/appcast.xml
fi
cp dist/appcast.xml main/docs/appcast_beta.xml
{
  printf '## %s\n\n' "$tag"
  cat "$notes"
  printf '\n\n'
  if [[ -f main/CHANGELOG.md ]]; then cat main/CHANGELOG.md; fi
} > dist/CHANGELOG.md
mv dist/CHANGELOG.md main/CHANGELOG.md
git -C main add docs/appcast_beta.xml CHANGELOG.md
git -C main -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' commit -m "docs: publish Tidalock $tag"
# Never advertise an update until its archive is available.
gh release create "$tag" --verify-tag --title "Tidalock $version" --notes-file "$notes" \
  "${args[@]}" dist/Tidalock.zip dist/SHA256SUMS dist/appcast.xml
git -C main push origin HEAD:main

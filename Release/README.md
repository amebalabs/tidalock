# macOS releases

GitHub Actions builds use ad hoc signing until the dedicated Developer ID signing job. [Local builds](../README.md#build-on-macos) use Apple Development signing when available. Sparkle runs only when the release pipeline adds the update feed and public key.

## Test the signing pipeline

Run **Build and Release** on **main** from GitHub Actions. This builds a test version, signs the app with Developer ID, submits it to Apple, staples the ticket and signs the Sparkle feed. The workflow verifies the signatures against the checked-in public key. It does not publish a GitHub release or change the feeds. The signed test build uses the beta feed. Anyone with read access to the repository and a GitHub login can download the artifacts.

The organization supplies `CERTIFICATES_P12` (base64), `CERTIFICATES_P12_PASSWORD`, `TEAM_ID`, `APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD` and `SPARKLE_PRIVATE_KEY` (base64 of the exported Sparkle key file). The public key in this directory matches the organization’s existing TRex signing key. Do not replace it without planning a key rotation for installed clients.

## Publish

1. Commit nonempty notes in `docs/release-notes/vX.Y.Z.md` or `docs/release-notes/vX.Y.Z-beta.N.md` and merge them into main. Wait for the checks to pass.
2. Tag that commit with the matching version, including the leading v, then push the tag. Only tag reviewed commits on main. The GitHub Actions run number supplies the build number.
3. Verify the GitHub release and the update commit on main. Each release includes Tidalock.zip, SHA256SUMS and a signed appcast. Beta tags create prereleases and update only the beta feed. Stable releases update both feeds and the Homebrew cask. The version and build must advance beyond both feeds.
4. For stable releases, copy `Casks/tidalock.rb` into the [Homebrew tap](https://github.com/melonamin/homebrew-formulae), push it, then run `brew update` and verify with `brew fetch --cask --os=sonoma --arch=arm melonamin/formulae/tidalock`. Homebrew 6 and later refuses to load a cask from an untrusted tap. If it does, run `brew trust --cask melonamin/formulae/tidalock` once on that Mac and fetch again.

The updater reads signed XML from the repository’s raw main branch. GitHub Pages is optional. If publication succeeds but the feed push fails, recover the signed appcast from the published release and reconcile main before tagging again. Never replace a published ZIP with different bytes.

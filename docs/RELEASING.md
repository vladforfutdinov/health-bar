# Releasing HealthBar

A release is a git tag `vX.Y.Z`. Pushing it runs `.github/workflows/build.yml`: `swift test`, build, Developer ID signing (Hardened Runtime), notarization, stapling, a GitHub Release with `HealthBar.dmg` + `HealthBar.zip`, the Sparkle appcast on `gh-pages`, and the Homebrew cask bump.

Manual `workflow_dispatch` runs without `release` build ad-hoc, skip notarization and need no secrets; the result is an Actions artifact. Pushes to `main` and PRs run nothing: run `swift test` locally.

## One-time: repository secrets

`scripts/setup-github.sh` does all of this section but creating the Sparkle key: creates the tap repo, the environment, the tag ruleset and the tap deploy key, takes the Sparkle key from the login keychain (account `healthbar`; it stops if that key is not the one in `build.yml`), all into the environment `release`. The Developer ID and notarization secrets are set by hand; it names the missing ones. Push `build.yml` first, run the script before the next tag. Idempotent; `FORCE=1` re-creates the Sparkle and tap secrets. The manual steps below are the fallback.

Settings, Environments, `release`, **Environment secrets**. Never repository-wide: any workflow on any branch could read them there. The environment takes runs from `v*` tags and `main` only, and each waits for the owner's approval. A ruleset keeps `v*` tags from being moved or deleted.

### Developer ID certificate

1. Create a **Developer ID Application** certificate (Xcode or developer.apple.com); keep its private key in the login keychain.
2. Export it from Keychain Access as `.p12` with a password.
3. `base64 -i DeveloperID.p12 | pbcopy`
   - `DEVELOPER_ID_CERT_P12_BASE64`: that base64
   - `DEVELOPER_ID_CERT_PASSWORD`: the export password

### App Store Connect API key (notarytool)

1. App Store Connect, Users and Access, Integrations: generate a key with the **Developer** role; download the `.p8` (once).
2. `base64 -i AuthKey_XXXXXXXXXX.p8 | pbcopy`
   - `AC_API_KEY_ID`: Key ID
   - `AC_API_ISSUER_ID`: Issuer ID (UUID)
   - `AC_API_KEY_P8_BASE64`: that base64

### Sparkle EdDSA key

Generate a key pair dedicated to HealthBar (never reuse another app's). Installed apps accept only updates signed with the public key they embed, so losing or replacing the key strands existing installs.

```sh
WITH_SPARKLE=1 HEALTHBAR_FEED_URL=https://healthbar.forfutdinov.com/appcast.xml HEALTHBAR_SU_PUBLIC_KEY=x ./scripts/build.sh   # fetches the Sparkle tools into .sparkle/
. scripts/sparkle.env
.sparkle/$SPARKLE_VERSION/bin/generate_keys --account healthbar                          # creates the pair, prints the PUBLIC key
.sparkle/$SPARKLE_VERSION/bin/generate_keys --account healthbar -x sparkle_private.key   # exports the private key; the file contents are the secret
```

- `HEALTHBAR_SU_PUBLIC_KEY` in `build.yml`: the public key (also in `scripts/identity.env` for local Sparkle builds).
- Secret `SPARKLE_ED_PRIVATE_KEY`: contents of `sparkle_private.key`. Delete the file afterwards.

### Homebrew tap

Create the public repo `vladforfutdinov/homebrew-healthbar` and add a write **deploy key** to it; the private key is the secret `TAP_DEPLOY_KEY`. CI renders `packaging/homebrew/healthbar.rb.tmpl` (version + DMG sha256) into `Casks/healthbar.rb` and pushes it. If `TAP_DEPLOY_KEY` is unset the tap bump is skipped. Users install with:

```sh
brew install --cask vladforfutdinov/healthbar/healthbar
```

## Identity

Bundle id, name, feed URL, Sparkle public key and tap are in `env:` of `.github/workflows/build.yml`, not in repository variables: any collaborator could change those unseen, and every shipped copy trusts the feed URL and the key.

`build.sh` fails a Sparkle release build when the feed URL or key is missing. For local builds with the same identity copy `scripts/identity.env.example` to `scripts/identity.env` (gitignored); environment variables win over it.

## Appcast hosting

The `gh-pages` branch holds the site (`index.html`, `privacy.html`, `terms.html`, `style.css`) and `appcast.xml`; CI creates the branch on the first release and only touches `appcast.xml`. `https://healthbar.forfutdinov.com/` is the Cloudflare Worker in `packaging/feed-worker/`, which proxies the branch from raw.githubusercontent.com (60 s cache); deploy changes with `cd packaging/feed-worker && wrangler deploy`. After publishing, CI waits up to 10 minutes for the feed to list the new version and fails the release otherwise. The appcast and the cask follow only the latest release. The feed is signed with the Sparkle key and the app refuses one that is not (`SURequireSignedFeed`). After 20 days of refusals Sparkle shows updates again, without notes and with the archive still checked, by its own signature or the Developer ID team: the way out if a bad feed was published. After any edit of `appcast.xml` by hand sign it again, from `main` with the Sparkle tools fetched (`HEALTHBAR_DEV=1 WITH_SPARKLE=1 scripts/build.sh`):

```sh
. scripts/sparkle.env
git worktree add ../hb-pages gh-pages
.sparkle/$SPARKLE_VERSION/bin/sign_update --account healthbar ../hb-pages/appcast.xml
.sparkle/$SPARKLE_VERSION/bin/sign_update --verify --account healthbar ../hb-pages/appcast.xml
```

## Release notes

Optional `docs/release-notes/vX.Y.Z.md`, committed before the tag, is prepended to the GitHub Release body and rendered through the GitHub `/markdown` API into `HealthBar.html`, which `generate_appcast` embeds as the item description shown in the Sparkle update window. No file: auto-generated notes only.

## App icon

The build copies `Resources/AppIcon.icns` into the bundle and sets `CFBundleIconFile`. The `.icns` is generated from `design/g2.svg`; after editing the SVG run `scripts/make-icon.sh` (needs Inkscape) and commit both.

## Cutting a release

```sh
git tag vX.Y.Z
git push origin vX.Y.Z
```

The `test` job refuses a tag that is not `vX.Y.Z` on a commit of `main`, so push `main` first, and writes the commit to the run's summary. The `build` job waits for approval: open the run, Review deployments, `release`, Approve. A pushed tag can't be moved or deleted: if the run fails for the code, fix it and tag the next version; `gh run rerun ID --failed` is for outages. Watch: `gh run watch`. Verify: `gh release view vX.Y.Z`. Rebuild an existing release from its tag (files replaced, notes kept):

```sh
gh workflow run build.yml --ref main -f release=vX.Y.Z
```

## Local signed build (optional)

```sh
SIGN_IDENTITY="Developer ID Application: NAME (TEAMID)" ./scripts/build.sh
ditto -c -k --keepParent dist/HealthBar.app notarize.zip
AC_API_KEY_PATH=AuthKey.p8 AC_API_KEY_ID=... AC_API_ISSUER_ID=... ./scripts/notarize.sh notarize.zip dist/HealthBar.app
./scripts/make-dmg.sh
```

Without `SIGN_IDENTITY` the app is ad-hoc signed: fine for development, not for distribution. `./scripts/build.sh` alone builds `dist/HealthBar (dev).app`; `HEALTHBAR_RELEASE=1` builds `dist/HealthBar.app`.

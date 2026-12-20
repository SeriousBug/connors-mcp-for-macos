# Connor's MCP for MacOS

A standalone macOS app that exposes a local MCP server (`cmm-computer-use`) so approved AI agents can control apps on your Mac with explicit consent, visible actions, pausable full takeover, and an emergency stop shortcut.

- MCP endpoint: `http://127.0.0.1:11891/mcp` (configurable in Settings)
- OAuth discovery: `http://127.0.0.1:11891/.well-known/oauth-protected-resource`
- License: [MIT](LICENSE)

## Safety model

- The MCP server binds to `127.0.0.1` only and uses an OAuth approval flow (PKCE S256, dynamic client registration, rotating refresh tokens).
- The first time a client uses an app, an overlay asks you to allow that client to control that app. Sensitive apps (Terminal, password managers, System Settings, and similar) require an extra confirmation.
- App access grants live in memory only and are cleared when the app quits, when you stop the server, or when you revoke them. OAuth connection tokens are persisted so approved clients can reconnect; revoke them under Connections.
- Full computer takeover (real mouse and keyboard) asks for separate approval. Moving the mouse or pressing a key pauses takeover and asks whether to keep going or stop.
- Press `⌘Esc` (configurable in Settings) to immediately cut off all computer control, end takeover, and revoke app grants.
- Accessibility trees are scanned before an agent reads them: well-known secrets shown as plain text (API keys, tokens, and private keys per the GitLeaks ruleset; payment card numbers verified by checksum and brand; US social security numbers verified against SSA numbering rules) are replaced with `[hidden: …]` placeholders, with a summary line listing what was redacted.

## Secret patterns

`Sources/Connors/SecretPatternsGenerated.swift` is generated at build time from the MIT-licensed GitLeaks rule configuration vendored under `vendor/secrets/`, by `Tools/SecretPatternsGen`:

```sh
./scripts/generate_secret_patterns.sh
```

The generated file is committed; CI regenerates it and fails if the committed copy is stale. `vendor/secrets/README.md` documents the sources, the licensing decisions (TruffleHog's AGPL rules are deliberately excluded), and the normalization from Go regex syntax to ICU. Card and SSN detection is implemented natively in `Sources/Connors/SecretScanner.swift`. See `Tests/ConnorsTests/SecretScannerTests.swift` for the behavior contract.

## Build

Requires macOS 15+, Swift 6.2 toolchain, and Xcode command line tools.

```sh
./scripts/build.sh
open "build/Connor's MCP for MacOS.app"
```

The development build signs with your local Developer ID or Apple Development identity when available, falling back to ad-hoc signing. A stable signing identity keeps macOS TCC permission grants (Accessibility, Screen Recording, Input Monitoring) across rebuilds.

## Release (Developer ID + notarization + Sparkle)

One-time setup of a `notarytool` keychain profile (use an app-specific password from your Apple ID):

```sh
xcrun notarytool store-credentials connors-notary \
  --apple-id "<your Apple ID>" \
  --team-id 63QQLP356Q \
  --password "<app-specific password>"
```

Then create a signed, hardened-runtime, notarized, stapled release, a notarized installer DMG, and the Sparkle appcast:

```sh
./scripts/release.sh
```

Artifacts are written to `dist/` (the notarized app zip, notarized `Connors-MCP-<version>.dmg`, and `dist/updates/appcast.xml`). To also create or update the GitHub release (tag `v<version>`) and upload the zip, DMG, deltas, and appcast:

```sh
./scripts/release.sh --publish
```

Bump `CFBundleShortVersionString` / `CFBundleVersion` in `Resources/Info.plist` (or pass `APP_VERSION=… APP_BUILD=…`) for each release. `scripts/release.sh` uses the Sparkle EdDSA key stored in your login keychain by Sparkle's `generate_keys` tool; the matching public key is embedded in `Resources/Info.plist` as `SUPublicEDKey`. Set `SPARKLE_PRIVATE_KEY_FILE=<path-to-PEM>` to sign with a key file instead of the keychain (this is what CI does).

## GitHub Actions

- **CI** (`.github/workflows/ci.yml`): builds and tests on every push to `main` and on pull requests. CI builds are ad-hoc signed (no Developer ID) and are not notarized.
- **Release** (`.github/workflows/release.yml`): builds, signs with Developer ID, notarizes, staples, builds the DMG, generates the signed Sparkle appcast, and publishes a GitHub release with the zip, DMG, deltas, and `appcast.xml` as assets.

Trigger a release either by pushing a tag matching the Info.plist version:

```sh
git tag v0.1.1 && git push origin v0.1.1
```

or manually via **Actions → Release → Run workflow** (optionally with `dry_run` checked to build and notarize without publishing). Manual runs publish whatever version is currently in `Resources/Info.plist` and create the tag for you.

The release job requires these secrets on the **`release` environment** (Settings → Secrets and variables → Actions → Environments → release):

| Secret | What it is |
| --- | --- |
| `CODESIGN_CERTIFICATE_BASE64` | Base64 of a `.p12` containing your **Developer ID Application** certificate and private key |
| `CODESIGN_CERTIFICATE_PASSWORD` | Password protecting that `.p12` |
| `APPLE_ID` | Your Apple ID email |
| `APP_SPECIFIC_PASSWORD` | App-specific password for notarization (Apple ID → Sign-In and Security) |
| `SPARKLE_PRIVATE_KEY_BASE64` | Base64 of your Sparkle EdDSA private key PEM (the key matching `SUPublicEDKey`) |

To produce the two base64 values on your Mac:

```sh
# 1. Export a Developer ID .p12 from Keychain Access (right-click the Developer ID
#    Application certificate under "My Certificates" → Export), then:
base64 -i "Developer ID Application (your name).p12" | pbcopy

# 2. Export the Sparkle EdDSA private key:
.build/artifacts/sparkle/Sparkle/bin/generate_keys -x sparkle_ed_private_key.pem
base64 -i sparkle_ed_private_key.pem | pbcopy
rm sparkle_ed_private_key.pem
```

Optional: instead of `APPLE_ID` / `APP_SPECIFIC_PASSWORD`, you can use an App Store Connect API key for notarization by setting `NOTARIZE_API_KEY_BASE64` (base64 of the `.p8` key), `NOTARIZE_API_KEY_ID`, and `NOTARIZE_API_KEY_ISSUER`.

## Updates

Sparkle checks for updates using `SUFeedURL` in `Resources/Info.plist`:

`https://github.com/SeriousBug/connors-mcp-for-macos/releases/latest/download/appcast.xml`

Use **Check for Updates…** in the app menu or status menu.

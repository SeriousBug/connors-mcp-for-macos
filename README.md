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

Bump `CFBundleShortVersionString` / `CFBundleVersion` in `Resources/Info.plist` (or pass `APP_VERSION=… APP_BUILD=…`) for each release. `scripts/release.sh` uses the Sparkle EdDSA key stored in your login keychain by Sparkle's `generate_keys` tool; the matching public key is embedded in `Resources/Info.plist` as `SUPublicEDKey`.

## Updates

Sparkle checks for updates using `SUFeedURL` in `Resources/Info.plist`:

`https://github.com/SeriousBug/connors-mcp-for-macos/releases/latest/download/appcast.xml`

Use **Check for Updates…** in the app menu or status menu.

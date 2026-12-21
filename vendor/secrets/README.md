# Secret-scanning pattern sources

`gitleaks.toml` is the rule configuration of [GitLeaks](https://github.com/gitleaks/gitleaks),
vendored verbatim from `master` at commit `5f6ec56cfa6f8c67648d863582c7ae2f206d5c1c`
(fetched 2026-12-19). It is MIT-licensed; the license text is in `LICENSE.gitleaks`.

`swift run SecretPatternsGen` (source in `Tools/SecretPatternsGen`) transforms it into
`Sources/Connors/SecretPatternsGenerated.swift` at build time. The generated file is
committed so `swift build` works directly; CI regenerates it and fails if the committed
copy is stale. Normalizations applied: Go/RE2 inline `(?i)` flags become a
case-insensitivity option on the compiled regex, named capture groups become
plain non-capturing groups, and Go-only constructs ICU rejects (bare `}}`
template braces, scoped `(?s:)` flags) are rewritten. Every pattern is
validated against `NSRegularExpression` (the runtime engine) before it is
emitted.

## What is deliberately *not* vendored, and why

- **TruffleHog's ruleset** (and the TruffleHog-derived dataset of
  `secrets-patterns-db`): AGPL-3.0. Embedding that data would contaminate this MIT
  project's distribution, and AGPL section 13 covers remote interaction — exactly what
  an MCP server does.
- **`secrets-patterns-db`'s own curated datasets**: CC-BY-SA-4.0. ShareAlike on data
  embedded in a shipped binary is a gray zone not worth living in; GitLeaks is the same
  well-known pattern set, permissively licensed, and actively maintained.
- **Nuclei secret-detection templates** (MIT): they live as ~1000 individual template
  files for HTTP response matching, add little over GitLeaks' rule set, and don't fit a
  text scanner.
- **American Express Earlybird rules** (Apache-2.0): its API-key rules are older, looser
  copies of GitLeaks coverage. The genuinely interesting part — credit-card and US SSN
  detection gated by validators (Luhn checksum; SSA never-issued-number rules) — is
  re-implemented natively in `Sources/Connors/SecretScanner.swift` from public domain
  knowledge of the formats rather than ported from Earlybird's rule files.

## Deliberate rule exclusions

- **`generic-api-key`** is skipped by `SecretPatternsGen`. Its loose
  `key: value`-style pattern redacts obvious placeholders such as
  `api_key: REPLACE_ME_WITH_YOUR_KEY`, so it is off by default; users who want
  it can add a narrower custom regex in the app's Redaction tab.

## Updating GitLeaks rules

1. Replace `gitleaks.toml` with the file from current GitLeaks `master` and update the
   commit hash above.
2. Update `LICENSE.gitleaks` if upstream's license changed.
3. `./scripts/generate_secret_patterns.sh`
4. `swift test` (the scanner tests assert every emitted pattern compiles).

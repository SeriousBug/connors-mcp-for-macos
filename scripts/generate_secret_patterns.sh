#!/bin/bash
# Regenerate Sources/Connors/SecretPatternsGenerated.swift from the vendored
# GitLeaks rules. See vendor/secrets/README.md for sources and update steps.
set -euo pipefail
cd "$(dirname "$0")/.."
swift run SecretPatternsGen

#!/bin/bash
# Compile the app manager in isolation using temporary preferences and inert settings.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/sd-pauses.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
sed -e 's/private init()/init()/' -e 's/UserDefaults\.standard/pauseDefaults/g' \
    SuperDimmer/Services/TemporaryDisableManager.swift > "$scratch/Manager.swift"
cp scripts/PauseTests.swift "$scratch/main.swift"
xcrun swiftc "$scratch/Manager.swift" "$scratch/main.swift" -o "$scratch/pause-tests"
"$scratch/pause-tests"

#!/bin/bash
# Rebuild each release's actual settings loader against an isolated plist.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 2 || "${2:-}" != /*.plist ]]; then
    echo "Usage: bash scripts/test-upgrade-settings.sh write|read /absolute/path/to/synthetic.plist" >&2
    exit 2
fi
case "$1" in
    write) revision=f277815 ;;
    read) revision=12e8fb9 ;;
    *) exit 2 ;;
esac
[[ ! -L "$2" ]] || exit 2
scratch=$(mktemp -d "${TMPDIR:-/tmp}/sd-upgrade.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
git show "$revision:SuperDimmer/Settings/SettingsManager.swift" |
    sed 's/UserDefaults\.standard/testDefaults/' > "$scratch/Settings.swift"
git show "$revision:SuperDimmer/Services/AppearanceManager.swift" |
    sed -n '/^enum AppearanceType:/,$p' > "$scratch/Appearance.swift"
sed '/^struct TrackedWindow {/,$d' scripts/DisplayTests.swift > "$scratch/Stubs.swift"
cp scripts/UpgradeSettings.swift "$scratch/main.swift"
xcrun swiftc "$scratch/Settings.swift" "$scratch/Appearance.swift" "$scratch/Stubs.swift" \
    "$scratch/main.swift" -o "$scratch/upgrade-settings"
"$scratch/upgrade-settings" "$1" "$2" "$revision"

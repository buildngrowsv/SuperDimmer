#!/bin/bash
# Decode a release feed using the real updater's types without running the app.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/sd-update.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
sourceFile=SuperDimmer/Services/UpdateChecker.swift
if [[ -n "${UPDATER_REVISION:-}" ]]; then
    git show "$UPDATER_REVISION:$sourceFile" > "$scratch/old.swift"
    sourceFile="$scratch/old.swift"
fi
{
    echo 'import Foundation'
    sed -n '/^    struct VersionInfo: Codable {/,/^    }$/p; /^    private func isNewer(/,/^    }$/p' "$sourceFile"
    cat <<'SWIFT'
let args = CommandLine.arguments
let feed = try JSONDecoder().decode(VersionInfo.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
let plistData = try Data(contentsOf: URL(fileURLWithPath: args[2]))
let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as! [String: Any]
precondition(feed.version == plist["CFBundleShortVersionString"] as? String)
precondition(String(feed.build) == plist["CFBundleVersion"] as? String)
precondition(feed.minSystemVersion == plist["LSMinimumSystemVersion"] as? String)
precondition(feed.downloadURL == "https://superdimmer.com/releases/SuperDimmer-v\(feed.version).dmg")
precondition(feed.releaseNotesURL == "https://superdimmer.com/release-notes/v\(feed.version).html")
precondition(isNewer(feed.version, than: args[3]))
precondition(!isNewer(feed.version, than: feed.version))
precondition(!isNewer(args[3], than: feed.version))
print("PASS upgrade from \(args[3]) to \(feed.version) (\(feed.build)), same version and downgrade suppressed")
SWIFT
} > "$scratch/main.swift"
xcrun swift "$scratch/main.swift" "${1:-../SuperDimmer-Website/version.json}" \
    "${2:-SuperDimmer/Supporting Files/Info.plist}" "${3:?Pass feed, Info.plist and previous version}"

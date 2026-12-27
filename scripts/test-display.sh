#!/bin/bash
# Run production settings and overlay code with inert windows and in-memory defaults.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/sd-displays.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
sed -e 's/UserDefaults\.standard/testDefaults/' -e 's/private init()/init()/' \
    SuperDimmer/Settings/SettingsManager.swift > "$scratch/Settings.swift"
sed -n '/^enum AppearanceType:/,$p' SuperDimmer/Services/AppearanceManager.swift > "$scratch/Appearance.swift"
sed -e 's/NSScreen/SyntheticScreen/g' \
    -e '/^        setupDisplayChangeObserver()$/d' \
    -e '/^        setupSpaceChangeObserver()$/d' \
    -e 's/private func displayConfigurationChanged/func displayConfigurationChanged/' \
    -e 's/private func hideOverlaysForSpaceChange/func hideOverlaysForSpaceChange/' \
    -e 's/private func restoreOverlaysAfterSpaceChange/func restoreOverlaysAfterSpaceChange/' \
    SuperDimmer/Overlay/OverlayManager.swift > "$scratch/Overlay.swift"
{
    cat <<'SWIFT'
import Foundation
final class FocusAnalysis {
    let analysisQueue = DispatchQueue(label: "test.analysis")
    var usesIntelligentDimming = true
    var lastAnalysisTime: CFAbsoluteTime = 0
    var minAnalysisInterval: CFAbsoluteTime = 0.1
    var pendingClickAnalysis: DispatchWorkItem?
    var decisions: [DetectionMode] = []
    func performPerWindowAnalysis() { decisions.append(.perWindow) }
    func performPerRegionAnalysis() { decisions.append(.perRegion) }
    func debugLog(_ message: String) {}
SWIFT
    sed -n '/^    private func scheduleFocusAnalysis(/,/^    }/p
            /^    private func performIntelligentAnalysis(/,/^    }/p' \
        SuperDimmer/DimmingCoordinator/DimmingCoordinator.swift | sed 's/private func scheduleFocusAnalysis/func scheduleFocusAnalysis/'
    echo '}'
} > "$scratch/Focus.swift"
cp scripts/DisplayTests.swift "$scratch/main.swift"
xcrun swiftc "$scratch/Settings.swift" "$scratch/Appearance.swift" "$scratch/Overlay.swift" \
    "$scratch/Focus.swift" "$scratch/main.swift" -o "$scratch/display-tests"
"$scratch/display-tests"

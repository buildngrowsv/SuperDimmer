#!/bin/bash
# Exercise production permission, activation and menu code against in-memory stand-ins.
set -euo pipefail
cd "$(dirname "$0")/.."

{
    cat <<'SWIFT'
import Foundation
import Combine

final class PermissionManager: ObservableObject {
    @Published private(set) var screenRecordingGranted = false
    @Published private(set) var needsScreenRecordingHelp = false
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var locationGranted = false
    @Published private(set) var automationGranted = false
    var accessibility = false
    var settingsOpens = 0
    func checkAccessibilityPermission() -> Bool { accessibility }
    func checkLocationPermission() -> Bool { false }
    func openScreenRecordingSettings() { settingsOpens += 1 }
SWIFT
    sed -n '
        /^    func checkAllPermissions()/,/^    }/p
        /^    @discardableResult$/,/^    }/p
        /^    func recheckScreenRecordingPermission()/,/^    }/p
        /^    func requestScreenRecordingPermission()/,/^    }/p
        /^    func checkAutomationPermission()/,/^    }/p
    ' SuperDimmer/Permissions/PermissionManager.swift
    cat <<'SWIFT'
}

final class AppDelegate {
    var permissionManager: PermissionManager?
    var permissionRetry: DispatchWorkItem?
    var dimmingCoordinator: DimmingCoordinator? = DimmingCoordinator()
    var cancellables = Set<AnyCancellable>()
SWIFT
    sed -n '
        /^    func applicationDidBecomeActive(/,/^    }/p
        /^    private func setupPermissionObservers()/,/^    }/p
        /^    func screenRecordingPermissionChanged(/,/^    }/p
    ' SuperDimmer/App/AppDelegate.swift | sed 's/private func setupPermissionObservers/func setupPermissionObservers/'
    cat <<'SWIFT'
}

final class DimmingCoordinator {
    var isRunning = true
    var usesIntelligentDimming = false
    func stop() { isRunning = false }
    func start() {
        isRunning = true
        usesIntelligentDimming = SettingsManager.shared.intelligentDimmingEnabled && permissions.screenRecordingGranted
    }
SWIFT
    sed -n '/^    func applyScreenRecordingChange(/,/^    }/p' SuperDimmer/DimmingCoordinator/DimmingCoordinator.swift
    cat <<'SWIFT'
}

final class MenuBarController {
    let statusItem: StatusItem? = StatusItem()
    private var cancellables = Set<AnyCancellable>()
SWIFT
    sed -n '/^    private func setupIconStateObserver()/,$p' SuperDimmer/MenuBar/MenuBarController.swift |
        sed 's/private func setupIconStateObserver/func setupIconStateObserver/'
    sed 's/UserDefaults\.standard/testDefaults/g' SuperDimmer/Services/TemporaryDisableManager.swift
    cat scripts/SetupTests.swift
} | xcrun swift -

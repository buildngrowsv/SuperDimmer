import Foundation
import Combine

final class ScreenCaptureService {
    static let shared = ScreenCaptureService()
    var granted = false
    var requests = 0
    func checkPermission() -> Bool { granted }
    func requestPermission() { requests += 1 }
}

struct NSAppleEventDescriptor {
    let bundleIdentifier: String
    var aeDesc: String? { bundleIdentifier }
}
typealias AEEventClass = Int
typealias AEEventID = Int
let typeWildCard = 1
let noErr = 0
var automationStatus = -600
func AEDeterminePermissionToAutomateTarget(_ address: String, _ eventClass: Int, _ eventID: Int, _ prompt: Bool) -> Int {
    precondition(address == "com.apple.systemevents" && !prompt)
    return automationStatus
}

final class SettingsManager {
    static let shared = SettingsManager()
    @Published var isDimmingEnabled = true
    @Published var colorTemperatureEnabled = false
    var intelligentDimmingEnabled = true
}

final class AccessibilityFocusObserver {
    static let shared = AccessibilityFocusObserver()
    var onFocusChanged: (() -> Void)? = {}
    var observing = false
    func startObserving() { observing = true }
    func stopObserving() { observing = false }
}

final class TestDefaults {
    var values: [String: Any] = [:]
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func object(forKey key: String) -> Any? { values[key] }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
}
let testDefaults = TestDefaults()

struct NSImage {
    let systemSymbolName: String
    let accessibilityDescription: String
    var isTemplate = false
}
final class StatusButton {
    var image: NSImage?
    var toolTip: String?
    var label: String?
    func setAccessibilityLabel(_ text: String) { label = text }
}
struct StatusItem {
    let button: StatusButton? = StatusButton()
}

let permissions = PermissionManager()
let capture = ScreenCaptureService.shared
permissions.checkAllPermissions()
precondition(!permissions.automationGranted && !permissions.screenRecordingGranted)
precondition(permissions.settingsOpens == 0 && capture.requests == 0)
automationStatus = -1744
precondition(!permissions.checkAutomationPermission())
automationStatus = noErr
precondition(permissions.checkAutomationPermission())

let delegate = AppDelegate()
delegate.permissionManager = permissions
delegate.setupPermissionObservers()
let activation = Notification(name: Notification.Name("activation"))
var transitions: [Bool] = []
let observer = permissions.$screenRecordingGranted.dropFirst().sink { transitions.append($0) }
delegate.applicationDidBecomeActive(activation)
permissions.recheckScreenRecordingPermission()
precondition(permissions.needsScreenRecordingHelp && capture.requests == 0)
permissions.requestScreenRecordingPermission()
precondition(capture.requests == 1 && permissions.settingsOpens == 1)
capture.granted = true
permissions.accessibility = true
RunLoop.main.run(until: Date().addingTimeInterval(0.65))
precondition(permissions.screenRecordingGranted && permissions.accessibilityGranted)
precondition(delegate.dimmingCoordinator?.usesIntelligentDimming == true)
precondition(AccessibilityFocusObserver.shared.observing)
precondition(!permissions.needsScreenRecordingHelp)
permissions.requestScreenRecordingPermission()
delegate.applicationDidBecomeActive(activation)
precondition(capture.requests == 1 && permissions.settingsOpens == 1)
capture.granted = false
permissions.accessibility = false
delegate.applicationDidBecomeActive(activation)
RunLoop.main.run(until: Date().addingTimeInterval(0.05))
precondition(!permissions.screenRecordingGranted && !permissions.accessibilityGranted)
precondition(transitions == [true, false])
precondition(delegate.dimmingCoordinator?.usesIntelligentDimming == false)
precondition(delegate.dimmingCoordinator?.isRunning == true && SettingsManager.shared.intelligentDimmingEnabled)
precondition(!AccessibilityFocusObserver.shared.observing)
print("PASS non-prompting preflight, explicit request, delayed grant, repeat checks and fallback after revocation")

let menu = MenuBarController()
menu.setupIconStateObserver()
let button = menu.statusItem!.button!
let settings = SettingsManager.shared
let pause = TemporaryDisableManager.shared
precondition(button.image?.systemSymbolName == "moon.fill")
settings.isDimmingEnabled = false
precondition(button.image?.systemSymbolName == "moon")
settings.colorTemperatureEnabled = true
precondition(button.image?.systemSymbolName == "sun.min.fill")
settings.isDimmingEnabled = true
precondition(button.image?.systemSymbolName == "moon.stars.fill")
pause.disableFor(.fiveMinutes)
precondition(button.image?.systemSymbolName == "pause.circle")
let originalLabel = button.label
pause.extendFiveMinutes()
precondition(button.label != originalLabel && button.label == button.toolTip)
precondition(button.label?.contains(pause.resumeTime) == true)
pause.cancelDisable()
precondition(!settings.isDimmingEnabled && button.image?.systemSymbolName == "sun.min.fill")
settings.isDimmingEnabled = true
pause.disableFor(.tenSeconds)
settings.isDimmingEnabled = true
precondition(!pause.isTemporarilyDisabled && button.image?.systemSymbolName == "moon.stars.fill")
print("PASS initial menu state, immediate changes, pause deadline, extension, turn off and manual override")

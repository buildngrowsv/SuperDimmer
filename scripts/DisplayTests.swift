import AppKit

final class TestDefaults {
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func double(forKey key: String) -> Double { values[key] as? Double ?? 0 }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    func synchronize() {}
}
let testDefaults = TestDefaults()

final class AppearanceManager {
    var onAppearanceChanged: ((AppearanceType) -> Void)?
    func getCurrentAppearance() -> AppearanceType { .dark }
    func start() {}
}
final class FeatureGateService {
    static let shared = FeatureGateService()
    var isIntelligentDimmingAvailable = true
    var isDifferentiateActiveInactiveAvailable = true
}
enum AppLogger {
    static let licensing = AppLogger.self
    static func info(_ message: String) {}
}
final class UpdateChecker {
    static let shared = UpdateChecker()
    var isBetaChannelEnabled = false
}
enum SpaceDetector {
    static func getAllSpaces() -> [(index: Int, uuid: String)] { [(1, "test-space")] }
}
struct TrackedWindow {
    let id: CGWindowID
    let bounds: CGRect
    let ownerPID: pid_t
}
final class WindowTrackerService {
    static let shared = WindowTrackerService()
    func getFrontmostWindow() -> TrackedWindow? { nil }
}
final class WindowInactivityTracker {
    static let shared = WindowInactivityTracker()
    func getWindowInfo(for id: CGWindowID) -> TrackedWindow? { nil }
}

struct SyntheticScreen {
    static var screens: [SyntheticScreen] = []
    let deviceDescription: [NSDeviceDescriptionKey: Any]
    let frame: CGRect
    let localizedName = "Test display"

    init(_ id: UInt32, _ frame: CGRect) {
        self.frame = frame
        deviceDescription = [NSDeviceDescriptionKey("SyntheticScreenNumber"): NSNumber(value: id)]
    }
}

final class DimOverlayWindow {
    static var created: [String: DimOverlayWindow] = [:]
    let overlayID: String
    var frame: CGRect
    var dimLevel: CGFloat
    var isVisible = false
    var level: NSWindow.Level = .normal
    var contentView: NSView?

    static func create(frame: CGRect, dimLevel: CGFloat, id: String) -> DimOverlayWindow {
        let window = DimOverlayWindow(frame, dimLevel, id)
        created[id] = window
        return window
    }
    private init(_ frame: CGRect, _ dimLevel: CGFloat, _ id: String) {
        self.frame = frame
        self.dimLevel = dimLevel
        self.overlayID = id
    }
    func setDimLevel(_ level: CGFloat, animated: Bool, duration: TimeInterval = 0.35) { dimLevel = level }
    func updatePosition(to rect: CGRect, animated: Bool = true, duration: TimeInterval = 0.3) { frame = rect }
    func setFrame(_ rect: CGRect, display: Bool) { frame = rect }
    func orderFrontRegardless() { isVisible = true }
    func orderFront(_ sender: Any?) { isVisible = true }
    func orderAboveWindow(_ id: CGWindowID) { isVisible = true }
    func orderOut(_ sender: Any?) { isVisible = false }
    func fadeOutAndClose() { isVisible = false }
    func updateDebugBorders() {}
    func applyCornerRadius() {}
}

let manager = OverlayManager.shared
let primary = SyntheticScreen(1, CGRect(x: 0, y: 0, width: 1440, height: 900))
let external = SyntheticScreen(2, CGRect(x: -1920, y: -240, width: 1920, height: 1080))
let resized = SyntheticScreen(1, CGRect(x: 0, y: 1080, width: 1280, height: 800))
SyntheticScreen.screens = [primary]
manager.enableFullScreenDimming(dimLevel: 0.4)
let first = DimOverlayWindow.created["display-1"]!
manager.updateAllOverlayLevels(0.61)
SyntheticScreen.screens = [external, resized]
manager.displayConfigurationChanged()
precondition(manager.overlayCount == 2, "New display must receive an overlay")
let second = DimOverlayWindow.created["display-2"]!
precondition(first.isVisible && first.frame == resized.frame)
precondition(second.isVisible && second.frame == external.frame && second.dimLevel == 0.61)
manager.displayConfigurationChanged()
precondition(DimOverlayWindow.created["display-2"] === second, "Duplicate notification replaced an overlay")
SyntheticScreen.screens = []
manager.displayConfigurationChanged()
precondition(manager.overlayCount == 0 && !first.isVisible && !second.isVisible)
SyntheticScreen.screens = [external]
manager.displayConfigurationChanged()
precondition(manager.overlayCount == 1 && DimOverlayWindow.created["display-2"]?.dimLevel == 0.61)
manager.hideAllOverlays()
SyntheticScreen.screens = [primary, external]
manager.displayConfigurationChanged()
precondition(manager.overlayCount == 1 && !DimOverlayWindow.created["display-2"]!.isVisible)
manager.enableFullScreenDimming(dimLevel: 0.24)
precondition(manager.overlayCount == 2 && DimOverlayWindow.created["display-1"]?.dimLevel == 0.24)
manager.hideOverlaysForSpaceChange()
SyntheticScreen.screens = [primary, external, SyntheticScreen(3, resized.frame)]
manager.displayConfigurationChanged()
precondition(DimOverlayWindow.created.values.allSatisfy { !$0.isVisible })
manager.restoreOverlaysAfterSpaceChange()
precondition(manager.overlayCount == 3 && DimOverlayWindow.created["display-3"]?.isVisible == true)
manager.disableFullScreenDimming()
manager.activateForIntelligentMode()
manager.displayConfigurationChanged()
precondition(manager.overlayCount == 0)
manager.updateOverlay(for: 42, bounds: primary.frame, dimLevel: 0.35)
let adaptive = DimOverlayWindow.created["window-42"]!
manager.hideAllOverlays()
manager.enableFullScreenDimming(dimLevel: 0.24)
manager.hideOverlaysForSpaceChange()
manager.restoreOverlaysAfterSpaceChange()
precondition(!adaptive.isVisible, "Space changes must not restore inactive window overlays")
let decision = DimmingDecision(
    window: TrackedWindow(id: 42, bounds: primary.frame, ownerPID: 1),
    shouldDim: true, dimLevel: 0.3, reason: .aboveThreshold
)
manager.applyDimmingDecisions([decision])
precondition(!adaptive.isVisible, "Late adaptive analysis must stay hidden in full-screen mode")
manager.disableFullScreenDimming()
manager.activateForIntelligentMode()
manager.applyDimmingDecisions([decision])
precondition(adaptive.isVisible && adaptive.dimLevel == 0.3)
manager.hideOverlaysForSpaceChange()
manager.applyDimmingDecisions([decision])
precondition(!adaptive.isVisible)
manager.restoreOverlaysAfterSpaceChange()
precondition(adaptive.isVisible)
manager.hideAllOverlays()
manager.applyDimmingDecisions([decision])
precondition(!adaptive.isVisible)
print("PASS display attachment, rearrangement, repeated notifications, sleep, pause, Space changes and fallback")

let focus = FocusAnalysis()
SettingsManager.shared.dimmingType = .windowLevel
focus.scheduleFocusAnalysis()
focus.scheduleFocusAnalysis()
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
focus.analysisQueue.sync {}
precondition(focus.decisions == [.perWindow])
SettingsManager.shared.dimmingType = .zoneLevel
focus.scheduleFocusAnalysis()
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
focus.analysisQueue.sync {}
precondition(focus.decisions == [.perWindow, .perRegion])
focus.scheduleFocusAnalysis()
focus.usesIntelligentDimming = false
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
focus.analysisQueue.sync {}
precondition(focus.decisions == [.perWindow, .perRegion])
print("PASS focus debounce, current detection mode and canceled adaptive session")

testDefaults.values = [
    "superdimmer.isFirstLaunch": false,
    "superdimmer.isDimmingEnabled": false,
    "superdimmer.globalDimLevel": 0.0,
    "superdimmer.superDimmingAutoEnabled": false,
    "superdimmer.intelligentDimmingEnabled": true,
    "superdimmer.detectionMode": "perRegion",
    "superdimmer.colorTemperature": 3450.0,
    "superdimmer.spaceNames": ["test-space": "Writing"]
]
let settings = SettingsManager()
precondition(!settings.isFirstLaunch && !settings.isDimmingEnabled)
precondition(settings.globalDimLevel == 0 && !settings.superDimmingAutoEnabled)
precondition(settings.colorTemperature == 3450 && settings.spaceNames["test-space"] == "Writing")
precondition(settings.dimmingType == .zoneLevel)
settings.dimmingType = .fullScreen
precondition(!settings.isDimmingEnabled && !settings.intelligentDimmingEnabled)
settings.dimmingType = .windowLevel
precondition(!settings.isDimmingEnabled && settings.intelligentDimmingEnabled && settings.detectionMode == .perWindow)
settings.isDimmingEnabled = true
let restored = SettingsManager()
precondition(restored.isDimmingEnabled && restored.dimmingType == .windowLevel && restored.intelligentDimmingEnabled)
restored.intelligentDimmingEnabled = false
precondition(restored.dimmingType == .fullScreen)
restored.intelligentDimmingEnabled = true
precondition(restored.dimmingType == .windowLevel)
restored.detectionMode = .perRegion
precondition(restored.dimmingType == .zoneLevel)
testDefaults.values["superdimmer.intelligentDimmingEnabled"] = false
let manual = SettingsManager()
precondition(manual.dimmingType == .fullScreen && !manual.intelligentDimmingEnabled)
precondition(!manual.superDimmingAutoEnabled && manual.globalDimLevel == 0)
testDefaults.values = ["superdimmer.dimmingType": "zoneLevel", "superdimmer.isDimmingEnabled": false]
let modeOnly = SettingsManager()
precondition(!modeOnly.isDimmingEnabled && modeOnly.dimmingType == .zoneLevel)
precondition(modeOnly.intelligentDimmingEnabled && modeOnly.detectionMode == .perRegion)
modeOnly.appearanceMode = .light
precondition(!modeOnly.isDimmingEnabled && modeOnly.dimmingType == .fullScreen)
modeOnly.appearanceMode = .dark
precondition(!modeOnly.isDimmingEnabled && modeOnly.dimmingType == .zoneLevel)
FeatureGateService.shared.isIntelligentDimmingAvailable = false
manual.dimmingType = .windowLevel
precondition(!manual.intelligentDimmingEnabled && manual.dimmingType == .fullScreen)
print("PASS legacy settings, disabled mode selection, reload, menu changes and entitlement guard")

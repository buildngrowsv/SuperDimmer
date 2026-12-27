import Foundation

let phase = CommandLine.arguments[1]
let path = URL(fileURLWithPath: CommandLine.arguments[2])
let revision = CommandLine.arguments[3]
let marker = "SuperDimmer synthetic upgrade fixture"
let space = "ED0B2D52-433B-4F6E-88D0-017B9F5FBB82"
let exclusion = AppExclusion(bundleID: "org.example.editor", appName: "Editor", allExcluded: true)

func checkManual(_ settings: SettingsManager) {
    precondition(!settings.isFirstLaunch && !settings.isDimmingEnabled)
    precondition(!settings.intelligentDimmingEnabled && settings.detectionMode == .perRegion)
    precondition(!settings.superDimmingAutoEnabled && settings.globalDimLevel == 0)
    precondition(settings.appearanceMode == .dark && !settings.autoHideEnabled)
    precondition(settings.colorTemperatureEnabled && settings.colorTemperature == 3450)
    precondition(settings.appExclusions == [exclusion])
    precondition(settings.spaceNames == [space: "Writing"])
    precondition(settings.spaceNotes == [space: "First draft"])
    precondition(settings.spaceEmojis == [space: "📝"] && settings.spaceColors == [space: "#336699"])
}

if phase == "write" {
    precondition(!FileManager.default.fileExists(atPath: path.path), "Use a new synthetic plist")
    testDefaults.values["fixture"] = marker
    let settings = SettingsManager.shared
    settings.isFirstLaunch = false
    settings.appearanceMode = .dark
    settings.dimmingType = .zoneLevel
    // The 1.0.9 menu changed this flag without updating the mode key.
    settings.intelligentDimmingEnabled = false
    settings.isDimmingEnabled = false
    settings.superDimmingAutoEnabled = false
    settings.globalDimLevel = 0
    settings.autoHideEnabled = false
    settings.colorTemperatureEnabled = true
    settings.colorTemperature = 3450
    settings.appExclusions = [exclusion]
    settings.spaceNames = [space: "Writing"]
    settings.spaceNotes = [space: "First draft"]
    settings.spaceEmojis = [space: "📝"]
    settings.spaceColors = [space: "#336699"]
    settings.lightModeProfile = DimmingProfile(
        globalDimLevel: 0.38, superDimmingAutoEnabled: false,
        intelligentDimmingEnabled: true, detectionMode: .perRegion,
        brightnessThreshold: 0.71
    )
    settings.saveCurrentSettingsToActiveProfile()
    checkManual(settings)
    precondition(testDefaults.string(forKey: "superdimmer.dimmingType") == "zoneLevel")
} else {
    let bytes = try Data(contentsOf: path)
    let values = try PropertyListSerialization.propertyList(from: bytes, format: nil) as! [String: Any]
    precondition(values["fixture"] as? String == marker, "Expected a synthetic upgrade fixture")
    testDefaults.values = values
    let settings = SettingsManager.shared
    checkManual(settings)
    precondition(settings.dimmingType == .fullScreen)
    precondition(!settings.darkModeProfile.isDimmingEnabled && settings.darkModeProfile.globalDimLevel == 0)
    settings.appearanceMode = .light
    precondition(settings.isDimmingEnabled && settings.intelligentDimmingEnabled)
    precondition(settings.dimmingType == .zoneLevel && settings.detectionMode == .perRegion)
    precondition(settings.globalDimLevel == 0.38 && settings.brightnessThreshold == 0.71)
    settings.appearanceMode = .dark
    checkManual(settings)
    precondition(settings.dimmingType == .fullScreen)
}

SettingsManager.shared.save()
let data = try PropertyListSerialization.data(fromPropertyList: testDefaults.values, format: .binary, options: 0)
try data.write(to: path, options: phase == "write" ? .withoutOverwriting : .atomic)
print("PASS \(phase) \(revision) pid \(ProcessInfo.processInfo.processIdentifier) manual, zero, profiles, exclusions and Space UUID")

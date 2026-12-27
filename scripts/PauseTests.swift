import Foundation
import Combine
final class SettingsManager: ObservableObject {
    static let shared=SettingsManager()
    @Published var isDimmingEnabled=true
    @Published var colorTemperatureEnabled=true
}
let name = "PauseTest." + UUID().uuidString
let pauseDefaults = UserDefaults(suiteName: name)!
defer { pauseDefaults.removePersistentDomain(forName: name) }
let settings=SettingsManager.shared
let pause=TemporaryDisableManager.shared
let key="superdimmer.temporaryDisable."
precondition(!pause.isTemporarilyDisabled)
pause.disableFor(.fiveMinutes)
precondition(pause.isTemporarilyDisabled && !settings.isDimmingEnabled && settings.colorTemperatureEnabled)
pause.extendFiveMinutes()
precondition(pause.remainingSeconds>=599 && pause.remainingSeconds<=600)
precondition(!pause.resumeTime.isEmpty)
pause.disableFor(.oneHour)
pause.enableNow()
precondition(settings.isDimmingEnabled)
precondition(pauseDefaults.object(forKey:key+"endTime")==nil)
settings.isDimmingEnabled=false
pause.enableNow()
precondition(!settings.isDimmingEnabled)
pause.disableFor(.fiveMinutes)
pause.enableNow()
precondition(!settings.isDimmingEnabled)
pauseDefaults.set(Date().addingTimeInterval(-10),forKey:key+"endTime")
pauseDefaults.set(true,forKey:key+"wasDimmingEnabled")
let expired=TemporaryDisableManager()
precondition(!expired.isTemporarilyDisabled && settings.isDimmingEnabled)
precondition(pauseDefaults.object(forKey:key+"endTime")==nil)
pauseDefaults.set(Date().addingTimeInterval(180),forKey:key+"endTime")
pauseDefaults.set(true,forKey:key+"wasDimmingEnabled")
let restored=TemporaryDisableManager()
precondition(restored.isTemporarilyDisabled && !settings.isDimmingEnabled)
settings.isDimmingEnabled=true
precondition(!restored.isTemporarilyDisabled && settings.isDimmingEnabled)
print("PASS pause replacement, five-minute extension, warmth, idle resume, expired relaunch, live relaunch, manual override")

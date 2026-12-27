/**
 ====================================================================
 AppDelegate.swift
 Traditional AppKit application delegate for menu bar setup
 ====================================================================
 
 PURPOSE:
 This class handles the AppKit side of the application lifecycle.
 It's responsible for:
 - Creating and managing the menu bar icon (NSStatusItem)
 - Initializing core services on launch
 - Cleaning up resources on quit
 - Handling app activation/deactivation events
 
 WHY APPDELEGATE IS NEEDED:
 SwiftUI's App protocol doesn't provide direct access to NSStatusItem
 or the low-level lifecycle events we need. AppDelegate bridges this gap.
 
 The flow is:
 1. SuperDimmerApp creates AppDelegate via @NSApplicationDelegateAdaptor
 2. macOS calls applicationDidFinishLaunching
 3. We create MenuBarController which sets up the status item
 4. User interacts via menu bar → SwiftUI popover views
 
 LIFECYCLE:
 - applicationDidFinishLaunching: Initialize everything
 - applicationWillTerminate: Cleanup (remove overlays, restore gamma)
 - applicationDidBecomeActive: Resume if paused
 - applicationWillResignActive: Can pause analysis to save battery
 
 ====================================================================
 Created: January 7, 2026
 Version: 1.0.0
 ====================================================================
 */

import AppKit
import SwiftUI
import Combine

// ====================================================================
// MARK: - App Delegate
// ====================================================================

/**
 The AppKit application delegate for SuperDimmer.
 
 This class is instantiated automatically by SwiftUI's @NSApplicationDelegateAdaptor
 and receives all standard NSApplicationDelegate callbacks.
 
 RESPONSIBILITIES:
 1. Menu Bar Setup: Creates MenuBarController on launch
 2. Service Initialization: Starts SettingsManager, DimmingCoordinator
 3. Permission Checking: Verifies screen recording permission
 4. Cleanup: Ensures overlays removed and gamma restored on quit
 
 WHY NSObject SUBCLASS:
 NSApplicationDelegate is an Objective-C protocol that requires NSObject
 conformance. This is standard for AppKit delegates.
 */
class AppDelegate: NSObject, NSApplicationDelegate {
    
    // ================================================================
    // MARK: - Properties
    // ================================================================
    
    /**
     The controller that manages our menu bar presence.
     
     Created in applicationDidFinishLaunching and kept alive for the app's lifetime.
     Strong reference prevents deallocation which would remove the menu bar icon.
     */
    var menuBarController: MenuBarController?
    
    /**
     The coordinator that orchestrates the dimming system.
     
     This is the "brain" of SuperDimmer - it coordinates:
     - Window tracking
     - Brightness analysis
     - Overlay management
     
     Initialized when dimming is enabled.
     */
    var dimmingCoordinator: DimmingCoordinator?
    
    /**
     Manager for handling all permission requests and status.
     
     Centralized permission handling ensures consistent UX when requesting
     screen recording, location, and automation permissions.
     */
    var permissionManager: PermissionManager?
    
    /**
     Manager for color temperature (blue light filter) adjustments.
     
     Adjusts display gamma curves to reduce blue light. Initialized early
     because it needs to apply settings immediately if enabled.
     */
    var colorTemperatureManager: ColorTemperatureManager?
    
    /**
     Manager for auto-hiding inactive apps.
     
     Periodically checks for apps that have been inactive longer than the
     configured delay and hides them. ON by default as a helpful feature.
     */
    var autoHideManager: AutoHideManager?
    
    /**
     Manager for auto-minimizing inactive windows.
     
     When an app has too many windows open (above threshold), automatically
     minimizes the oldest inactive ones. OFF by default - opt-in feature.
     
     ADDED (Jan 9, 2026): Integrates with ActiveUsageTracker to only count
     time when user is actively using the computer.
     */
    var autoMinimizeManager: AutoMinimizeManager?
    
    /**
     The preferences window.
     
     FIX (Jan 8, 2026): SwiftUI Settings scene doesn't work reliably for menu bar apps.
     We create our own NSWindow with PreferencesView hosted in it.
     */
    private var preferencesWindow: NSWindow?
    
    /**
     Combine subscriptions for settings observation.
     */
    private var cancellables = Set<AnyCancellable>()
    private var permissionRetry: DispatchWorkItem?
    
    // ================================================================
    // MARK: - App Lifecycle
    // ================================================================
    
    /**
     Called when the app has finished launching.
     
     This is the main initialization point. We:
     1. Set up the menu bar controller (creates status item + popover)
     2. Initialize the permission manager
     3. Check for screen recording permission
     4. If permitted, start the dimming coordinator
     
     WHY HERE AND NOT IN init():
     - AppKit isn't fully initialized in init()
     - NSStatusBar may not be available yet
     - This is the standard place for app initialization
     
     ORDER MATTERS:
     - SettingsManager must be ready before MenuBarController (uses settings)
     - MenuBarController before user can interact
     - Permissions before DimmingCoordinator (needs screen capture)
     */
    func applicationDidFinishLaunching(_ notification: Notification) {
        // ============================================================
        // Store shared instance for global access
        // ============================================================
        // This MUST be first - other code may need AppDelegate.shared
        storeSharedInstance()
        
        // ============================================================
        // Initialize Crash Reporting EARLY
        // ============================================================
        // Sentry should be initialized as early as possible to catch crashes
        // during app startup. We do this before any other initialization
        // because crashes during setup are the hardest to debug without
        // crash reports.
        //
        // NOTE: Requires Sentry SDK to be added via SPM:
        // File → Add Package Dependencies → https://github.com/getsentry/sentry-cocoa
        //
        // The manager handles the case where DSN is not configured (dev builds)
        // and respects user's privacy preference (crashReportingEnabled).
        #if DEBUG
        CrashReportingManager.shared.initialize(enableDebugLogging: true)
        #else
        CrashReportingManager.shared.initialize(enableDebugLogging: false)
        #endif
        
        // ============================================================
        // Initialize Hang Detection (Feb 5, 2026)
        // ============================================================
        // MUST be early - we want to catch hangs during the rest of startup.
        // This starts a background watchdog timer that pings the main thread
        // every 2 seconds. If the main thread doesn't respond within 1 second,
        // it logs the hang to ~/Library/Logs/SuperDimmer/hangs.log AND os_log.
        // Also integrates with MetricKit for production hang diagnostics
        // (Apple delivers MXHangDiagnostic payloads with call stacks).
        //
        // WHY: Previously we had ZERO hang visibility - no MetricKit, no watchdog,
        // and the app was getting QUARANTINED for high logging volume which killed
        // even system-level diagnostics. This was discovered Feb 5, 2026 when
        // space switching was hanging the app for 1-2 seconds.
        MainThreadHangDetector.shared.startMonitoring()
        
        // ============================================================
        // Log startup for debugging
        // ============================================================
        print("🌟 SuperDimmer launching...")
        print("   macOS version: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("   App version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")")
        
        // ============================================================
        // Step 0.5: Initialize License Manager (2026-03-23)
        // ============================================================
        // LicenseManager MUST be initialized before SettingsManager is used,
        // because SettingsManager's Pro feature setters check FeatureGateService
        // which depends on LicenseManager. If LicenseManager isn't initialized
        // first, the feature gates may incorrectly block settings loaded from
        // UserDefaults (e.g., a Pro user's intelligentDimmingEnabled=true would
        // get reverted to false during settings load).
        //
        // The access to .shared triggers the singleton's init(), which:
        // 1. Loads stored license key from UserDefaults
        // 2. Checks trial state
        // 3. Sets licenseState (which FeatureGateService observes)
        //
        // Added as part of Paddle payment integration (BridgeMind task 39cc4a31).
        _ = LicenseManager.shared
        _ = FeatureGateService.shared
        print("✓ LicenseManager initialized — state: \(LicenseManager.shared.licenseState.displayDescription)")

        // ============================================================
        // Step 1: Initialize Settings Manager (singleton already exists)
        // ============================================================
        // SettingsManager.shared is already created when accessed
        // We just log that it's ready
        print("✓ SettingsManager initialized")
        
        // ============================================================
        // Step 2: Initialize Permission Manager (use singleton)
        // ============================================================
        // The singleton checks permission states during initialization.
        permissionManager = PermissionManager.shared
        print("✓ PermissionManager ready")
        
        // ============================================================
        // Step 2.5: Initialize Color Temperature Manager
        // ============================================================
        // This enables f.lux-style blue light filtering
        // Must be initialized before UI so it can apply settings immediately
        colorTemperatureManager = ColorTemperatureManager.shared
        print("✓ ColorTemperatureManager ready")
        
        // ============================================================
        // Step 2.6: Initialize Auto-Hide Manager
        // ============================================================
        // Auto-hide inactive apps after configured delay
        // Starts automatically if autoHideEnabled is true in settings
        autoHideManager = AutoHideManager.shared
        if SettingsManager.shared.autoHideEnabled {
            autoHideManager?.start()
            print("✓ AutoHideManager started (auto-hide is ON)")
        } else {
            print("✓ AutoHideManager ready (auto-hide is OFF)")
        }
        
        // ============================================================
        // Step 2.7: Initialize Auto-Minimize Manager
        // ============================================================
        // Auto-minimize inactive windows when app has too many open
        // OFF by default - opt-in feature for power users
        autoMinimizeManager = AutoMinimizeManager.shared
        if SettingsManager.shared.autoMinimizeEnabled {
            autoMinimizeManager?.start()
            print("✓ AutoMinimizeManager started (auto-minimize is ON)")
        } else {
            print("✓ AutoMinimizeManager ready (auto-minimize is OFF)")
        }
        
        // ============================================================
        // Step 3: Create Menu Bar Controller
        // ============================================================
        // This creates the NSStatusItem and popover
        // The menu bar icon will appear after this call
        menuBarController = MenuBarController()
        menuBarController?.setupMenuBar()
        print("✓ MenuBarController initialized - menu bar icon should be visible")
        
        // ============================================================
        // Step 4: Observe live access before starting any saved dimming mode.
        // Full-screen dimming is available without Screen Recording.
        setupPermissionObservers()

        // ============================================================
        // Step 5: Setup settings observers
        // ============================================================
        // Listen for dimming toggle changes from UI
        setupSettingsObservers()
        
        // ============================================================
        print("🌟 SuperDimmer launch complete!")
        print("ℹ️  Toggle dimming ON in the menu bar to see the effect")
        
        // Initialize Super Spaces HUD Manager if enabled
        // The manager will create and show the default HUD
        if SettingsManager.shared.superSpacesEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                _ = SuperSpacesHUDManager.shared  // Initialize manager and auto-show default HUD
                print("✓ Super Spaces HUD Manager initialized")
            }
        }
    }
    
    /**
     Called when the app is about to terminate.
     
     CRITICAL CLEANUP:
     1. Remove all overlay windows (otherwise they'd persist as orphans)
     2. Restore display gamma to defaults (color temperature)
     3. Save any unsaved settings
     
     WHY THIS MATTERS:
     - Overlays without their managing app would stay on screen forever
     - Modified gamma tables would persist, making displays look wrong
     - User settings should always be saved
     */
    func applicationWillTerminate(_ notification: Notification) {
        permissionRetry?.cancel()
        print("👋 SuperDimmer terminating - cleaning up...")
        
        // ============================================================
        // Stop hang detection (Feb 5, 2026)
        // ============================================================
        // Log final hang count and stop the watchdog timer
        MainThreadHangDetector.shared.stopMonitoring()
        
        // ============================================================
        // Full cleanup of dimming coordinator
        // ============================================================
        // Use cleanup() instead of stop() to actually destroy overlays
        // stop() only hides them for quick re-enable
        dimmingCoordinator?.cleanup()
        print("✓ Dimming coordinator cleaned up")
        
        // ============================================================
        // Stop auto-hide manager
        // ============================================================
        autoHideManager?.stop()
        print("✓ Auto-hide manager stopped")
        
        // ============================================================
        // Stop auto-minimize manager
        // ============================================================
        autoMinimizeManager?.stop()
        print("✓ Auto-minimize manager stopped")
        
        // ============================================================
        // Restore color temperature to default
        // ============================================================
        colorTemperatureManager?.restore()
        print("✓ Color temperature restored")
        
        // ============================================================
        // Restore gamma to defaults
        // ============================================================
        // If we had modified color temperature, reset to normal
        // CGDisplayRestoreColorSyncSettings(kCGNullDirectDisplay) // For all displays
        print("✓ Display gamma restored")
        
        // ============================================================
        // Save settings
        // ============================================================
        SettingsManager.shared.save()
        print("✓ Settings saved")
        
        print("👋 SuperDimmer cleanup complete, goodbye!")
    }
    
    /**
     Called when the app becomes active (user switched to it or clicked menu bar).
     
     POTENTIAL USE:
     - Resume analysis if it was paused
     - Refresh permission status
     - Update UI to reflect current state
     */
    func applicationDidBecomeActive(_ notification: Notification) {
        guard let permissions = permissionManager else { return }
        permissionRetry?.cancel()
        let screenGranted = permissions.refreshScreenRecordingPermission()
        let accessibilityGranted = permissions.refreshAccessibilityPermission()
        guard !screenGranted || !accessibilityGranted else { return }

        // System Settings can finish applying a grant just after activation.
        let retry = DispatchWorkItem { [weak permissions] in
            permissions?.refreshScreenRecordingPermission()
            permissions?.refreshAccessibilityPermission()
        }
        permissionRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: retry)
    }
    
    /**
     Called when the app loses active status.
     
     NOTE: We do NOT pause dimming when the app loses focus.
     The whole point is to dim bright content while using OTHER apps.
     
     POTENTIAL USE:
     - Could reduce analysis frequency to save battery
     - Could pause if user explicitly requests "pause when app not visible"
     */
    func applicationWillResignActive(_ notification: Notification) {
        // Intentionally empty - dimming continues when app not focused
    }
    
    // ================================================================
    // MARK: - Initialization Helpers
    // ================================================================
    
    /**
     Initializes the dimming coordinator.
     
     Called either:
     1. During launch if permission already granted
     2. After user grants screen recording permission
     3. When user toggles dimming ON
     
     NOTE: This just creates the coordinator - call start() separately
     to actually begin dimming. This avoids race conditions.
     */
    func initializeDimmingCoordinator() {
        guard dimmingCoordinator == nil else {
            print("⚠️ DimmingCoordinator already initialized")
            return
        }
        
        print("🔧 Initializing DimmingCoordinator...")
        dimmingCoordinator = DimmingCoordinator()
        print("✓ DimmingCoordinator initialized (call start() to begin)")
    }
    
    private func setupPermissionObservers() {
        permissionManager?.$screenRecordingGranted
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] granted in
                self?.screenRecordingPermissionChanged(granted: granted)
            }
            .store(in: &cancellables)

        permissionManager?.$accessibilityGranted
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] granted in
                guard self?.dimmingCoordinator?.isRunning == true else { return }
                let observer = AccessibilityFocusObserver.shared
                // Only an active intelligent session installs a focus callback.
                guard observer.onFocusChanged != nil else { return }
                if granted {
                    observer.startObserving()
                } else {
                    observer.stopObserving()
                }
            }
            .store(in: &cancellables)
    }

    /// Keep the chosen mode and the user's pause/off state across access changes.
    func screenRecordingPermissionChanged(granted: Bool) {
        dimmingCoordinator?.applyScreenRecordingChange(granted: granted)
    }

    // ================================================================
    // MARK: - Settings Observers
    // ================================================================
    
    /**
     Sets up observers for settings that need AppDelegate to respond.
     
     Most importantly, we observe isDimmingEnabled so we can start/stop
     the dimming coordinator when the user toggles it in the UI.
     */
    private func setupSettingsObservers() {
        // Observe isDimmingEnabled changes from the UI
        SettingsManager.shared.$isDimmingEnabled
            .dropFirst() // Skip initial value - we handle it separately below
            .sink { [weak self] enabled in
                self?.handleDimmingToggled(enabled)
            }
            .store(in: &cancellables)
        
        // Observe autoHideEnabled changes from the UI
        SettingsManager.shared.$autoHideEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                if enabled {
                    self?.autoHideManager?.start()
                    print("✓ Auto-hide started")
                } else {
                    self?.autoHideManager?.stop()
                    print("✓ Auto-hide stopped")
                }
            }
            .store(in: &cancellables)
        
        // Observe autoMinimizeEnabled changes from the UI
        SettingsManager.shared.$autoMinimizeEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                if enabled {
                    self?.autoMinimizeManager?.start()
                    print("✓ Auto-minimize started")
                } else {
                    self?.autoMinimizeManager?.stop()
                    print("✓ Auto-minimize stopped")
                }
            }
            .store(in: &cancellables)
        
        // IMPORTANT: If dimming was already enabled from a previous session,
        // we need to start it now! The dropFirst() skips the initial value,
        // so we check manually here.
        if SettingsManager.shared.isDimmingEnabled {
            print("✓ Dimming was already enabled - starting now")
            // Small delay to ensure everything is initialized
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard SettingsManager.shared.isDimmingEnabled else { return }
                self?.handleDimmingToggled(true)
            }
        }
        
        print("✓ Settings observers setup")
    }
    
    /**
     Handles when user toggles dimming on/off in the UI.
     
     - Parameter enabled: Whether dimming should be enabled
     
     NOTE: For MVP (Phase 1), we use simple full-screen dimming which does
     NOT require screen recording permission. Permission is only needed for
     Phase 2 intelligent brightness detection. So we start dimming regardless
     of permission status.
     
     FIX (Jan 7, 2026): Removed debouncing - no longer needed!
     The coordinator now uses hide/show instead of create/destroy for overlays,
     which is inherently safe for rapid toggling.
     */
    private func handleDimmingToggled(_ enabled: Bool) {
        print("🔄 Dimming toggled: \(enabled ? "ON" : "OFF")")
        
        if enabled {
            // User wants dimming ON
            // Ensure coordinator exists
            if dimmingCoordinator == nil {
                print("🔧 Creating DimmingCoordinator...")
                initializeDimmingCoordinator()
            }
            
            print("▶️ Starting dimming...")
            dimmingCoordinator?.start()
        } else {
            // User wants dimming OFF
            print("⏹️ Stopping dimming...")
            dimmingCoordinator?.stop()
        }
    }
    
    // ================================================================
    // MARK: - Preferences Window
    // ================================================================
    
    /**
     Shows the preferences window.
     
     FIX (Jan 8, 2026): SwiftUI's Settings scene + NSApp.sendAction doesn't work
     reliably for menu bar apps. We create our own NSWindow with PreferencesView.
     
     This method:
     1. Creates the window if it doesn't exist
     2. Centers it on screen
     3. Brings it to front
     4. Activates the app (so it gets focus)
     */
    func showPreferencesWindow() {
        // Activate the app to bring it to foreground
        NSApp.activate(ignoringOtherApps: true)
        
        // If window already exists and is visible, just bring it to front
        if let window = preferencesWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        
        // Create the preferences view with environment object
        let preferencesView = PreferencesView()
            .environmentObject(SettingsManager.shared)
        
        // Create hosting controller
        let hostingController = NSHostingController(rootView: preferencesView)
        
        // Create window
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 550, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        
        window.title = "SuperDimmer Preferences"
        window.contentViewController = hostingController
        window.center()
        window.setFrameAutosaveName("SuperDimmerPreferences")
        
        // Set min/max size constraints for resizable window
        // MIN SIZE: Ensures the window doesn't get too small to be usable
        // MAX SIZE: Width is constrained to prevent overly wide window, but height is
        // unconstrained (using .greatestFiniteMagnitude) so user can expand vertically
        // as much as needed - especially useful for long settings panels like SuperSpaces
        window.minSize = NSSize(width: 550, height: 400)
        window.maxSize = NSSize(width: 900, height: CGFloat.greatestFiniteMagnitude)
        
        // Make it a proper preferences window
        window.isReleasedWhenClosed = false
        window.level = .normal
        
        // Store reference and show
        preferencesWindow = window
        window.makeKeyAndOrderFront(nil)
        
        print("📋 Preferences window opened")
    }
}

// ====================================================================
// MARK: - App Delegate Extension for Menu Bar Access
// ====================================================================

/**
 Extension to provide convenient access to the app delegate from anywhere.
 
 Usage: AppDelegate.shared?.menuBarController
 
 WHY THIS PATTERN:
 - Avoids passing references through many layers
 - Standard pattern for accessing app-wide services
 
 FIX (Jan 8, 2026): Changed from force cast (as!) to safe cast (as?)
 because SwiftUI's lifecycle wraps our AppDelegate in SwiftUI.AppDelegate.
 The NSApplication.shared.delegate might not be directly castable.
 We now use a static instance reference instead.
 */
extension AppDelegate {
    /// Singleton instance reference, set in applicationDidFinishLaunching
    /// This avoids the unsafe cast that crashes with SwiftUI lifecycle
    static private(set) var shared: AppDelegate?
    
    /// Store the instance reference on launch
    func storeSharedInstance() {
        AppDelegate.shared = self
    }
}

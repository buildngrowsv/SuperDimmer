/**
 ====================================================================
 DimmingCoordinator.swift
 Main controller orchestrating the dimming pipeline
 ====================================================================
 
 PURPOSE:
 This is the "brain" of SuperDimmer. It coordinates all the pieces:
 - Window tracking (what windows are visible)
 - Brightness analysis (which windows are bright)
 - Overlay management (creating/updating dim overlays)
 
 The coordinator runs a loop that:
 1. Gets list of visible windows
 2. Analyzes brightness of each window
 3. Makes dimming decisions based on threshold and rules
 4. Updates overlays accordingly
 
 ARCHITECTURE:
 The coordinator follows a clean architecture pattern:
 - Services provide data (WindowTrackerService, ScreenCaptureService)
 - Engine processes data (BrightnessAnalysisEngine)
 - Manager handles output (OverlayManager)
 - Coordinator orchestrates the flow
 
 This separation allows testing each component independently and
 makes the system easier to understand and maintain.
 
 ====================================================================
 Created: January 7, 2026
 Version: 1.0.0
 ====================================================================
 */

import Foundation
import AppKit
import Combine
import os.log

// MARK: - Debug Logging
// Writing to a file for reliable debugging since NSLog/print don't always appear
fileprivate func debugLog(_ message: String) {
    let logFile = "/tmp/superdimmer_debug.log"
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] \(message)\n"
    
    if let handle = FileHandle(forWritingAtPath: logFile) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8)!)
        handle.closeFile()
    } else {
        FileManager.default.createFile(atPath: logFile, contents: line.data(using: .utf8))
    }
}

// ====================================================================
// MARK: - Dimming Coordinator
// ====================================================================

/**
 Orchestrates the brightness detection and dimming overlay system.
 
 LIFECYCLE:
 1. Create instance (via AppDelegate after permission granted)
 2. Call start() to begin the analysis loop
 3. Loop runs continuously at configured interval
 4. Call stop() when done (app quit or feature disabled)
 
 THREADING:
 The coordinator does analysis work on a background queue but
 updates UI (overlays) on the main queue.
 */
/// FIX (Feb 5, 2026): Private logger for DimmingCoordinator tracking operations.
/// Replaced print() with os.log to stop logging quarantine.
private let coordinatorLogger = Logger(subsystem: "com.superdimmer.app", category: "tracking")

final class DimmingCoordinator: ObservableObject {
    
    // ================================================================
    // MARK: - Properties
    // ================================================================
    
    /**
     Timer that fires the brightness analysis loop at regular intervals.
     This is the "heavy" operation - screenshots and brightness detection.
     Runs at `scanInterval` (default 2.0 seconds).
     */
    private var analysisTimer: Timer?
    
    /**
     Timer that fires window tracking updates at regular intervals.
     This is "lightweight" - just window enumeration and overlay position updates.
     Runs at `windowTrackingInterval` (default 0.5 seconds).
     
     Handles:
     - Updating overlay positions as windows move
     - Z-order updates when focus changes
     - Removing overlays for hidden/minimized windows
     */
    private var windowTrackingTimer: Timer?
    
    /**
     High-frequency tracking timer for smooth window dragging.
     
     FIX (Jan 21, 2026): When windows are being actively dragged, the standard
     0.5s tracking interval causes overlays to "skip ahead" instead of smoothly
     following. This timer runs at 60fps (16.67ms) but only activates when
     active window movement is detected.
     
     This provides smooth overlay tracking during drags without the CPU overhead
     of constantly running at 60fps when windows are stationary.
     */
    private var highFrequencyTrackingTimer: Timer?
    
    /**
     Timestamp of last high-frequency tracking check.
     
     Used to determine if we should keep the high-frequency timer running.
     If no windows have moved for 1 second, we stop the high-frequency timer
     to save CPU.
     */
    private var lastWindowMovementTime: CFAbsoluteTime = 0
    
    /**
     Whether the coordinator is currently running.
     */
    private(set) var isRunning: Bool = false
    private var usesIntelligentDimming = false
    
    /**
     Current detection status - used by UI to show real-time feedback.
     Published so SwiftUI views can observe it.
     */
    @Published private(set) var detectionStatus = DetectionStatus()
    
    /**
     The overlay manager for creating/updating dim windows.
     */
    private let overlayManager: OverlayManager
    
    /**
     Current configuration (from settings).
     Cached for performance - updated when settings change.
     */
    private var configuration: DimmingConfiguration
    
    /**
     Combine subscriptions for settings observation.
     */
    private var cancellables = Set<AnyCancellable>()
    
    /**
     Background queue for brightness analysis.
     Analysis is CPU-intensive, so we offload it from main thread.
     Used in Phase 2 for intelligent per-window analysis.
     */
    private let analysisQueue = DispatchQueue(
        label: "com.superdimmer.analysis",
        qos: .userInitiated
    )
    
    /**
     Global mouse click monitor.
     
     FIX (Jan 8, 2026): We need to detect ALL mouse clicks, not just app switches.
     When user clicks anywhere - even within the same window - we need to reorder
     overlays because the click might have changed window z-order.
     
     NSWorkspace.didActivateApplicationNotification only fires when switching apps,
     not when clicking within the same app or reordering windows within an app.
     */
    private var mouseClickMonitor: Any?
    
    /**
     Debounce work item for mouse click analysis.
     
     FIX (Jan 8, 2026): Added to prevent EXC_BAD_ACCESS crash.
     Without debouncing, rapid mouse clicks would trigger multiple overlapping
     analysis cycles, causing race conditions in overlay management.
     Only the last click in a rapid series will trigger analysis.
     */
    private var pendingClickAnalysis: DispatchWorkItem?
    
    /**
     Timestamp of last analysis to prevent too-frequent runs.
     */
    private var lastAnalysisTime: CFAbsoluteTime = 0
    
    /**
     Minimum interval between analysis runs (in seconds).
     Prevents rapid analysis from mouse clicks causing overlay churn.
     */
    private let minAnalysisInterval: CFAbsoluteTime = 0.3
    
    /**
     Space change monitor for space-aware decay freezing.
     
     FEATURE (Jan 21, 2026): Space-aware decay freezing
     Monitors when user switches between macOS Spaces and notifies
     WindowInactivityTracker to freeze/resume decay timers accordingly.
     
    This prevents windows on non-visible spaces from continuing to dim
    when they're not actually visible to the user.
    
    SINGLETON FIX (Jan 26, 2026): Now using SpaceChangeMonitor.shared instead of instance property.
    */
    
    /**
     Rotating index for serialized window captures.
     
     PERFORMANCE FIX (Jan 26, 2026): Serialize window captures to prevent WindowServer timeouts
     Instead of capturing all windows simultaneously (which overwhelms WindowServer and causes
     SLSWindowListCreateImageProxying timeout errors), we capture ONE window per analysis cycle
     and rotate through the window list.
     
     WHY THIS FIXES THE TIMEOUT ISSUE:
     - Before: 10-20 simultaneous CGWindowListCreateImage calls → WindowServer overwhelmed
     - After: 1 capture per cycle → WindowServer can handle the load
     - Cached windows still use their cached analysis (no capture needed)
     - Only cache misses trigger actual captures, and we serialize those
     
     TRADE-OFF:
     - Slower to detect new bright windows (takes N cycles for N windows)
     - But this is acceptable because:
     1. Most windows hit cache (no capture needed)
     2. User doesn't notice 2-4 second delay for new windows
     3. Prevents system-wide performance degradation
     */
    private var windowCaptureIndex: Int = 0
    
    /**
     Maximum windows to capture per analysis cycle.
     
     PERFORMANCE FIX (Jan 26, 2026): Limit simultaneous captures
     Even with serialization, we limit to 3 captures per cycle as a safety net.
     This ensures we never overwhelm WindowServer even if cache is cold.
     */
    private let maxCapturesPerCycle: Int = 3
    
    // ================================================================
    // MARK: - Analysis Cache (Performance Optimization)
    // ================================================================
    
    /**
     Cached analysis result for a window.
     
     OPTIMIZATION (Jan 8, 2026): We cache analysis results to avoid re-analyzing
     windows that haven't changed. This significantly reduces CPU usage because
     screen capture is expensive.
     
     Re-analysis is triggered when:
     - Window bounds change (moved or resized)
     - Window becomes frontmost (user clicked it)
     - Cache expires (every 10 seconds, in case content changed)
     */
    private struct CachedAnalysis {
        /// The detected bright regions for this window
        let regions: [BrightRegionDetector.BrightRegion]
        
        /// Hash of window bounds when analyzed (for change detection)
        let boundsHash: Int
        
        /// Whether window was frontmost when analyzed
        let wasFrontmost: Bool
        
        /// When this cache entry was created
        let timestamp: Date
        
        /// Owner PID (for hybrid z-ordering)
        let ownerPID: pid_t
        
        /// Window name (for debugging)
        let windowName: String
        
        /// Check if cache is still valid for the given window state
        func isValid(for window: TrackedWindow, isFrontmost: Bool, maxAge: TimeInterval = 10.0) -> Bool {
            // Expired?
            if Date().timeIntervalSince(timestamp) > maxAge {
                return false
            }
            
            // Bounds changed? (window moved or resized)
            let currentBoundsHash = window.bounds.hashValue
            if currentBoundsHash != boundsHash {
                return false
            }
            
            // Frontmost status changed? (user clicked this window)
            // We re-analyze when window becomes frontmost in case content scrolled
            if isFrontmost && !wasFrontmost {
                return false
            }
            
            return true
        }
    }
    
    /// Cache of analysis results, keyed by window ID
    private var analysisCache: [CGWindowID: CachedAnalysis] = [:]
    
    /// How long to keep cache entries before forcing re-analysis (seconds)
    private let cacheMaxAge: TimeInterval = 10.0
    
    // NOTE: Thread safety for start/stop is handled via objc_sync_enter/exit
    // since these methods must run on main thread anyway (UI operations).
    
    // ================================================================
    // MARK: - Initialization
    // ================================================================
    
    /**
     Creates a new DimmingCoordinator.
     
     The coordinator is created but not started. Call start() to
     begin the analysis loop.
     */
    init() {
        // Load initial configuration from settings
        self.configuration = DimmingConfiguration.fromSettings()
        
        // Get the shared overlay manager
        self.overlayManager = OverlayManager.shared
        
        // Set up settings observers
        setupSettingsObservers()
        
        // FEATURE (Jan 21, 2026): Start space change monitoring for decay freezing
        // When user switches spaces, we need to freeze decay timers for windows
        // on the old space and resume timers for windows on the new space
        setupSpaceMonitoring()
        
        print("✓ DimmingCoordinator initialized")
    }
    
    deinit {
        stop()
        print("✓ DimmingCoordinator deallocated")
    }
    
    // ================================================================
    // MARK: - Start/Stop
    // ================================================================
    
    /**
     Starts the dimming analysis loop.
     
     This begins the continuous cycle of:
     1. Capturing screen/windows
     2. Analyzing brightness
     3. Creating/updating overlays
     
     The loop runs at the interval specified in settings (default 1 second).
     
     THREADING: Must be called from main thread (UI operations).
     
     FIX (Jan 7, 2026): We now SHOW existing overlays instead of creating new ones.
     Creating/destroying overlays on every toggle caused race conditions and crashes.
     The overlays are created once and then shown/hidden for performance and stability.
     */
    func start() {
        guard !isRunning else {
            print("⚠️ DimmingCoordinator already running")
            return
        }
        
        debugLog("▶️ Starting DimmingCoordinator...")
        isRunning = true
        
        // Check if we should use intelligent mode
        // If intelligent mode is enabled AND we have permission, don't create full-screen overlays
        // Instead, let the analysis loop create per-window or per-region overlays
        let intelligentEnabled = SettingsManager.shared.intelligentDimmingEnabled
        let hasPermission = PermissionManager.shared.screenRecordingGranted
        let useIntelligentMode = intelligentEnabled && hasPermission
        usesIntelligentDimming = useIntelligentMode
        
        debugLog("▶️ Starting: intelligentEnabled=\(intelligentEnabled), hasPermission=\(hasPermission), useIntelligentMode=\(useIntelligentMode)")
        
        if useIntelligentMode {
            // INTELLIGENT MODE: Don't create full-screen overlays
            // The analysis loop will create per-window or per-region overlays
            print("▶️ Intelligent mode - overlays will be created by analysis loop")
            
            // Remove any existing full-screen overlays
            overlayManager.disableFullScreenDimming()
            
            // FIX (Mar 2, 2026): Activate overlay system for intelligent mode.
            // disableFullScreenDimming() sets isActive = false, but
            // applyRegionDimmingDecisions() and applyDecayDimming() guard on isActive.
            // Without this call, all zone dimming overlays were silently discarded
            // because isActive stayed false throughout the entire intelligent mode session.
            overlayManager.activateForIntelligentMode()
            
            // Run analysis immediately (don't wait for timer)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.performAnalysisCycle()
            }
        } else {
            // SIMPLE MODE: Full-screen dimming
            print("▶️ Simple mode - creating full-screen overlays")
            
            // FIX (Jan 9, 2026): Read directly from SettingsManager for live updates
            let dimLevel = CGFloat(SettingsManager.shared.globalDimLevel)
            print("📺 Dim level: \(dimLevel)")
            
            // Only show display overlays. Window and region overlays from
            // the previous mode must remain hidden after access is revoked.
            overlayManager.enableFullScreenDimming(dimLevel: dimLevel)
        }
        
        // Schedule the analysis timer (only if not already scheduled)
        // This is the "heavy" timer - screenshots and brightness analysis
        if analysisTimer == nil {
            analysisTimer = Timer.scheduledTimer(
                withTimeInterval: configuration.scanInterval,
                repeats: true
            ) { [weak self] _ in
                self?.performAnalysisCycle()
            }
            RunLoop.current.add(analysisTimer!, forMode: .common)
        }
        
        // Schedule window tracking timer (lightweight, runs more frequently)
        // This handles overlay position/z-order updates without expensive screenshots
        if windowTrackingTimer == nil && useIntelligentMode {
            let trackingInterval = SettingsManager.shared.windowTrackingInterval
            windowTrackingTimer = Timer.scheduledTimer(
                withTimeInterval: trackingInterval,
                repeats: true
            ) { [weak self] _ in
                self?.performWindowTracking()
            }
            RunLoop.current.add(windowTrackingTimer!, forMode: .common)
            print("📍 Window tracking timer started (interval: \(trackingInterval)s)")
        }
        
        // ================================================================
        // INSTANT FOCUS DETECTION via Accessibility API (Jan 13, 2026)
        // ================================================================
        // Uses AXObserver to get INSTANT (<10ms) notification when window focus changes.
        // Much faster than the mouse click monitor which had 20-60ms delay.
        //
        // The AccessibilityFocusObserver watches kAXFocusedWindowChangedNotification
        // on all running apps, which fires immediately when any window gains focus.
        if useIntelligentMode {
            let focusObserver = AccessibilityFocusObserver.shared
            focusObserver.onFocusChanged = { [weak self] _ in
                guard let self = self, self.isRunning else { return }
                
                // INSTANT z-order update - no async dispatch needed, already on main thread
                self.overlayManager.updateOverlayLevelsForFrontmostApp()
                
                // Debounced analysis (don't need to re-screenshot on every click)
                self.pendingClickAnalysis?.cancel()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self = self, self.isRunning else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    guard now - self.lastAnalysisTime >= self.minAnalysisInterval else { return }
                    self.analysisQueue.async {
                        self.performPerRegionAnalysis()
                    }
                }
                self.pendingClickAnalysis = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
            }
            focusObserver.startObserving()
            print("🔍 Accessibility focus observer started (instant window focus detection)")
        }
        
        // FALLBACK: Global mouse click monitor for apps that don't support AX
        // This is a backup - most focus changes will be caught by AccessibilityFocusObserver
        // but some edge cases (clicking within same window, etc.) might need this.
        if mouseClickMonitor == nil && useIntelligentMode {
            mouseClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                guard let self = self, self.isRunning else { return }
                
                // DEBOUNCE: Cancel any pending analysis from previous click
                self.pendingClickAnalysis?.cancel()
                
                // Z-order update (may be redundant with AX observer, but fast operation)
                self.overlayManager.updateOverlayLevelsForFrontmostApp()
                
                // DEBOUNCE: Schedule analysis with delay
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self = self, self.isRunning else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    guard now - self.lastAnalysisTime >= self.minAnalysisInterval else { return }
                    self.analysisQueue.async {
                        self.performPerRegionAnalysis()
                    }
                }
                self.pendingClickAnalysis = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
            }
            print("🖱️ Global mouse click monitor installed (fallback)")
        }
        
        print("▶️ DimmingCoordinator started (interval: \(configuration.scanInterval)s)")
    }
    
    /**
     Stops the dimming analysis loop.
     
     HIDES overlays (doesn't destroy them) and stops the timer.
     Called when:
     - User disables dimming
     
     For full cleanup (app quit), use cleanup() instead.
     
     THREADING: Must be called from main thread (UI operations).
     
     FIX (Jan 7, 2026): Changed from removeAllOverlays() to hideAllOverlays().
     This prevents race conditions when rapidly toggling - the windows stay alive
     and are just shown/hidden, which is much more stable.
     */
    func stop() {
        guard isRunning else {
            print("⚠️ DimmingCoordinator not running, nothing to stop")
            return
        }
        
        print("⏹️ Stopping DimmingCoordinator...")
        isRunning = false
        usesIntelligentDimming = false
        detectionStatus = DetectionStatus()
        cachedScreenBrightness = nil
        
        // Stop all timers
        analysisTimer?.invalidate()
        analysisTimer = nil
        
        windowTrackingTimer?.invalidate()
        windowTrackingTimer = nil
        
        // FIX (Jan 21, 2026): Stop high-frequency tracking timer
        highFrequencyTrackingTimer?.invalidate()
        highFrequencyTrackingTimer = nil
        
        // Stop accessibility focus observer
        AccessibilityFocusObserver.shared.stopObserving()
        AccessibilityFocusObserver.shared.onFocusChanged = nil
        print("🔍 Accessibility focus observer stopped")
        
        // Remove mouse click monitor
        if let monitor = mouseClickMonitor {
            NSEvent.removeMonitor(monitor)
            mouseClickMonitor = nil
            print("🖱️ Global mouse click monitor removed")
        }
        
        // FIX (Feb 26, 2026): Cancel any pending debounced analysis work items.
        // Without this, a DispatchWorkItem dispatched via asyncAfter from a mouse click
        // or AX focus change could fire AFTER stop(), dispatching a new analysis cycle
        // to the analysisQueue and re-creating decay overlays on a "paused" system.
        pendingClickAnalysis?.cancel()
        pendingClickAnalysis = nil
        
        // FIX: HIDE overlays instead of destroying them
        // This allows quick re-enable without recreation overhead
        overlayManager.hideAllOverlays()
        
        // FIX (Feb 26, 2026): Also remove all decay overlays entirely.
        // hideAllOverlays() hides them via orderOut(nil), but if any in-flight
        // applyDecayDimming call runs on the analysisQueue after this point,
        // it could re-show existing overlays from the decayOverlays dictionary.
        // Clearing them here means there's nothing to re-show.
        // The OverlayManager.applyDecayDimming now also checks isActive, but this
        // belt-and-suspenders approach ensures robustness.
        overlayManager.removeAllDecayOverlays()
        
        // Clear analysis cache (will rebuild on next start)
        analysisCache.removeAll()
        
        print("⏹️ DimmingCoordinator stopped (overlays hidden, decay cleared, cache cleared)")
    }
    
    /**
     Full cleanup - destroys all overlays.
     Called only when app is quitting.
     */
    func cleanup() {
        print("🧹 DimmingCoordinator cleanup...")
        isRunning = false
        analysisTimer?.invalidate()
        analysisTimer = nil
        
        // Stop accessibility focus observer
        AccessibilityFocusObserver.shared.stopObserving()
        AccessibilityFocusObserver.shared.onFocusChanged = nil
        
        // Remove mouse click monitor
        if let monitor = mouseClickMonitor {
            NSEvent.removeMonitor(monitor)
            mouseClickMonitor = nil
        }
        
        overlayManager.removeAllOverlays()
        print("🧹 DimmingCoordinator cleanup complete")
    }
    
    /**
     Updates debug borders on all existing overlays.
     
     Call this when the debugOverlayBorders setting changes to update
     all visible overlays without recreating them.
     */
    func updateDebugBorders() {
        overlayManager.updateAllDebugBorders()
    }
    
    // ================================================================
    // MARK: - Analysis Loop
    // ================================================================
    
    /// Restart only on an effective mode change. A grant must never unpause
    /// dimming, and revocation must immediately retire intelligent overlays.
    func applyScreenRecordingChange(granted: Bool) {
        guard isRunning, SettingsManager.shared.isDimmingEnabled else { return }
        let wantsIntelligent = SettingsManager.shared.intelligentDimmingEnabled
        guard usesIntelligentDimming != (wantsIntelligent && granted) else { return }
        stop()
        start()
    }

    /**
     Performs one cycle of brightness analysis.
     
     This is called by the timer at regular intervals.
     
     MODES:
     - Simple mode: Full-screen overlay with global dim level (Phase 1)
     - Intelligent mode: Per-window analysis and targeted overlays (Phase 2)
     
     We use intelligent mode if:
     1. intelligentDimmingEnabled setting is true
     2. Screen Recording permission is granted
     
     Otherwise, we fall back to simple mode.
     */
    func performAnalysisCycle() {
        guard isRunning else { return }
        
        // MEMORY MONITORING (Jan 25, 2026): Track memory usage during analysis
        // This helps verify that our autoreleasepool fixes are working
        let memoryBefore = getMemoryUsage()
        
        // Check if we should use intelligent mode
        let intelligentEnabled = SettingsManager.shared.intelligentDimmingEnabled
        let permissions = PermissionManager.shared
        let hasPermission = (intelligentEnabled || SettingsManager.shared.superDimmingAutoEnabled)
            && permissions.refreshScreenRecordingPermission()
        let useIntelligentMode = intelligentEnabled && hasPermission
        if useIntelligentMode != usesIntelligentDimming {
            applyScreenRecordingChange(granted: hasPermission)
            return
        }
        
        // Debug output - writing to file for reliable capture
        debugLog("🔄 Analysis cycle: intelligent=\(intelligentEnabled), permission=\(hasPermission), mode=\(useIntelligentMode ? "INTELLIGENT" : "SIMPLE")")
        
        if useIntelligentMode {
            // Phase 2: Intelligent per-window dimming
            performIntelligentAnalysis()
        } else {
            // Phase 1: Simple mode (full-screen dimming)
            // If Auto mode is enabled, dim level adjusts based on screen brightness
            // Otherwise uses static globalDimLevel from settings
            let currentDimLevel = hasPermission ? getEffectiveDimLevel() : CGFloat(SettingsManager.shared.globalDimLevel)
            DispatchQueue.main.async { [weak self] in
                self?.overlayManager.updateAllOverlayLevels(currentDimLevel)
            }
        }
        
        // MEMORY MONITORING: Log memory delta
        // With autoreleasepool fixes, delta should be < 10 MB per cycle
        // Without fixes, delta could be 50-100 MB per cycle
        let memoryAfter = getMemoryUsage()
        let deltaMB = Double(Int64(memoryAfter) - Int64(memoryBefore)) / 1_000_000.0
        
        // Only log if delta is significant (> 5 MB)
        if abs(deltaMB) > 5.0 {
            logMemoryDelta(before: memoryBefore, after: memoryAfter, operation: "Analysis Cycle")
        }
    }
    
    // ================================================================
    // MARK: - Simple Mode (MVP) - No longer needed, handled in start()
    // ================================================================
    
    // NOTE: startSimpleMode() and applySimpleDimming() were removed.
    // Overlay creation is now done synchronously in start() to prevent
    // race conditions. The timer's performAnalysisCycle() handles updates.
    
    // ================================================================
    // MARK: - Intelligent Mode (Phase 2)
    // ================================================================
    
    /**
     Performs full intelligent brightness analysis.
     
     DETECTION MODES:
     - perWindow: Analyzes entire window, dims whole window if bright
     - perRegion: Finds bright areas WITHIN windows, dims only those regions
     
     This is dispatched to analysisQueue for performance.
     
     FIX (Jan 8, 2026): Added throttling and lastAnalysisTime tracking
     to prevent rapid analysis from mouse clicks causing overlay churn.
     */
    private func performIntelligentAnalysis() {
        let analysisStart = CFAbsoluteTimeGetCurrent()
        
        // THROTTLE: Skip if we just ran analysis very recently
        // This prevents rapid calls from timer + mouse clicks overlapping
        if analysisStart - lastAnalysisTime < minAnalysisInterval * 0.5 {
            return
        }
        
        analysisQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.usesIntelligentDimming else { return }
            
            // Track when analysis actually runs
            self.lastAnalysisTime = CFAbsoluteTimeGetCurrent()
            
            let detectionMode = SettingsManager.shared.detectionMode
            
            switch detectionMode {
            case .perWindow:
                self.performPerWindowAnalysis()
            case .perRegion:
                self.performPerRegionAnalysis()
            }
            
            let totalTime = (CFAbsoluteTimeGetCurrent() - analysisStart) * 1000
            if totalTime > 500 {
                // Only log if analysis is slow (>500ms)
                debugLog("⏱️ Analysis took \(String(format: "%.0f", totalTime))ms")
            }
        }
    }
    
    /**
     Per-Window mode: Analyzes entire window brightness.
     
     If a window's average brightness exceeds threshold, dim the whole window.
     This is simpler and faster but less precise.
     */
    private func performPerWindowAnalysis() {
        debugLog("🔍 Starting PerWindow analysis...")
        let startTime = CFAbsoluteTimeGetCurrent()
        
        // 1. Get visible windows
        let windows = WindowTrackerService.shared.getVisibleWindows()
        debugLog("🔍 Found \(windows.count) visible windows")
        
        guard !windows.isEmpty else {
            debugLog("⚠️ No visible windows found")
            return
        }
        
        // 2. Check screen capture permission
        guard ScreenCaptureService.shared.hasPermission else {
            debugLog("⚠️ No screen capture permission - using simple mode")
            return
        }
        
        // 3. Analyze brightness for each window
        var decisions: [DimmingDecision] = []
        let screenCapture = ScreenCaptureService.shared
        let analysisEngine = BrightnessAnalysisEngine.shared
        // FIX (Jan 9, 2026): Read directly from SettingsManager for live updates
        // Previously used cached self.configuration which didn't update when settings changed
        let threshold = Float(SettingsManager.shared.brightnessThreshold)
        debugLog("🔍 Using threshold: \(threshold)")
        
        // PERFORMANCE FIX (Jan 26, 2026): Serialize window captures to prevent WindowServer timeouts
        var capturesThisCycle = 0
        
        for var window in windows {
            // SERIALIZATION: Check if we've hit our capture limit for this cycle
            if capturesThisCycle >= maxCapturesPerCycle {
                debugLog("⏸️ Reached capture limit (\(maxCapturesPerCycle)) for this cycle, deferring window \(window.id)")
                // Skip this window for now, will capture in next cycle
                continue
            }
            
            // MEMORY FIX (Jan 25, 2026): Wrap capture and analysis in autoreleasepool
            // This ensures windowImage CGImage is released immediately after analysis,
            // preventing memory accumulation. Each window capture can be 20-50 MB for large windows.
            // Without autoreleasepool, these images stay in memory until the run loop drains,
            // causing memory to spike to 300+ MB.
            //
            // PERFORMANCE FIX (Jan 26, 2026): Combined with serialization above
            // We now only capture maxCapturesPerCycle windows per cycle, preventing WindowServer timeouts.
            autoreleasepool {
                // Increment capture counter BEFORE attempting capture
                capturesThisCycle += 1
                
                // Capture window content
                guard let windowImage = screenCapture.captureWindow(window.id) else {
                    debugLog("⚠️ Could not capture window \(window.id) (\(window.ownerName))")
                    return  // Early return from autoreleasepool
                }
                
                // Analyze brightness
                if let brightness = analysisEngine.averageLuminance(of: windowImage) {
                    window.brightness = brightness
                    
                    let shouldDim = brightness > threshold
                    debugLog("🔍 Window '\(window.ownerName)': brightness=\(brightness), threshold=\(threshold), shouldDim=\(shouldDim)")
                    
                    // Make dimming decision
                    let decision = self.makeDimmingDecision(
                        for: window,
                        brightness: brightness,
                        threshold: threshold
                    )
                    decisions.append(decision)
                }
            } // windowImage and all intermediate CGImages are released HERE
        }
        
        let analysisTime = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        debugLog("🔍 [PerWindow] Analyzed \(windows.count) windows in \(String(format: "%.1f", analysisTime))ms, \(decisions.count) decisions")
        
        // 4. Apply decisions on main thread
        DispatchQueue.main.async { [weak self] in
            guard self?.usesIntelligentDimming == true else { return }
            self?.overlayManager.applyDimmingDecisions(decisions)
        }
    }
    
    /**
     Per-Region mode: Finds bright areas WITHIN windows.
     
     This is the killer feature! Handles cases like:
     - Dark mode Mail with bright email content
     - Code editor with bright preview pane
     - Any app with mixed bright/dark areas
     
     Creates overlays for specific bright regions, not entire windows.
     
     UPDATE (Jan 8, 2026): Now analyzes ALL visible windows, not just the active one.
     The z-ordering challenge is handled by setting appropriate window levels on overlays.
     User reported that only one Mail window was being dimmed when multiple were visible.
     */
    private func performPerRegionAnalysis() {
        debugLog("🎯 Starting PerRegion analysis...")
        let startTime = CFAbsoluteTimeGetCurrent()
        
        // Update status to show we're analyzing
        DispatchQueue.main.async { [weak self] in
            self?.detectionStatus.isAnalyzing = true
        }
        
        // 1. Get visible windows
        let windows = WindowTrackerService.shared.getVisibleWindows()
        debugLog("🎯 Found \(windows.count) visible windows")
        
        guard !windows.isEmpty else {
            debugLog("⚠️ No visible windows found")
            DispatchQueue.main.async { [weak self] in
                self?.detectionStatus.isAnalyzing = false
            }
            return
        }
        
        // 2. Check screen capture permission
        guard ScreenCaptureService.shared.hasPermission else {
            debugLog("⚠️ No screen capture permission - using simple mode")
            DispatchQueue.main.async { [weak self] in
                self?.detectionStatus.isAnalyzing = false
            }
            return
        }
        
        // 3. Get frontmost app for cache invalidation
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        
        // 4. Detect bright regions within each window (with caching!)
        let screenCapture = ScreenCaptureService.shared
        let regionDetector = BrightRegionDetector.shared
        // FIX (Jan 9, 2026): Read directly from SettingsManager for live updates
        let threshold = Float(SettingsManager.shared.brightnessThreshold)
        let gridSize = SettingsManager.shared.regionGridSize
        
        var allRegionDecisions: [RegionDimmingDecision] = []
        var cacheHits = 0
        var cacheMisses = 0
        
        // Track which windows we're analyzing (for cache cleanup)
        let currentWindowIDs = Set(windows.map { $0.id })
        
        // Register windows with inactivity tracker for decay dimming
        let inactivityTracker = WindowInactivityTracker.shared
        
        // PERFORMANCE FIX (Jan 26, 2026): Serialize window captures to prevent WindowServer timeouts
        // Instead of capturing all windows in parallel, we limit captures per cycle.
        // This prevents the SLSWindowListCreateImageProxying timeout errors that occur when
        // we overwhelm WindowServer with 10-20 simultaneous capture requests.
        var capturesThisCycle = 0
        
        for window in windows {
            let isFrontmost = window.ownerPID == frontmostPID
            
            // Register window for inactivity tracking
            inactivityTracker.registerWindow(window.id, ownerPID: window.ownerPID, ownerName: window.ownerName)
            
            // If this window is frontmost, mark it as active
            if window.isActive {
                inactivityTracker.windowBecameActive(window.id, ownerPID: window.ownerPID, ownerName: window.ownerName)
            }
            
            // OPTIMIZATION: Check cache first
            if let cached = analysisCache[window.id],
               cached.isValid(for: window, isFrontmost: isFrontmost, maxAge: cacheMaxAge) {
                // Cache hit! Use cached regions
                cacheHits += 1
                
                // Build decisions from cached regions
                for region in cached.regions {
                    let regionRect = region.rect(in: window.bounds)
                    let dimLevel = calculateRegionDimLevel(
                        brightness: region.brightness,
                        threshold: threshold,
                        isActiveWindow: window.isActive
                    )
                    
                    let decision = RegionDimmingDecision(
                        windowID: window.id,
                        windowName: cached.windowName,
                        ownerPID: cached.ownerPID,
                        isFrontmostWindow: window.isActive,
                        regionRect: regionRect,
                        brightness: region.brightness,
                        dimLevel: dimLevel,
                        windowBounds: window.bounds
                    )
                    allRegionDecisions.append(decision)
                }
                continue
            }
            
            // Cache miss - need to capture and analyze
            cacheMisses += 1
            
            // SERIALIZATION: Check if we've hit our capture limit for this cycle
            if capturesThisCycle >= maxCapturesPerCycle {
                debugLog("⏸️ Reached capture limit (\(maxCapturesPerCycle)) for this cycle, deferring window \(window.id)")
                // Skip this window for now, will capture in next cycle
                // Use empty regions for now (no dimming)
                continue
            }
            
            // MEMORY FIX (Jan 25, 2026): Wrap capture and analysis in autoreleasepool
            // This is CRITICAL for memory management in PerRegion mode!
            //
            // WHY THIS MATTERS:
            // - Each window capture creates a CGImage that can be 50-100 MB for large windows
            // - Region detection creates additional intermediate CGImages during downsampling
            // - Without autoreleasepool, these images accumulate in memory until run loop drains
            // - With 10 windows analyzed per cycle, that's 500-1000 MB of temporary memory!
            //
            // SOLUTION:
            // By wrapping in autoreleasepool, all CGImages are released immediately after
            // we extract the region information we need. Memory usage drops from 300+ MB to ~150 MB.
            //
            // PERFORMANCE FIX (Jan 26, 2026): Combined with serialization above
            // We now only capture maxCapturesPerCycle windows per cycle, preventing WindowServer timeouts.
            autoreleasepool {
                // Increment capture counter BEFORE attempting capture
                capturesThisCycle += 1
                
                // Capture window content
                guard let windowImage = screenCapture.captureWindow(window.id) else {
                    debugLog("⚠️ Could not capture window \(window.id) (\(window.ownerName))")
                    return  // Early return from autoreleasepool
                }
                
                // Detect bright regions within this window
                var brightRegions = regionDetector.detectBrightRegions(
                    in: windowImage,
                    threshold: threshold,
                    gridSize: gridSize,
                    minRegionSize: 4
                )
                
                // Filter out regions that are too small in pixel terms
                brightRegions = regionDetector.filterByMinimumSize(brightRegions, windowBounds: window.bounds)
                
                // Cache the results for next cycle
                analysisCache[window.id] = CachedAnalysis(
                    regions: brightRegions,
                    boundsHash: window.bounds.hashValue,
                    wasFrontmost: isFrontmost,
                    timestamp: Date(),
                    ownerPID: window.ownerPID,
                    windowName: window.ownerName
                )
                
                debugLog("🎯 Window '\(window.ownerName)': found \(brightRegions.count) bright regions (fresh analysis, capture \(capturesThisCycle)/\(maxCapturesPerCycle))")
                
                // Create decisions for each bright region
                for region in brightRegions {
                    let regionRect = region.rect(in: window.bounds)
                    let dimLevel = calculateRegionDimLevel(
                        brightness: region.brightness,
                        threshold: threshold,
                        isActiveWindow: window.isActive
                    )
                    
                    let decision = RegionDimmingDecision(
                        windowID: window.id,
                        windowName: window.ownerName,
                        ownerPID: window.ownerPID,
                        isFrontmostWindow: window.isActive,
                        regionRect: regionRect,
                        brightness: region.brightness,
                        dimLevel: dimLevel,
                        windowBounds: window.bounds
                    )
                    allRegionDecisions.append(decision)
                }
            } // windowImage and all intermediate CGImages are released HERE
        }
        
        // 5. Clean up cache entries for windows that no longer exist
        let staleWindowIDs = Set(analysisCache.keys).subtracting(currentWindowIDs)
        for staleID in staleWindowIDs {
            analysisCache.removeValue(forKey: staleID)
        }
        
        // Also clean up inactivity tracker
        inactivityTracker.cleanup(activeWindowIDs: currentWindowIDs)
        
        let analysisTime = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        debugLog("🎯 [PerRegion] Analysis complete: \(allRegionDecisions.count) regions in \(String(format: "%.1f", analysisTime))ms (cache: \(cacheHits) hits, \(cacheMisses) misses)")
        
        // 6. Apply region overlays on main thread and update status
        let regionCount = allRegionDecisions.count
        let windowsAnalyzed = windows.count
        
        // 7. Apply decay dimming to all inactive windows (full-window overlays)
        // FIX (Feb 26, 2026): Check isRunning before applying decay dimming.
        // Without this check, if stop() was called while this analysis was in-flight
        // on the background analysisQueue, we'd apply decay overlays AFTER dimming
        // was paused, making the pause appear broken to the user.
        //
        // FIX (Mar 2, 2026): Also check overlayManager.isActive. When dimming is paused,
        // hideAllOverlays() sets isActive=false. Without this check, we'd call
        // applyDecayDimming() which would log "SKIPPED" hundreds of times (every analysis
        // cycle) producing log spam. Early bail here avoids the no-op call and log noise.
        if usesIntelligentDimming, overlayManager.isActive {
            applyDecayDimmingToWindows(windows)
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.usesIntelligentDimming else {
                debugLog("⚠️ Not running, skipping overlay application")
                return
            }
            
            self.overlayManager.applyRegionDimmingDecisions(allRegionDecisions)
            
            // Update detection status for UI feedback
            self.detectionStatus.isAnalyzing = false
            self.detectionStatus.windowCount = windowsAnalyzed
            self.detectionStatus.regionCount = regionCount
            self.detectionStatus.overlayCount = regionCount
            self.detectionStatus.lastAnalysisTime = Date()
        }
    }
    
    /**
     Calculates dim level for a specific bright region.
     
     NOTE: Decay dimming is handled separately via full-window overlays,
     not applied here to region overlays.
     */
    private func calculateRegionDimLevel(
        brightness: Float,
        threshold: Float,
        isActiveWindow: Bool
    ) -> CGFloat {
        // FIX (Jan 9, 2026): Read directly from SettingsManager for live updates
        let settings = SettingsManager.shared
        
        // How much above threshold
        let overage = brightness - threshold
        let overageRatio = overage / (1.0 - threshold)
        
        // Scale dim level based on overage
        // Use the user's global dim level as the base
        let baseDimLevel = CGFloat(settings.globalDimLevel)
        var dimLevel = baseDimLevel * CGFloat(0.5 + overageRatio * 0.5)
        
        // Apply active window reduction if enabled
        if isActiveWindow && settings.differentiateActiveInactive {
            dimLevel = min(dimLevel, CGFloat(settings.activeDimLevel))
        }
        
        // Ensure minimum visibility - if user set dim level > 10%, 
        // use at least 15% so overlays are visible
        let minimumDimLevel: CGFloat = max(0.15, baseDimLevel * 0.5)
        dimLevel = max(dimLevel, minimumDimLevel)
        
        return dimLevel
    }
    
    // ================================================================
    // MARK: - Super Dimming Auto Mode (2.2.1.2)
    // ================================================================
    
    /**
     Calculates the auto-adjusted dim level based on overall screen brightness.
     
     SUPER DIMMING AUTO MODE:
     Instead of using a fixed dim level, Auto mode dynamically adjusts based
     on how bright your screen content is. This provides a more comfortable
     experience without needing manual adjustments.
     
     CALCULATION:
     The dim level swings ±autoAdjustRange around the base globalDimLevel
     depending on screen brightness:
     
     adjustedDim = baseDim + (screenBrightness - 0.5) × range × 2
     
     - screenBrightness 1.0 (very bright) → baseDim + range
     - screenBrightness 0.5 (neutral) → baseDim (no change)
     - screenBrightness 0.0 (very dark) → baseDim - range
     
     For example, with baseDim=0.25 and range=0.15:
     - Bright screen (1.0) → 0.25 + 0.15 = 0.40 (40% dim)
     - Neutral (0.5) → 0.25 (25% dim)
     - Dark screen (0.0) → 0.25 - 0.15 = 0.10 (10% dim)
     
     - Parameter screenBrightness: Overall average brightness (0.0-1.0)
     - Returns: Auto-adjusted dim level
     */
    private func calculateAutoDimLevel(screenBrightness: Float) -> CGFloat {
        let settings = SettingsManager.shared
        let baseDimLevel = CGFloat(settings.globalDimLevel)
        let adjustRange = CGFloat(settings.autoAdjustRange)
        
        // Calculate adjustment: (brightness - 0.5) gives range [-0.5, 0.5]
        // Multiply by 2 to get [-1.0, 1.0], then by adjustRange
        let brightnessOffset = CGFloat(screenBrightness) - 0.5
        let adjustment = brightnessOffset * adjustRange * 2.0
        
        // Apply adjustment to base level
        var adjustedDimLevel = baseDimLevel + adjustment
        
        // Clamp to valid range [0.0, 1.0]
        adjustedDimLevel = max(0.0, min(1.0, adjustedDimLevel))
        
        debugLog("🌟 Auto dim: screen=\(String(format: "%.2f", screenBrightness)), base=\(String(format: "%.2f", baseDimLevel)), adj=\(String(format: "%.2f", adjustment)), final=\(String(format: "%.2f", adjustedDimLevel))")
        
        return adjustedDimLevel
    }
    
    /**
     Gets the effective dim level, considering Auto mode.
     
     If Super Dimming Auto mode is enabled:
     - Captures a small screen sample to measure brightness
     - Calculates auto-adjusted dim level
     
     Otherwise:
     - Returns the static globalDimLevel from settings
     
     - Returns: The dim level to use for full-screen/simple dimming
     */
    private func getEffectiveDimLevel() -> CGFloat {
        let settings = SettingsManager.shared
        
        // If Auto mode is disabled, just return the static level
        guard settings.superDimmingAutoEnabled else {
            return CGFloat(settings.globalDimLevel)
        }
        
        // PERFORMANCE FIX (Jan 16, 2026):
        // Capturing 6400x3600 screenshot every 2 seconds = 78%+ CPU on 4 threads!
        // Solution: Cache the brightness value and only recapture every 10 seconds.
        // Screen brightness doesn't change that rapidly, so this is acceptable.
        
        let now = CFAbsoluteTimeGetCurrent()
        let timeSinceLastCapture = now - lastBrightnessCapture
        
        // Use cached value if recent enough
        if let cached = cachedScreenBrightness, timeSinceLastCapture < minBrightnessCaptureInterval {
            // Cache hit - use existing brightness value (no capture needed!)
            return calculateAutoDimLevel(screenBrightness: cached)
        }
        
        // Cache miss or expired - need to capture and analyze
        debugLog("📸 Auto mode: Capturing screen for brightness analysis (last capture: \(String(format: "%.1f", timeSinceLastCapture))s ago)")
        
        // Use TINY capture for brightness analysis (~100x56 pixels instead of 6400x3600)
        // We only need general brightness, not detail - this is 4000x fewer pixels!
        guard let screenImage = ScreenCaptureService.shared.captureMainDisplayForBrightnessAnalysis() else {
            debugLog("⚠️ Auto mode: Could not capture screen, using static level")
            return CGFloat(settings.globalDimLevel)
        }
        
        // Analyze brightness of the capture
        guard let brightness = BrightnessAnalysisEngine.shared.averageLuminance(of: screenImage) else {
            debugLog("⚠️ Auto mode: Could not analyze brightness, using static level")
            return CGFloat(settings.globalDimLevel)
        }
        
        // Update cache
        cachedScreenBrightness = brightness
        lastBrightnessCapture = now
        debugLog("💡 Auto mode: Screen brightness = \(String(format: "%.2f", brightness)) (cached for \(minBrightnessCaptureInterval)s)")
        
        return calculateAutoDimLevel(screenBrightness: brightness)
    }
    
    // ================================================================
    // MARK: - Decay Dimming
    // ================================================================
    
    /// Timestamp of last decay dimming application (for throttling)
    private var lastDecayApplicationTime: CFAbsoluteTime = 0
    
    /// Minimum interval between decay dimming updates (seconds)
    private let minDecayInterval: CFAbsoluteTime = 1.0
    
    // ================================================================
    // MARK: - Auto Mode Brightness Caching (Performance Fix Jan 16, 2026)
    // ================================================================
    
    /// Cached brightness value for Auto mode
    /// PERFORMANCE FIX: Full screen capture (6400x3600) is expensive.
    /// We cache the brightness value and only recapture every N seconds.
    private var cachedScreenBrightness: Float?
    
    /// Timestamp of last brightness capture
    private var lastBrightnessCapture: CFAbsoluteTime = 0
    
    /// Minimum interval between brightness captures for Auto mode (seconds)
    /// 10 seconds is reasonable - screen brightness doesn't change that fast
    private let minBrightnessCaptureInterval: CFAbsoluteTime = 10.0
    
    /**
     Generates and applies decay dimming for all inactive windows.
     
     This creates FULL-WINDOW overlays for inactive windows based on
     how long they've been inactive. Separate from region-based dimming.
     
     FIX (Jan 9, 2026): Added throttling to prevent rapid overlay updates.
     Decay dimming is gradual, so we don't need to update every analysis cycle.
     
     - Parameter windows: All visible windows to consider
     */
    private func applyDecayDimmingToWindows(_ windows: [TrackedWindow]) {
        guard SettingsManager.shared.inactivityDecayEnabled else {
            // If decay is disabled, clear any existing decay overlays
            overlayManager.applyDecayDimming([])
            return
        }
        
        // THROTTLE: Don't update decay overlays too frequently
        // Decay is gradual, updating every 1+ second is plenty
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastDecayApplicationTime >= minDecayInterval else {
            return
        }
        lastDecayApplicationTime = now
        
        let settings = SettingsManager.shared
        let inactivityTracker = WindowInactivityTracker.shared
        
        var decayDecisions: [OverlayManager.DecayDimmingDecision] = []
        
        for window in windows {
            // Check if this app is excluded from decay dimming (2.2.1.12)
            if let bundleID = window.bundleID,
               settings.isAppExcluded(from: .decayDimming, bundleID: bundleID) {
                continue
            }
            
            // Calculate decay dim level for this window
            let inactivityDuration = inactivityTracker.getInactivityDuration(for: window.id)
            let delayedInactivity = max(0, inactivityDuration - settings.decayStartDelay)
            
            // Decay formula: rate × time since delay ended
            let decayDimLevel = CGFloat(settings.decayRate * delayedInactivity)
            
            // Clamp to max decay level
            let clampedDecayLevel = min(decayDimLevel, CGFloat(settings.maxDecayDimLevel))
            
            // Only log when there's meaningful decay happening
            if !window.isActive && clampedDecayLevel > 0.05 {
                debugLog("⏰ Decay: '\(window.ownerName)' ID:\(window.id) - " +
                         "inactive=\(String(format: "%.0f", inactivityDuration))s, " +
                         "level=\(String(format: "%.2f", clampedDecayLevel))")
            }
            
            let decision = OverlayManager.DecayDimmingDecision(
                windowID: window.id,
                windowName: window.ownerName,
                ownerPID: window.ownerPID,
                windowBounds: window.bounds,
                decayDimLevel: clampedDecayLevel,
                isActive: window.isActive
            )
            
            decayDecisions.append(decision)
        }
        
        // Apply decay overlays (this now uses async dispatch internally)
        overlayManager.applyDecayDimming(decayDecisions)
    }
    
    /**
     Makes a dimming decision for a specific window.
     
     - Parameters:
       - window: The window to evaluate
       - brightness: Measured brightness (0.0-1.0)
       - threshold: Brightness threshold for dimming
     - Returns: A DimmingDecision for this window
     */
    private func makeDimmingDecision(
        for window: TrackedWindow,
        brightness: Float,
        threshold: Float
    ) -> DimmingDecision {
        
        // Check if brightness exceeds threshold
        let shouldDim = brightness > threshold
        
        // Calculate dim level
        var dimLevel: CGFloat
        var reason: DimmingDecision.DimmingReason
        
        if shouldDim {
            // FIX (Jan 9, 2026): Read directly from SettingsManager for live updates
            let settings = SettingsManager.shared
            
            // How much above threshold determines intensity
            // Brightness of 1.0 with threshold 0.85 = 15% over = higher dim
            let overage = brightness - threshold
            let overageRatio = overage / (1.0 - threshold)  // 0.0-1.0
            
            // Scale dim level based on overage and settings
            let baseDimLevel = CGFloat(settings.globalDimLevel)
            dimLevel = baseDimLevel * CGFloat(0.5 + overageRatio * 0.5)
            
            // Reduce dimming for active window if that setting is enabled
            if window.isActive && settings.differentiateActiveInactive {
                dimLevel = CGFloat(settings.activeDimLevel)
                reason = .activeWindowReduced
            } else if !window.isActive && settings.differentiateActiveInactive {
                dimLevel = CGFloat(settings.inactiveDimLevel)
                reason = .inactiveWindowIncreased
            } else {
                reason = .aboveThreshold
            }
        } else {
            dimLevel = 0
            reason = .belowThreshold
        }
        
        return DimmingDecision(
            window: window,
            shouldDim: shouldDim,
            dimLevel: dimLevel,
            reason: reason
        )
    }
    
    // ================================================================
    // MARK: - Settings Observers
    // ================================================================
    
    /**
     Sets up space change monitoring for decay freezing.
     
     FEATURE (Jan 21, 2026): Space-aware decay freezing
     
     When user switches between macOS Spaces (virtual desktops), we need to:
     1. Freeze decay timers for windows on the old space (they're no longer visible)
     2. Resume decay timers for windows on the new space (they're now visible)
     
     This prevents windows from continuing to dim when they're not actually
     visible to the user, which would be confusing and unexpected.
     
     HOW IT WORKS:
     - SpaceChangeMonitor detects when user switches spaces
     - We notify WindowInactivityTracker of the new space number
     - WindowInactivityTracker freezes/resumes timers accordingly
     */
    private func setupSpaceMonitoring() {
        // Get initial space number
        if let currentSpace = SpaceDetector.getCurrentSpace() {
            WindowInactivityTracker.shared.updateCurrentSpace(currentSpace.spaceNumber)
            print("✓ Initial space: \(currentSpace.spaceNumber)")
        }
        
        // Start monitoring for space changes
        // SINGLETON FIX (Jan 26, 2026): Use shared instance to prevent notification storms
        SpaceChangeMonitor.shared.addObserver { [weak self] newSpaceNumber in
            // Notify WindowInactivityTracker of space change
            // This will freeze timers for windows on old space and resume for new space
            WindowInactivityTracker.shared.updateCurrentSpace(newSpaceNumber)
            print("⏰ Space changed to \(newSpaceNumber) - updated decay tracking")
        }
    }
    
    /**
     Sets up observers for settings that affect dimming.
     */
    private func setupSettingsObservers() {
        // Observe dimming enabled changes
        NotificationCenter.default.publisher(for: .dimmingEnabledChanged)
            .sink { [weak self] notification in
                guard let enabled = notification.userInfo?["enabled"] as? Bool else { return }
                self?.handleDimmingEnabledChanged(enabled)
            }
            .store(in: &cancellables)
        
        // ============================================================
        // Observe dimming TYPE changes (Settings Redesign Jan 23, 2026)
        // ============================================================
        // When user switches between Full Screen / Window Level / Zone modes,
        // we need to restart the dimming system with the new configuration.
        // The SettingsManager already synchronizes the underlying settings
        // (intelligentDimmingEnabled, detectionMode) based on the type.
        NotificationCenter.default.publisher(for: .dimmingTypeChanged)
            .sink { [weak self] notification in
                guard let self = self else { return }
                guard SettingsManager.shared.isDimmingEnabled else { return }
                
                print("🔄 Dimming type changed - restarting with new configuration")
                
                // Stop and restart to apply the new mode
                // This ensures overlays are recreated appropriately for the new mode
                self.stop()
                
                // Small delay to allow cleanup to complete
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard SettingsManager.shared.isDimmingEnabled else { return }
                    self?.start()
                }
            }
            .store(in: &cancellables)
        
        // Observe scan interval changes
        SettingsManager.shared.$scanInterval
            .dropFirst()
            .sink { [weak self] newInterval in
                self?.updateScanInterval(newInterval)
            }
            .store(in: &cancellables)
        
        // Observe window tracking interval changes
        SettingsManager.shared.$windowTrackingInterval
            .dropFirst()
            .sink { [weak self] newInterval in
                self?.updateWindowTrackingInterval(newInterval)
            }
            .store(in: &cancellables)
        
        // HYBRID Z-ORDERING (Jan 8, 2026): Listen for application activation changes
        // When the frontmost app changes, we switch overlay window levels:
        // - New frontmost app's overlays → .floating (no flash when clicking within)
        // - Background app overlays → .normal + relative positioning
        //
        // This is the KEY to eliminating flash! Active app overlays stay on top
        // regardless of click ordering, while background overlays stay properly layered.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in
                // Update overlay levels based on new frontmost app
                DispatchQueue.main.async {
                    self?.overlayManager.updateOverlayLevelsForFrontmostApp()
                }
            }
            .store(in: &cancellables)
        
        // ================================================================
        // FIX (Jan 9, 2026): Remove overlays when apps are hidden or windows minimized
        // Without this, hidden/minimized windows would have orphaned overlays
        // floating on screen with nothing beneath them.
        // ================================================================
        
        // When an app is hidden (Cmd+H or auto-hide), remove all its overlays
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didHideApplicationNotification)
            .sink { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                DispatchQueue.main.async {
                    self?.overlayManager.removeOverlaysForApp(pid: app.processIdentifier)
                }
            }
            .store(in: &cancellables)
        
        // We also need to handle window minimization. Unfortunately, there's no
        // direct notification for this in NSWorkspace. However, our analysis loop
        // will naturally stop finding minimized windows (they're not in the visible
        // window list returned by CGWindowListCopyWindowInfo).
        //
        // The stale overlay cleanup in the analysis loop handles this:
        // - applyRegionDimmingDecisions() removes overlays for windows not in decisions
        // - applyDecayDimming() removes overlays for windows not in tracked list
        //
        // For immediate response to minimize, we could use AX APIs or NSWindow
        // observation, but the periodic cleanup is sufficient for good UX.
    }
    
    /**
     Handles changes to the dimming enabled setting.
     */
    private func handleDimmingEnabledChanged(_ enabled: Bool) {
        if enabled {
            if !isRunning {
                start()
            }
        } else {
            stop()
        }
    }
    
    /**
     Updates the analysis timer interval.
     */
    private func updateScanInterval(_ newInterval: Double) {
        guard isRunning else { return }
        
        // Recreate timer with new interval
        analysisTimer?.invalidate()
        analysisTimer = Timer.scheduledTimer(
            withTimeInterval: newInterval,
            repeats: true
        ) { [weak self] _ in
            self?.performAnalysisCycle()
        }
        RunLoop.current.add(analysisTimer!, forMode: .common)
        
        print("⏱️ Scan interval updated to \(newInterval)s")
    }
    
    /**
     Updates the window tracking timer interval.
     */
    private func updateWindowTrackingInterval(_ newInterval: Double) {
        guard isRunning, windowTrackingTimer != nil else { return }
        
        windowTrackingTimer?.invalidate()
        windowTrackingTimer = Timer.scheduledTimer(
            withTimeInterval: newInterval,
            repeats: true
        ) { [weak self] _ in
            self?.performWindowTracking()
        }
        RunLoop.current.add(windowTrackingTimer!, forMode: .common)
        
        print("📍 Window tracking interval updated to \(newInterval)s")
    }
    
    // ================================================================
    // MARK: - Window Tracking (Lightweight)
    // ================================================================
    
    /**
     Lightweight window tracking cycle.
     
     This runs FASTER than brightness analysis (every 0.5s vs 2.0s) because it:
     - Does NOT take screenshots (expensive)
     - Does NOT analyze brightness (expensive)
     - ONLY updates overlay positions and z-order
     
     Operations performed:
     1. Get current window list (fast - just CGWindowListCopyWindowInfo)
     2. Update overlay positions for moved windows
     3. Update z-order for focus changes
     4. Remove overlays for hidden/minimized windows
     
     FIX (Jan 21, 2026): Now detects active window movement and activates
     high-frequency tracking (60fps) for smooth overlay following during drags.
     */
    private func performWindowTracking() {
        guard isRunning else { return }
        
        // Only track in intelligent mode (region overlays need tracking)
        guard SettingsManager.shared.intelligentDimmingEnabled else { return }
        
        // Get current visible windows
        let windows = WindowTrackerService.shared.getVisibleWindows()
        let visibleWindowIDs = Set(windows.map { $0.id })
        
        // Update z-order for frontmost app
        overlayManager.updateOverlayLevelsForFrontmostApp()
        
        // Update overlay positions (without re-analyzing brightness)
        // This method now internally detects if windows are being actively dragged
        overlayManager.updateOverlayPositions(visibleWindowIDs: visibleWindowIDs, windows: windows)
        
        // Clean up overlays for windows that are no longer visible
        overlayManager.cleanupOrphanedOverlays(visibleWindowIDs: visibleWindowIDs)
        
        // ============================================================
        // ACTIVATE HIGH-FREQUENCY TRACKING IF WINDOWS ARE MOVING
        // ============================================================
        // FIX (Jan 21, 2026): Check if any windows are being actively dragged.
        // If so, start the high-frequency timer for smooth tracking.
        //
        // The OverlayManager tracks movement streaks internally. We check if
        // any windows have been moving for 2+ consecutive cycles, which indicates
        // active dragging.
        // ============================================================
        
        let hasActiveMovement = overlayManager.hasActiveWindowMovement()
        
        if hasActiveMovement {
            lastWindowMovementTime = CFAbsoluteTimeGetCurrent()
            
            // Start high-frequency timer if not already running
            if highFrequencyTrackingTimer == nil {
                startHighFrequencyTracking()
            }
        } else {
            // Check if we should stop high-frequency tracking
            // Stop if no movement detected for 1 second
            let timeSinceLastMovement = CFAbsoluteTimeGetCurrent() - lastWindowMovementTime
            if timeSinceLastMovement > 1.0 {
                stopHighFrequencyTracking()
            }
        }
    }
    
    /**
     Starts high-frequency window tracking for smooth overlay following during drags.
     
     FIX (Jan 21, 2026): This timer runs at 30fps (33ms interval) to provide
     smooth overlay tracking when windows are being actively dragged. It only
     runs when movement is detected to minimize CPU usage.
     
     OPTIMIZATION (Jan 21, 2026): Reduced from 60fps to 30fps. Testing showed
     30fps is smooth enough for window dragging while using significantly less CPU.
     60fps was overkill and caused high CPU/memory usage.
     */
    private func startHighFrequencyTracking() {
        guard highFrequencyTrackingTimer == nil else { return }
        
        // FIX (Feb 5, 2026): Switched from print to os_log to reduce logging volume
        // This was printing every time a window started moving, contributing to quarantine
        coordinatorLogger.debug("Starting high-frequency tracking (30fps) for smooth window dragging")
        
        // 30fps = 33.33ms per frame
        // This is smooth enough for dragging while being much more CPU-efficient than 60fps
        let interval: TimeInterval = 1.0 / 30.0
        
        highFrequencyTrackingTimer = Timer.scheduledTimer(
            withTimeInterval: interval,
            repeats: true
        ) { [weak self] _ in
            self?.performHighFrequencyTracking()
        }
        RunLoop.current.add(highFrequencyTrackingTimer!, forMode: .common)
    }
    
    /**
     Stops high-frequency window tracking when windows are no longer moving.
     
     FIX (Jan 21, 2026): Called when no window movement has been detected for
     1+ seconds. This saves CPU by not running the 60fps timer unnecessarily.
     */
    private func stopHighFrequencyTracking() {
        guard let timer = highFrequencyTrackingTimer else { return }
        
        // FIX (Feb 5, 2026): Switched from print to os_log to reduce logging volume
        coordinatorLogger.debug("Stopping high-frequency tracking (no window movement detected)")
        
        timer.invalidate()
        highFrequencyTrackingTimer = nil
    }
    
    /**
     High-frequency tracking cycle for smooth overlay following.
     
     FIX (Jan 21, 2026): This runs at 60fps when active window movement is detected.
     It performs the same lightweight operations as performWindowTracking() but
     at a much higher frequency for smooth visual tracking.
     */
    private func performHighFrequencyTracking() {
        guard isRunning else {
            stopHighFrequencyTracking()
            return
        }
        
        // Only track in intelligent mode
        guard SettingsManager.shared.intelligentDimmingEnabled else {
            stopHighFrequencyTracking()
            return
        }
        
        // Get current visible windows
        let windows = WindowTrackerService.shared.getVisibleWindows()
        let visibleWindowIDs = Set(windows.map { $0.id })
        
        // Update overlay positions (this is lightweight - just frame updates)
        overlayManager.updateOverlayPositions(visibleWindowIDs: visibleWindowIDs, windows: windows)
    }
}

// ====================================================================
// MARK: - Dimming Configuration
// ====================================================================

/**
 Runtime configuration for the dimming system.
 
 This is a snapshot of relevant settings, cached for performance.
 Updated when settings change to avoid repeated UserDefaults lookups.
 */
struct DimmingConfiguration {
    /// Whether dimming is enabled
    var isEnabled: Bool
    
    /// Brightness threshold for triggering dimming (0.0-1.0)
    var brightnessThreshold: Float
    
    /// Global dim level when not differentiating active/inactive
    var globalDimLevel: CGFloat
    
    /// Dim level for active (frontmost) windows
    var activeDimLevel: CGFloat
    
    /// Dim level for inactive (background) windows
    var inactiveDimLevel: CGFloat
    
    /// Whether to apply different levels to active vs inactive windows
    var differentiateActiveInactive: Bool
    
    /// Interval between analysis cycles (seconds)
    var scanInterval: TimeInterval
    
    /**
     Creates configuration from current settings.
     */
    static func fromSettings() -> DimmingConfiguration {
        let settings = SettingsManager.shared
        return DimmingConfiguration(
            isEnabled: settings.isDimmingEnabled,
            brightnessThreshold: Float(settings.brightnessThreshold),
            globalDimLevel: CGFloat(settings.globalDimLevel),
            activeDimLevel: CGFloat(settings.activeDimLevel),
            inactiveDimLevel: CGFloat(settings.inactiveDimLevel),
            differentiateActiveInactive: settings.differentiateActiveInactive,
            scanInterval: settings.scanInterval
        )
    }
}

// ====================================================================
// MARK: - Detection Status
// ====================================================================

/**
 Real-time status of the detection system.
 
 Used by the UI to show feedback about what the system is doing.
 Updated after each analysis cycle.
 */
struct DetectionStatus {
    /// Number of windows currently being analyzed
    var windowCount: Int = 0
    
    /// Number of bright regions detected
    var regionCount: Int = 0
    
    /// Number of active overlays
    var overlayCount: Int = 0
    
    /// Last analysis timestamp
    var lastAnalysisTime: Date?
    
    /// Whether analysis is currently in progress
    var isAnalyzing: Bool = false
    
    /// Human-readable status string
    /// NOTE: Uses LIVE overlay count from OverlayManager, not cached analysis results
    var statusText: String {
        // Get actual current overlay count (not cached)
        let liveCount = OverlayManager.shared.currentRegionOverlayCount
        
        // NOTE: We don't use isAnalyzing here because:
        // 1. DetectionStatus is a struct, so @Published doesn't detect internal changes
        // 2. The "Scanning..." state is fleeting (< 100ms) anyway
        // 3. The live overlay count is more useful feedback
        
        if liveCount > 0 {
            return "\(liveCount) region\(liveCount == 1 ? "" : "s") dimmed"
        } else {
            return "No bright areas"
        }
    }
}

// ====================================================================
// MARK: - Memory Monitoring Extension
// ====================================================================

/**
 MEMORY MONITORING (Added Jan 25, 2026)
 
 These functions help diagnose memory usage issues in SuperDimmer.
 
 CONTEXT:
 SuperDimmer was using 298 MB of memory, which is 3-5× higher than
 comparable menu bar utilities. The primary culprits were:
 1. Screen capture CGImages not being released immediately
 2. Overlay windows accumulating in memory
 3. Multiple high-frequency timers
 
 SOLUTION:
 We added autoreleasepool wrapping around capture operations to ensure
 CGImages are released immediately after analysis. This reduced memory
 usage by ~50-100 MB.
 
 These monitoring functions let us verify the fix and catch future regressions.
 */
extension DimmingCoordinator {
    
    /**
     Gets current memory usage of the app in bytes.
     
     Uses mach_task_basic_info to query resident memory size.
     This is the same metric shown in Activity Monitor.
     
     - Returns: Memory usage in bytes, or 0 if query failed
     */
    private func getMemoryUsage() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size)/4
        
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        
        return kerr == KERN_SUCCESS ? info.resident_size : 0
    }
    
    /**
     Logs current memory usage with a label.
     
     Useful for tracking memory before/after expensive operations.
     
     Example output:
     ```
     💾 Memory [Before Analysis]: 245.3 MB
     💾 Memory [After Analysis]: 248.1 MB
     ```
     
     - Parameter label: Description of when this measurement was taken
     */
    func logMemoryUsage(label: String) {
        let usage = getMemoryUsage()
        let usageMB = Double(usage) / 1_000_000.0
        debugLog("💾 Memory [\(label)]: \(String(format: "%.1f", usageMB)) MB")
    }
    
    /**
     Logs memory delta between two measurements.
     
     Shows how much memory was allocated/freed during an operation.
     
     - Parameters:
       - before: Memory usage before operation (in bytes)
       - after: Memory usage after operation (in bytes)
       - operation: Description of the operation
     */
    func logMemoryDelta(before: UInt64, after: UInt64, operation: String) {
        let deltaMB = Double(Int64(after) - Int64(before)) / 1_000_000.0
        let sign = deltaMB >= 0 ? "+" : ""
        debugLog("💾 Memory [\(operation)]: \(sign)\(String(format: "%.1f", deltaMB)) MB")
    }
}

//
//  UpdateChecker.swift
//  SuperDimmer
//
//  PURPOSE:
//  Simple update checker that fetches version.json from our Cloudflare-hosted website
//  and alerts the user if a newer version is available. This provides a lightweight
//  alternative to Sparkle framework for initial releases.
//  
//  WHY THIS APPROACH:
//  - No third-party frameworks needed (no Sparkle)
//  - Simple to implement and maintain (100 lines vs 500+ for Sparkle)
//  - User manually downloads DMG (acceptable for early releases, common pattern)
//  - Can migrate to Sparkle later for auto-install if needed
//  - Follows same pattern as many indie Mac apps during beta/early access
//
//  HOW IT WORKS:
//  1. On app launch (and periodically), fetch version.json from website via HTTPS
//  2. Compare remote version with current CFBundleShortVersionString
//  3. If newer version available, show NSAlert with "Download" button
//  4. User clicks Download → Opens default browser → Manually downloads and installs DMG
//
//  SECURITY MODEL:
//  - Relies on HTTPS from Cloudflare (prevents man-in-the-middle attacks)
//  - Website content is from trusted GitHub repo deployed via Cloudflare Pages
//  - DMG is signed with Developer ID and notarized by Apple (Gatekeeper validates)
//  - No additional signature verification beyond what macOS provides
//  - This is sufficient for most indie Mac apps not distributed via Mac App Store
//
//  REFERENCE IMPLEMENTATIONS:
//  Many successful Mac apps use this simple approach initially:
//  - Rectangle (early versions) - simple update check before Sparkle
//  - Homebrew GUI clients - JSON-based update checks
//  - Various indie utilities during beta periods
//
//  FUTURE MIGRATION TO SPARKLE:
//  If you later want automatic updates with one-click install:
//  1. Add Sparkle framework via Swift Package Manager
//  2. Generate EdDSA keys for signing updates
//  3. Replace UpdateChecker with UpdateManager (Sparkle wrapper)
//  4. Update Info.plist with SUFeedURL and SUPublicEDKey
//  5. Sign all future DMGs with sign_update tool
//  See: /docs/deployment/UPDATE_DEPLOYMENT_STRATEGY.md
//

import Foundation
import AppKit

/// Manages checking for app updates via simple JSON feed hosted on Cloudflare Pages
/// No Sparkle framework needed - just URLSession and JSON parsing
/// This is a singleton because we only want one update checker per app lifecycle
final class UpdateChecker {
    
    // MARK: - Singleton
    
    /// Shared instance for app-wide update checking
    /// Usage: UpdateChecker.shared.checkForUpdatesAutomatically()
    static let shared = UpdateChecker()
    
    // MARK: - Configuration
    
    /// Base URL for update feeds
    private let baseURL = "https://superdimmer.com"
    
    /// Stable release version feed (default for most users)
    private var stableVersionURL: URL { URL(string: "\(baseURL)/version.json")! }
    
    /// Beta release version feed (for users who opt into beta)
    private var betaVersionURL: URL { URL(string: "\(baseURL)/version-beta.json")! }
    
    /// Changelog/update log URL that opens in browser
    private let changelogURL = URL(string: "https://superdimmer.com/changelog.html")!
    
    /// How often to automatically check for updates (24 hours)
    /// This prevents excessive requests to our server and respects user bandwidth
    /// Manual checks (from menu) always run regardless of this interval
    private let checkInterval: TimeInterval = 86400  // 24 hours = 86400 seconds
    
    /// UserDefaults key for storing last check date
    /// We track this to implement the check interval
    private let lastCheckKey = "lastUpdateCheckDate"
    
    /// UserDefaults key for beta channel opt-in
    /// When true, checks version-beta.json instead of version.json
    private let betaChannelKey = "updateChannelBeta"
    
    /// Only the latest request may present a result or update the check date.
    private var pendingCheck: UUID?

    // MARK: - Beta Channel
    
    /// Whether user has opted into beta updates
    /// When true, UpdateChecker fetches version-beta.json which may have newer/unstable releases
    /// When false (default), UpdateChecker fetches version.json with stable releases only
    var isBetaChannelEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: betaChannelKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: betaChannelKey)
            print("   🔄 Update channel changed to: \(newValue ? "BETA" : "STABLE")")
        }
    }
    
    /// The current version feed URL based on beta channel setting
    private var currentVersionURL: URL {
        isBetaChannelEnabled ? betaVersionURL : stableVersionURL
    }
    
    // MARK: - Types
    
    /// Structure matching version.json format on our website
    /// This must exactly match the JSON structure we deploy to Cloudflare
    /// Example JSON from https://superdimmer.com/version.json:
    /// ```json
    /// {
    ///   "version": "1.0.1",
    ///   "build": 7,
    ///   "downloadURL": "https://superdimmer.com/releases/SuperDimmer-v1.0.1.dmg",
    ///   "releaseNotesURL": "https://superdimmer.com/release-notes/v1.0.1.html",
    ///   "minSystemVersion": "13.0",
    ///   "releaseDate": "2026-01-19"
    /// }
    /// ```
    struct VersionInfo: Codable {
        /// User-facing version string (e.g., "1.0.1")
        /// Must match CFBundleShortVersionString in Info.plist
        let version: String
        
        /// Internal build number (e.g., 7)
        /// Must match CFBundleVersion in Info.plist
        /// We primarily use version string for comparison, but build is useful for debugging
        let build: Int
        
        /// Direct HTTPS link to the DMG file
        /// This is what opens in the browser when user clicks "Download"
        let downloadURL: String
        
        /// Link to HTML page with release notes
        /// Optional - user can read before downloading
        let releaseNotesURL: String
        
        /// Minimum macOS version required (e.g., "13.0" for Ventura)
        /// Optional - could be used to prevent updates on unsupported systems
        let minSystemVersion: String?
        
        /// Release date in ISO format (e.g., "2026-01-19")
        /// Optional - for display purposes only
        let releaseDate: String?
    }
    
    // MARK: - Initialization
    
    /// Private initializer to enforce singleton pattern
    /// We only want one update checker per app to avoid duplicate alerts
    private init() {
        // No initialization needed - all properties are lazy or constants
    }
    
    // MARK: - Public Methods
    
    /// Check for updates automatically on app launch
    /// This respects the checkInterval and won't check if checked recently
    /// Called from SuperDimmerApp.init() or AppDelegate.applicationDidFinishLaunching
    /// Shows alert only if update is available (silent if up to date)
    func checkForUpdatesAutomatically() {
        guard pendingCheck == nil, shouldCheckNow() else {
            print("⏱️ UpdateChecker: Skipping automatic check - checked recently (within 24 hours)")
            return
        }
        
        print("🔍 UpdateChecker: Running automatic update check...")
        checkForUpdates(showUpToDateAlert: false)
    }
    
    /// Manually check for updates (triggered by menu item)
    /// Always checks immediately, regardless of when last checked
    /// Shows result even if up to date (so user gets feedback)
    /// Called from "Check for Updates..." menu item
    func checkForUpdatesManually() {
        let channel = isBetaChannelEnabled ? "BETA" : "STABLE"
        print("🔍 UpdateChecker: Running manual update check (user-initiated, channel: \(channel))...")
        checkForUpdates(showUpToDateAlert: true)
    }
    
    /// Opens the changelog page in the default browser
    /// Shows full update history for both stable and beta releases
    /// Called from "View Update Log" menu item or button
    func openChangelog() {
        print("📜 UpdateChecker: Opening changelog in browser...")
        NSWorkspace.shared.open(changelogURL)
    }
    
    // MARK: - Private Methods
    
    /// Determine if we should check now based on last check time
    /// Returns true if we've never checked OR if checkInterval has elapsed
    /// This implements the 24-hour throttling for automatic checks
    private func shouldCheckNow() -> Bool {
        guard let lastCheck = UserDefaults.standard.object(forKey: lastCheckKey) as? Date else {
            print("   First time checking for updates")
            return true  // Never checked before
        }
        
        let timeSinceLastCheck = Date().timeIntervalSince(lastCheck)
        let hoursElapsed = timeSinceLastCheck / 3600
        
        if timeSinceLastCheck >= checkInterval {
            print("   Last checked \(String(format: "%.1f", hoursElapsed)) hours ago - time to check again")
            return true
        } else {
            let hoursRemaining = (checkInterval - timeSinceLastCheck) / 3600
            print("   Last checked \(String(format: "%.1f", hoursElapsed)) hours ago - will check again in \(String(format: "%.1f", hoursRemaining)) hours")
            return false
        }
    }
    
    /// Perform the actual update check by fetching version.json from server
    /// This runs asynchronously via URLSession
    /// - Parameter showUpToDateAlert: If true, show alert even when app is up to date
    ///                                 (used for manual checks so user gets feedback)
    private func checkForUpdates(showUpToDateAlert: Bool) {
        let feedURL = currentVersionURL
        let checkID = UUID()
        pendingCheck = checkID

        var request = URLRequest(url: feedURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, self.pendingCheck == checkID else { return }
                self.pendingCheck = nil

                func fail(_ message: String) {
                    if showUpToDateAlert {
                        self.showCheckFailure(message)
                    }
                }

                guard feedURL == self.currentVersionURL else {
                    fail("The update channel changed. Check again for the selected channel.")
                    return
                }
                if let error {
                    fail(error.localizedDescription)
                    return
                }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    fail("The update server is unavailable. Please try again later.")
                    return
                }
                guard let data, let remote = try? JSONDecoder().decode(VersionInfo.self, from: data) else {
                    fail("SuperDimmer couldn’t read the update information. Please try again later.")
                    return
                }

                UserDefaults.standard.set(Date(), forKey: self.lastCheckKey)
                let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
                if self.isNewer(remote.version, than: current) {
                    self.showUpdateAlert(version: remote, currentVersion: current)
                } else if showUpToDateAlert {
                    self.showUpToDateAlert(currentVersion: current)
                }
            }
        }.resume()
    }

    /// Compare two version strings (e.g., "1.0.1" vs "1.0.0")
    /// Uses numeric comparison which properly handles multi-part versions
    /// Returns true if remote version is newer than current version
    ///
    /// Examples:
    /// - isNewer("1.0.1", than: "1.0.0") → true
    /// - isNewer("1.10.0", than: "1.9.0") → true  (numeric comparison handles this correctly)
    /// - isNewer("2.0.0", than: "1.9.9") → true
    /// - isNewer("1.0.0", than: "1.0.0") → false
    private func isNewer(_ remote: String, than current: String) -> Bool {
        return remote.compare(current, options: .numeric) == .orderedDescending
    }
    
    /// Show alert when update is available
    /// Gives user three options: Download, Release Notes, Later
    /// This runs on main thread (must be called via DispatchQueue.main)
    private func showUpdateAlert(version: VersionInfo, currentVersion: String) {
        let alert = NSAlert()
        let channel = isBetaChannelEnabled ? " (Beta Channel)" : ""
        alert.messageText = "Update Available\(channel)"
        alert.informativeText = """
        SuperDimmer \(version.version) is now available\(channel.isEmpty ? "" : " in the beta channel").
        You're currently using version \(currentVersion).
        
        Download opens your browser. Open the downloaded disk image to install the update.
        """
        alert.alertStyle = .informational
        
        // Primary action: Download
        alert.addButton(withTitle: "Download")
        
        // Secondary action: View release notes
        alert.addButton(withTitle: "Release Notes")
        
        // Tertiary action: Dismiss
        alert.addButton(withTitle: "Later")
        
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openUpdateLink(version.downloadURL)
        } else if response == .alertSecondButtonReturn {
            openUpdateLink(version.releaseNotesURL)
        }
    }

    private func openUpdateLink(_ link: String) {
        let message: String
        if let url = URL(string: link), url.scheme == "https", url.host == "superdimmer.com" {
            guard !NSWorkspace.shared.open(url) else { return }
            message = "Open this address in your browser or check for updates again.\n\n\(url.absoluteString)"
        } else {
            message = "The update link is invalid. Check for updates again."
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn’t Open Update Link"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Show alert when app is up to date
    /// This is only shown for manual checks (from menu)
    /// Automatic checks are silent when up to date
    private func showUpToDateAlert(currentVersion: String) {
        let alert = NSAlert()
        alert.messageText = "You're Up to Date"
        alert.informativeText = "SuperDimmer \(currentVersion) is the latest version."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
    
    /// Show alert when update check fails
    /// Only shown for manual checks (automatic checks fail silently)
    private func showCheckFailure(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Update Check Failed"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn {
            checkForUpdatesManually()
        }
    }
}

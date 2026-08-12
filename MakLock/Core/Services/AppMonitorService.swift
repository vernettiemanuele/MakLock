import AppKit
import Combine

/// Monitors app launches and activations to detect when a protected app starts.
final class AppMonitorService: ObservableObject {
    static let shared = AppMonitorService()

    /// Published when a protected app is launched or activated.
    @Published var detectedApp: ProtectedApp?

    /// Callback invoked when a protected app is detected.
    var onProtectedAppDetected: ((ProtectedApp) -> Void)?

    private var cancellables = Set<AnyCancellable>()

    /// Apps that have been authenticated in the current session.
    /// Cleared when the app terminates, on idle timeout, sleep, or manual clear.
    private var authenticatedApps: Set<String> = []

    /// Bundle IDs that have a pending overlay prompt (not yet authenticated or cancelled).
    /// Prevents checkRunningApps from triggering duplicate prompts.
    private var pendingLockBundleIDs: Set<String> = []

    /// Periodically checks authenticated apps because macOS does not emit a
    /// reliable cross-app notification when another app closes its last visible window.
    private var windowStateTimer: Timer?
    private let windowStateCheckInterval: TimeInterval = 0.5

    private init() {}

    /// Start monitoring app launches and activations.
    func startMonitoring() {
        let workspace = NSWorkspace.shared

        // Monitor app launches
        workspace.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .sink { [weak self] app in
                self?.handleAppEvent(app, event: .launch)
            }
            .store(in: &cancellables)

        // Monitor app activations (switching to a running protected app)
        workspace.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .sink { [weak self] app in
                self?.handleAppEvent(app, event: .activation)
            }
            .store(in: &cancellables)

        // Monitor app terminations — clear auth when a protected app quits
        workspace.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .sink { [weak self] app in
                guard let bundleID = app.bundleIdentifier else { return }
                self?.pendingLockBundleIDs.remove(bundleID)
                if self?.authenticatedApps.contains(bundleID) == true {
                    self?.authenticatedApps.remove(bundleID)
                    NSLog("[MakLock] App terminated, auth cleared: %@", bundleID)
                }
            }
            .store(in: &cancellables)

        // Monitor app deactivation — clear auth when user-visible app content
        // disappears while the process stays alive in the Dock.
        workspace.notificationCenter.publisher(for: NSWorkspace.didDeactivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .sink { [weak self] app in
                guard let bundleID = app.bundleIdentifier else { return }
                guard self?.authenticatedApps.contains(bundleID) == true else { return }

                // Delay to let window close animations finish
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self else { return }
                    if app.isTerminated {
                        self.authenticatedApps.remove(bundleID)
                        self.pendingLockBundleIDs.remove(bundleID)
                        NSLog("[MakLock] App terminated (deactivate check), auth cleared: %@", bundleID)
                    } else {
                        self.clearAuthenticationIfNotUserVisible(app, bundleID: bundleID, reason: "deactivate check")
                    }
                }
            }
            .store(in: &cancellables)

        startWindowStateMonitoring()

        NSLog("[MakLock] App monitor started")

        // Check already-running protected apps (e.g. after MakLock restart)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.checkRunningApps()
        }
    }

    /// Scan currently running apps and trigger lock for any protected ones.
    private func checkRunningApps() {
        let protectedList = Defaults.shared.protectedApps
        let settings = Defaults.shared.appSettings

        NSLog("[MakLock] checkRunningApps: %d protected, protection=%@",
              protectedList.count, settings.isProtectionEnabled ? "ON" : "OFF")

        guard settings.isProtectionEnabled else { return }

        let workspace = NSWorkspace.shared
        guard let runningApp = workspace.frontmostApplication,
              let bundleID = runningApp.bundleIdentifier,
              let protectedApp = protectedList.first(where: {
                  $0.bundleIdentifier == bundleID && $0.isEnabled
              }) else {
            return
        }

        guard !authenticatedApps.contains(bundleID) else { return }
        guard !pendingLockBundleIDs.contains(bundleID) else { return }
        guard !OverlayWindowService.shared.isShowing else { return }
        guard AppWindowInspector.hasUserVisibleWindow(for: runningApp) else { return }

        NSLog("[MakLock] Found active protected app: %@ (%@)", protectedApp.name, bundleID)
        pendingLockBundleIDs.insert(bundleID)
        detectedApp = protectedApp
        onProtectedAppDetected?(protectedApp)
    }

    /// Stop monitoring.
    func stopMonitoring() {
        cancellables.removeAll()
        stopWindowStateMonitoring()
        NSLog("[MakLock] App monitor stopped")
    }

    /// Mark an app as authenticated. It stays unlocked until the app quits, idle, or sleep.
    func markAuthenticated(_ bundleIdentifier: String) {
        authenticatedApps.insert(bundleIdentifier)
        pendingLockBundleIDs.remove(bundleIdentifier)
        NSLog("[MakLock] App session authenticated: %@", bundleIdentifier)
    }

    /// Clear all authentication sessions (called on idle timeout, sleep, Watch out of range).
    func clearAllAuthentications() {
        authenticatedApps.removeAll()
        pendingLockBundleIDs.removeAll()
        NSLog("[MakLock] All app sessions cleared")
    }

    /// Clear authentication for a specific app.
    func clearAuthentication(for bundleIdentifier: String) {
        authenticatedApps.remove(bundleIdentifier)
        pendingLockBundleIDs.remove(bundleIdentifier)
    }

    /// Check if an app is currently authenticated.
    func isAuthenticated(_ bundleIdentifier: String) -> Bool {
        authenticatedApps.contains(bundleIdentifier)
    }

    private enum AppEvent {
        case launch
        case activation
    }

    private func handleAppEvent(_ runningApp: NSRunningApplication, event: AppEvent) {
        guard let bundleID = runningApp.bundleIdentifier else { return }

        // Skip blacklisted system apps
        guard !SafetyManager.isBlacklisted(bundleID) else { return }

        // Check if this app is in the protected list
        let protectedApps = Defaults.shared.protectedApps
        guard let protectedApp = protectedApps.first(where: {
            $0.bundleIdentifier == bundleID && $0.isEnabled
        }) else { return }

        // Check if global protection is enabled
        let settings = Defaults.shared.appSettings
        guard settings.isProtectionEnabled else { return }

        // Skip if app is already authenticated in this session
        guard !authenticatedApps.contains(bundleID) else { return }

        // Don't show overlay if one is already showing
        guard !OverlayWindowService.shared.isShowing else { return }

        // Don't trigger if a prompt is already pending for this app
        guard !pendingLockBundleIDs.contains(bundleID) else { return }

        // A protected app can be running in the Dock with no open window, or can
        // relaunch in the background. That should lock its session, not interrupt
        // the app the user is currently using with an overlay.
        if event == .launch && !isForeground(runningApp) {
            NSLog("[MakLock] Ignoring background launch for protected app: %@ (%@)", protectedApp.name, bundleID)
            return
        }

        NSLog("[MakLock] Protected app detected: %@ (%@)", protectedApp.name, bundleID)
        pendingLockBundleIDs.insert(bundleID)
        detectedApp = protectedApp
        onProtectedAppDetected?(protectedApp)
    }

    private func startWindowStateMonitoring() {
        windowStateTimer?.invalidate()
        windowStateTimer = Timer.scheduledTimer(withTimeInterval: windowStateCheckInterval, repeats: true) { [weak self] _ in
            self?.refreshProtectedAppVisibilityState()
        }
    }

    private func stopWindowStateMonitoring() {
        windowStateTimer?.invalidate()
        windowStateTimer = nil
    }

    private func refreshProtectedAppVisibilityState() {
        clearAuthenticationsForNonVisibleApps()
        triggerLockIfFrontmostProtectedAppNeedsAuth()
    }

    private func clearAuthenticationsForNonVisibleApps() {
        guard !authenticatedApps.isEmpty else { return }

        for bundleID in Array(authenticatedApps) {
            guard let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == bundleID
            }) else {
                authenticatedApps.remove(bundleID)
                pendingLockBundleIDs.remove(bundleID)
                continue
            }

            clearAuthenticationIfNotUserVisible(app, bundleID: bundleID, reason: "window state check")
        }
    }

    private func triggerLockIfFrontmostProtectedAppNeedsAuth() {
        let protectedList = Defaults.shared.protectedApps
        let settings = Defaults.shared.appSettings

        guard settings.isProtectionEnabled else { return }
        guard !OverlayWindowService.shared.isShowing else { return }
        guard let runningApp = NSWorkspace.shared.frontmostApplication,
              let bundleID = runningApp.bundleIdentifier,
              let protectedApp = protectedList.first(where: {
                  $0.bundleIdentifier == bundleID && $0.isEnabled
              }) else {
            return
        }
        guard !authenticatedApps.contains(bundleID) else { return }
        guard !pendingLockBundleIDs.contains(bundleID) else { return }
        guard AppWindowInspector.hasUserVisibleWindow(for: runningApp) else { return }

        NSLog("[MakLock] Frontmost protected app needs authentication: %@ (%@)", protectedApp.name, bundleID)
        pendingLockBundleIDs.insert(bundleID)
        detectedApp = protectedApp
        onProtectedAppDetected?(protectedApp)
    }

    private func clearAuthenticationIfNotUserVisible(_ app: NSRunningApplication, bundleID: String, reason: String) {
        guard authenticatedApps.contains(bundleID) else { return }
        guard !app.isTerminated else {
            authenticatedApps.remove(bundleID)
            pendingLockBundleIDs.remove(bundleID)
            return
        }
        guard !AppWindowInspector.hasUserVisibleWindow(for: app) else { return }

        authenticatedApps.remove(bundleID)
        pendingLockBundleIDs.remove(bundleID)
        AppInactivityService.shared.cancelTimer(for: bundleID)
        NSLog("[MakLock] App is not user-visible (%@), auth cleared: %@", reason, bundleID)
    }

    private func isForeground(_ app: NSRunningApplication) -> Bool {
        guard let bundleID = app.bundleIdentifier else { return app.isActive }
        return app.isActive || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }
}

enum AppWindowInspector {
    static func hasUserVisibleWindow(for app: NSRunningApplication) -> Bool {
        guard !app.isHidden else { return false }

        let pid = app.processIdentifier
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return true
        }

        return windowList.contains { info in
            guard let windowPID = info[kCGWindowOwnerPID as String] as? Int32,
                  windowPID == pid,
                  let windowLayer = info[kCGWindowLayer as String] as? Int,
                  windowLayer == 0 else {
                return false
            }

            guard (info[kCGWindowIsOnscreen as String] as? Bool) == true else { return false }

            let alpha = numericValue(info[kCGWindowAlpha as String]) ?? 1
            guard alpha > 0.05 else { return false }

            guard let bounds = info[kCGWindowBounds as String] as? [String: Any] else {
                return true
            }

            let width = numericValue(bounds["Width"]) ?? 0
            let height = numericValue(bounds["Height"]) ?? 0
            return width >= 80 && height >= 80
        }
    }

    private static func numericValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            return number.doubleValue
        case let value as Double:
            return value
        case let value as CGFloat:
            return Double(value)
        case let value as Int:
            return Double(value)
        default:
            return nil
        }
    }
}

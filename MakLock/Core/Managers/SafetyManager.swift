import Foundation

/// Manages safety mechanisms to prevent the user from getting locked out.
///
/// Safety features:
/// - System blacklist prevents locking Terminal, Xcode, and other dev tools
final class SafetyManager {
    static let shared = SafetyManager()

    /// Bundle identifiers that can never be locked.
    static let systemBlacklist: Set<String> = [
        // Apple system apps
        "com.apple.Terminal",
        "com.apple.finder",
        "com.apple.ActivityMonitor",
        "com.apple.systempreferences",          // Monterey and earlier
        "com.apple.SystemSettings",              // Ventura+
        "com.apple.System-Preferences",

        // Development tools
        "com.apple.dt.Xcode",
        "com.googlecode.iterm2",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.sublimetext.4",
        "com.jetbrains.intellij",

        // MakLock itself
        "com.makmak.MakLock",
    ]

    private init() {}

    // MARK: - Blacklist

    /// Check whether an app is on the system blacklist and must never be locked.
    static func isBlacklisted(_ bundleIdentifier: String) -> Bool {
        return systemBlacklist.contains(bundleIdentifier)
    }
}

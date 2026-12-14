import Foundation

/// Central registry of all UserDefaults keys used by the app.
///
/// Using this enum instead of string literals means typos become compile
/// errors and the full set of persisted state is discoverable in one place.
enum DefaultsKey {
    // MARK: - Display state

    /// Bool — whether the internal display was toggled off.
    static let isInternalDisplayOff = "IsInternalDisplayOff"
    /// Bool — automatically disable the internal display when an external is connected.
    static let autoMode = "AutoMode"
    /// Bool — keep the Mac awake while the setting is enabled.
    static let keepScreenAwake = "KeepScreenAwake"
    /// Bool — route F1/F2 brightness keys to external displays.
    static let rerouteBrightnessKeys = "RerouteBrightnessKeys"
    /// Bool — show HUD toasts on display state changes.
    static let showStatusNotifications = "ShowStatusNotifications"
    /// [Int] — CGDirectDisplayIDs disabled externally in the previous session (crash recovery).
    static let disabledExternalDisplayIDs = "DisabledExternalDisplayIDs"
    /// [String: Bool] — display on/off layout saved for the next launch.
    static let savedDisplayLayout = "SavedDisplayLayoutForNextLaunch"
    /// Data — JSON-encoded per-display resolution preferences.
    static let displayModePreferences = "DisplayModePreferences"
    /// Int — legacy fallback for the cached internal display ID (superseded by file backup).
    static let backupInternalDisplayID = "BackupInternalDisplayID"

    // MARK: - Hotkey

    /// Int — virtual key code for the user-configurable toggle hotkey (default: D).
    static let toggleHotKeyCode = "ToggleHotKeyCode"
    /// Int — NSEvent.ModifierFlags raw value for the toggle hotkey (default: command+control).
    static let toggleHotKeyModifiers = "ToggleHotKeyModifiers"

    // MARK: - App behavior

    /// [String] — comma-separated bundle IDs excluded from auto-quit.
    static let autoQuitExclusions = "AutoQuitExclusions"
    /// Bool — quit apps that have no windows for a grace period.
    static let quitAppsWithoutWindows = "QuitAppsWithoutWindows"
    /// Data — JSON-encoded user display scenes.
    static let savedUserScenes = "SavedUserScenes"

    // MARK: - Onboarding

    /// Bool — the permission onboarding panel has already been shown once.
    static let permissionPromptShown = "PermissionPromptShown"
}

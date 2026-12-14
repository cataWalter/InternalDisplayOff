import CoreGraphics
import Foundation

/// All UserDefaults / disk persistence used by DisplayManager, extracted so the
/// display logic never touches storage directly. Some call sites run on background
/// queues (restore retries), hence the lock around the UserDefaults access.
final class DisplayStateStore {
    private let lock = NSLock()
    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    // MARK: - Internal display backup ID (disk)

    private var backupFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("InternalDisplayOff", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("internal_display_backup_id")
    }

    // Legacy location from earlier versions (dotfile in the home directory).
    private var legacyBackupFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".internal_display_backup_id")
    }

    func saveInternalDisplayID(_ displayID: CGDirectDisplayID) {
        try? String(displayID).write(to: backupFileURL, atomically: true, encoding: .utf8)
    }

    func loadInternalDisplayID() -> CGDirectDisplayID? {
        if let s = try? String(contentsOf: backupFileURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let id = UInt32(s) {
            return CGDirectDisplayID(id)
        }
        // One-time migration from the legacy home-directory dotfile.
        if let s = try? String(contentsOf: legacyBackupFileURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let id = UInt32(s) {
            saveInternalDisplayID(CGDirectDisplayID(id))
            try? FileManager.default.removeItem(at: legacyBackupFileURL)
            logger.info("Migrated internal display backup ID from legacy dotfile.")
            return CGDirectDisplayID(id)
        }
        return nil
    }

    // MARK: - Persisted disabled external IDs

    /// External display IDs currently persisted as disabled (may be stale after a crash).
    func disabledExternalIDs() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return userDefaults.array(forKey: DefaultsKey.disabledExternalDisplayIDs) as? [Int] ?? []
    }

    /// Persists external display IDs that we have disabled so they survive a crash/force-quit.
    func persistDisabledExternalIDs(_ ids: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        userDefaults.set(ids, forKey: DefaultsKey.disabledExternalDisplayIDs)
    }

    /// Stores the IDs that could NOT be re-enabled; clears the key when everything is back.
    func storeRemainingDisabledIDs(_ ids: [CGDirectDisplayID]) {
        lock.lock()
        defer { lock.unlock() }
        guard !ids.isEmpty else {
            userDefaults.removeObject(forKey: DefaultsKey.disabledExternalDisplayIDs)
            return
        }
        userDefaults.set(ids.map { Int($0) }, forKey: DefaultsKey.disabledExternalDisplayIDs)
        logger.error("Could not re-enable \(ids.count) external display(s); will retry on next launch.")
    }

    // MARK: - Saved display layout

    func savedLayout() -> [String: Bool]? {
        lock.lock()
        defer { lock.unlock() }
        return userDefaults.dictionary(forKey: DefaultsKey.savedDisplayLayout) as? [String: Bool]
    }

    func saveLayout(_ state: [String: Bool]) {
        lock.lock()
        defer { lock.unlock() }
        userDefaults.set(state, forKey: DefaultsKey.savedDisplayLayout)
    }

    // MARK: - Display mode preferences

    func allModePreferences() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return userDefaults.dictionary(forKey: DefaultsKey.displayModePreferences) as? [String: String] ?? [:]
    }

    func setModePreference(_ value: String, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        var stored = allModePreferencesUnlocked()
        stored[key] = value
        userDefaults.set(stored, forKey: DefaultsKey.displayModePreferences)
    }

    private func allModePreferencesUnlocked() -> [String: String] {
        userDefaults.dictionary(forKey: DefaultsKey.displayModePreferences) as? [String: String] ?? [:]
    }
}
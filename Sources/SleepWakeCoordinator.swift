import CoreGraphics
import Foundation

/// Sleep/wake state snapshot for DisplayManager, extracted so the timing-sensitive
/// bookkeeping around willSleep/didWake lives in one place.
///
/// macOS re-enables all displays on wake, so DisplayManager captures which displays
/// were disabled before sleep and re-applies that state after wake settles. The
/// coordinator owns the captured snapshot and the sleep/wake flags; DisplayManager
/// still performs the actual display reconfiguration.
///
/// Thread safety: the flags are written from Workspace notifications (main queue)
/// and read from the reconfiguration callback thread, so access is lock-guarded.
final class SleepWakeCoordinator {
    private let lock = NSLock()

    private var wasInternalDisplayOffBeforeSleep = false
    private var disabledExternalStatesBeforeSleep: [CGDirectDisplayID: DisplayState] = [:]
    private var isSystemOrScreensAsleep = false
    private var isWakeRestorePending = false

    /// True while the system or screens are asleep (including the sleep transition).
    var isAsleep: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isSystemOrScreensAsleep
    }

    /// True while a wake-restore sequence is in flight.
    var isWakeRestorePendingFlag: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isWakeRestorePending
    }

    /// Captures the pre-sleep state. Only the first capture per sleep episode is kept —
    /// screensDidSleep fires right after willSleep and must not overwrite the snapshot
    /// with the already-reconfigured state.
    ///
    /// Returns the snapshot summary for logging, including whether this was the
    /// first capture of the sleep episode.
    func captureBeforeSleep(internalDisplayOff: Bool, disabledExternalStates: [CGDirectDisplayID: DisplayState]) -> (internalOff: Bool, externalCount: Int, firstCapture: Bool) {
        lock.lock()
        let alreadyAsleep = isSystemOrScreensAsleep
        isSystemOrScreensAsleep = true
        if !alreadyAsleep {
            wasInternalDisplayOffBeforeSleep = internalDisplayOff
            disabledExternalStatesBeforeSleep = disabledExternalStates
        }
        let savedInternalOff = wasInternalDisplayOffBeforeSleep
        let savedExternalCount = disabledExternalStatesBeforeSleep.count
        lock.unlock()
        return (savedInternalOff, savedExternalCount, !alreadyAsleep)
    }

    /// Called on the first wake notification. Clears the sleep flag and claims the
    /// wake-restore slot. Returns nil when a restore is already in flight, otherwise
    /// the snapshot to re-apply.
    func beginWakeRestore() -> (shouldDisableInternal: Bool, externalIDsToRestore: Set<CGDirectDisplayID>)? {
        lock.lock()
        isSystemOrScreensAsleep = false
        if isWakeRestorePending {
            lock.unlock()
            return nil
        }
        isWakeRestorePending = true
        let snapshot = (
            shouldDisableInternal: wasInternalDisplayOffBeforeSleep,
            externalIDsToRestore: Set(disabledExternalStatesBeforeSleep.keys)
        )
        lock.unlock()
        return snapshot
    }

    /// The pre-sleep state of an external display, if it was disabled before sleep.
    func externalStateBeforeSleep(for displayID: CGDirectDisplayID) -> DisplayState? {
        lock.lock()
        defer { lock.unlock() }
        return disabledExternalStatesBeforeSleep[displayID]
    }

    /// Whether the built-in display was off before sleep (used to decide whether the
    /// built-in should be re-disabled when a display reappears during wake).
    var internalWasOffBeforeSleep: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wasInternalDisplayOffBeforeSleep
    }

    /// Clears the wake-restore slot and the captured snapshot.
    func endWakeRestore() {
        lock.lock()
        isWakeRestorePending = false
        wasInternalDisplayOffBeforeSleep = false
        disabledExternalStatesBeforeSleep.removeAll()
        lock.unlock()
    }
}
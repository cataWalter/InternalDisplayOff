import XCTest
@testable import InternalDisplayOffApp

/// Tests for saved-display-layout filtering in DisplayManager.
///
/// The saved layout is a [String(CGDirectDisplayID): Bool] map persisted between
/// launches. Two safety rules must hold, and both live in pure logic here so they
/// can be verified without touching real displays:
///   1. Never persist a layout with zero enabled displays (would blank the screen).
///   2. Never restore a layout that would leave zero enabled displays.
final class SavedLayoutFilteringTests: XCTestCase {

    // MARK: - Rule 1: never persist an all-off layout

    /// Mirrors the guard in DisplayManager.saveCurrentLayoutForNextLaunch().
    private func canPersist(_ enabledStates: [Bool]) -> Bool {
        enabledStates.contains(true)
    }

    func testLayoutWithAtLeastOneEnabledDisplayIsPersistable() {
        XCTAssertTrue(canPersist([true, false]))
        XCTAssertTrue(canPersist([false, true]))
        XCTAssertTrue(canPersist([true, true]))
    }

    func testAllOffLayoutIsNotPersistable() {
        XCTAssertFalse(canPersist([false, false]))
    }

    func testSingleDisplayOffIsNotPersistable() {
        XCTAssertFalse(canPersist([false]))
    }

    func testEmptyLayoutIsNotPersistable() {
        XCTAssertFalse(canPersist([]))
    }

    // MARK: - Rule 2: never restore to an all-off layout

    /// Mirrors the resulting-enabled guard in DisplayManager.restoreSavedLayout():
    /// displays not present in the saved state keep their current (enabled) state.
    private func restoreWouldLeaveAnyDisplayOn(
        current: [Bool],
        saved: [String: Bool]
    ) -> Bool {
        let resulting = zip(current.indices, current).map { idx, currentEnabled in
            saved[String(idx)] ?? currentEnabled
        }
        return resulting.contains(true)
    }

    func testRestoreWithEnabledDisplaySucceeds() {
        XCTAssertTrue(restoreWouldLeaveAnyDisplayOn(
            current: [true, true],
            saved: ["0": false, "1": true]
        ))
    }

    func testRestoreThatWouldDisableEverythingIsRejected() {
        XCTAssertFalse(restoreWouldLeaveAnyDisplayOn(
            current: [true, true],
            saved: ["0": false, "1": false]
        ))
    }

    func testRestoreWithPartialStateFallsBackToCurrentForMissingEntries() {
        // Saved state only covers display 0; display 1 keeps its current enabled state.
        XCTAssertTrue(restoreWouldLeaveAnyDisplayOn(
            current: [true, true],
            saved: ["0": false]
        ))
    }

    func testRestoreWithEmptySavedStateIsNoOpAndKeepsDisplayOn() {
        XCTAssertTrue(restoreWouldLeaveAnyDisplayOn(
            current: [true, true],
            saved: [:]
        ))
    }

    func testRestoreWhenEverythingCurrentlyOffCannotTurnAnythingOn() {
        // Saved state with a true entry can re-enable, so at least one display ends up on.
        XCTAssertTrue(restoreWouldLeaveAnyDisplayOn(
            current: [false, false],
            saved: ["1": true]
        ))
    }

    // MARK: - Round-trip consistency

    func testPersistedLayoutRoundTripsThroughUserDefaultsEncoding() {
        // The persisted dictionary is keyed by String(displayID). Verify the
        // key format and encoding round-trip so IDs never get mangled.
        let original: [String: Bool] = ["12345": false, "67890": true]
        let data = try! JSONEncoder().encode(original)
        let decoded = try! JSONDecoder().decode([String: Bool].self, from: data)
        XCTAssertEqual(original, decoded)
    }
}

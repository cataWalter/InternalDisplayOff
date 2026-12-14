import XCTest
@testable import InternalDisplayOffApp

/// Tests for the pure decision made in DisplayManager.restoreDisabledExternalDisplaysAfterWake().
///
/// macOS re-enables every display on wake. Before sleep the app remembers which
/// external displays were disabled; on wake it re-disables them — but never at the
/// cost of a blank screen: if no other display would remain on, all are kept enabled.
final class WakeRestoreDecisionTests: XCTestCase {

    private typealias Display = (id: CGDirectDisplayID, isBuiltin: Bool, enabled: Bool)

    private let internalID: CGDirectDisplayID = 1
    private let externalA: CGDirectDisplayID = 2
    private let externalB: CGDirectDisplayID = 3

    private func plan(
        remembered: Set<CGDirectDisplayID>,
        _ displays: [Display]
    ) -> Set<CGDirectDisplayID> {
        let result = DisplayManager.planWakeRestore(rememberedIDs: remembered, displays: displays)
        XCTAssertFalse(result.keptEnabledDueToNoOtherDisplay)
        return result.toDisable
    }

    // MARK: - Normal restore

    func testRemembersDisabledExternalAndReDisablesIt() {
        let result = plan(
            remembered: [externalA],
            [
                (id: internalID, isBuiltin: true, enabled: true),
                (id: externalA, isBuiltin: false, enabled: true),
            ]
        )
        XCTAssertEqual(result, [externalA])
    }

    func testEmptyRememberedSetDisablesNothing() {
        let result = plan(
            remembered: [],
            [
                (id: internalID, isBuiltin: true, enabled: true),
                (id: externalA, isBuiltin: false, enabled: true),
            ]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testAlreadyEnabledDisplaysAreNotTouched() {
        // externalA was disabled before sleep but is already off after wake — nothing to do.
        let result = plan(
            remembered: [externalA],
            [
                (id: internalID, isBuiltin: true, enabled: true),
                (id: externalA, isBuiltin: false, enabled: false),
            ]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testInternalDisplayIsNeverReDisabledHere() {
        // Even if the remembered set somehow contains the built-in id, the planner
        // must only pick external displays.
        let result = plan(
            remembered: [internalID, externalA],
            [
                (id: internalID, isBuiltin: true, enabled: true),
                (id: externalA, isBuiltin: false, enabled: true),
            ]
        )
        XCTAssertEqual(result, [externalA])
    }

    func testRememberedDisplayUnpluggedDuringSleepIsSkipped() {
        // externalB was remembered but no longer appears in the display list.
        let result = plan(
            remembered: [externalA, externalB],
            [
                (id: internalID, isBuiltin: true, enabled: true),
                (id: externalA, isBuiltin: false, enabled: true),
            ]
        )
        XCTAssertEqual(result, [externalA])
    }

    // MARK: - Blank-screen guard

    func testKeepsEverythingEnabledWhenOnlyTheRememberedDisplayIsOn() {
        // Only externalA is enabled; disabling it would blank the screen.
        let result = DisplayManager.planWakeRestore(
            rememberedIDs: [externalA],
            displays: [(id: externalA, isBuiltin: false, enabled: true)]
        )
        XCTAssertTrue(result.keptEnabledDueToNoOtherDisplay)
        XCTAssertTrue(result.toDisable.isEmpty)
    }

    func testAllRememberedDisabledMeansNothingToDo() {
        let result = DisplayManager.planWakeRestore(
            rememberedIDs: [externalA],
            displays: [
                (id: internalID, isBuiltin: true, enabled: false),
                (id: externalA, isBuiltin: false, enabled: false),
            ]
        )
        XCTAssertFalse(result.keptEnabledDueToNoOtherDisplay)
        XCTAssertTrue(result.toDisable.isEmpty)
    }

    func testDisablingAllRememberedDisplaysWouldBlankScreenSoNoneAreDisabled() {
        // Remembered: externalA + externalB, both enabled after wake, nothing else.
        // Disabling both would leave no enabled display — the planner must keep them on.
        let result = DisplayManager.planWakeRestore(
            rememberedIDs: [externalA, externalB],
            displays: [
                (id: externalA, isBuiltin: false, enabled: true),
                (id: externalB, isBuiltin: false, enabled: true),
            ]
        )
        XCTAssertTrue(result.keptEnabledDueToNoOtherDisplay)
        XCTAssertTrue(result.toDisable.isEmpty)
    }

    func testOneRememberedDisplayIsSkippedWhenDisablingTheOtherWouldBlank() {
        // Only externalA is remembered and enabled; externalB is enabled but NOT
        // remembered, so it stays on and externalA can safely be re-disabled.
        let result = DisplayManager.planWakeRestore(
            rememberedIDs: [externalA],
            displays: [
                (id: externalA, isBuiltin: false, enabled: true),
                (id: externalB, isBuiltin: false, enabled: true),
            ]
        )
        XCTAssertFalse(result.keptEnabledDueToNoOtherDisplay)
        XCTAssertEqual(result.toDisable, [externalA])
    }
}
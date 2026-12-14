import XCTest
@testable import InternalDisplayOffApp

/// Tests for the pure planning seam used by DisplayManager.applySceneState().
///
/// The scene planner decides the minimal set of display changes implied by a scene
/// state map ([String(CGDirectDisplayID): Bool]) and must never plan a configuration
/// that would leave every display disabled (that would blank the screen).
final class SceneApplicationPlanTests: XCTestCase {

    private typealias Display = (id: CGDirectDisplayID, enabled: Bool)

    // CGDirectDisplayID is UInt32; any values work for pure planning.
    private let internalID: CGDirectDisplayID = 1
    private let externalA: CGDirectDisplayID = 2
    private let externalB: CGDirectDisplayID = 3

    private func plan(
        _ displays: [Display],
        targets: [String: Bool]
    ) -> (changes: [(CGDirectDisplayID, Bool)], resultingEnabled: [CGDirectDisplayID: Bool]) {
        DisplayManager.planSceneChanges(displays: displays, targets: targets)
    }

    // MARK: - Change computation

    func testTargetsMatchingCurrentStateProduceNoChanges() {
        let result = plan(
            [(id: internalID, enabled: true), (id: externalA, enabled: false)],
            targets: ["1": true, "2": false]
        )
        XCTAssertTrue(result.changes.isEmpty)
        XCTAssertEqual(result.resultingEnabled, [internalID: true, externalA: false])
    }

    func testOnlyMismatchedDisplaysAppearInChanges() {
        let result = plan(
            [(id: internalID, enabled: true), (id: externalA, enabled: false)],
            targets: ["1": false, "2": true]
        )
        XCTAssertEqual(result.changes.count, 2)
        XCTAssertTrue(result.changes.contains { $0.0 == internalID && $0.1 == false })
        XCTAssertTrue(result.changes.contains { $0.0 == externalA && $0.1 == true })
    }

    func testMissingTargetsDefaultToCurrentStateAndAreNotChanged() {
        // The scene state omits externalB entirely; it must keep its current state.
        let result = plan(
            [(id: internalID, enabled: true), (id: externalB, enabled: true)],
            targets: ["1": false]
        )
        XCTAssertEqual(result.changes.count, 1)
        XCTAssertEqual(result.changes.first?.0, internalID)
        XCTAssertEqual(result.changes.first?.1, false)
        XCTAssertEqual(result.resultingEnabled[externalB], true)
    }

    // MARK: - Blank-screen guard

    func testPlanThatWouldDisableEverythingIsDetectable() {
        let result = plan(
            [(id: internalID, enabled: true), (id: externalA, enabled: false)],
            targets: ["1": false, "2": false]
        )
        // applySceneState refuses scenes where resultingEnabled has no true values.
        XCTAssertFalse(result.resultingEnabled.values.contains(true))
    }

    func testSingleEnabledDisplaySceneIsAllowed() {
        let result = plan(
            [(id: internalID, enabled: true), (id: externalA, enabled: false)],
            targets: ["1": false, "2": true]
        )
        XCTAssertTrue(result.resultingEnabled.values.contains(true))
    }

    func testEmptyDisplayListYieldsEmptyPlan() {
        let result = plan([], targets: ["1": true])
        XCTAssertTrue(result.changes.isEmpty)
        XCTAssertTrue(result.resultingEnabled.isEmpty)
    }

    // MARK: - Has-enables detection (drives the post-apply refresh)

    func testEnableChangesAreDetectedForRefresh() {
        let result = plan(
            [(id: internalID, enabled: false)],
            targets: ["1": true]
        )
        XCTAssertTrue(result.changes.contains { $0.1 })
    }
}
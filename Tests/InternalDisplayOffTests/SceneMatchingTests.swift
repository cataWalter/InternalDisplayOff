import XCTest
@testable import InternalDisplayOffApp

/// Tests for scene matching in SceneManager.
///
/// A DisplayScene stores [String(displayID): isEnabled] snapshots. A scene
/// "matches" the current display set only when every currently connected
/// display has exactly the recorded state — this is what lets the UI show
/// which scene is active.
final class SceneMatchingTests: XCTestCase {

    private func makeDisplay(id: CGDirectDisplayID, enabled: Bool) -> DisplayState {
        DisplayState(
            id: id,
            name: "Display \(id)",
            isBuiltin: false,
            physicalSizeInches: 27,
            resolution: CGSize(width: 1920, height: 1080),
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            isEnabled: enabled
        )
    }

    private func makeScene(id: String, state: [String: Bool]) -> DisplayScene {
        DisplayScene(id: id, name: "Scene \(id)", state: state)
    }

    func testExactMatchIsFound() {
        let displays = [makeDisplay(id: 1, enabled: true), makeDisplay(id: 2, enabled: false)]
        let scene = makeScene(id: "s1", state: ["1": true, "2": false])
        let match = SceneManager.matchedScene(displays: displays, among: [scene])
        XCTAssertEqual(match?.id, "s1")
    }

    func testSceneWithMissingEntryDoesNotMatch() {
        // Scene does not record display 2, so it cannot match a set containing display 2.
        let displays = [makeDisplay(id: 1, enabled: true), makeDisplay(id: 2, enabled: false)]
        let scene = makeScene(id: "s1", state: ["1": true])
        let match = SceneManager.matchedScene(displays: displays, among: [scene])
        XCTAssertNil(match)
    }

    func testSceneWithDifferentStateDoesNotMatch() {
        let displays = [makeDisplay(id: 1, enabled: true)]
        let scene = makeScene(id: "s1", state: ["1": false])
        let match = SceneManager.matchedScene(displays: displays, among: [scene])
        XCTAssertNil(match)
    }

    func testFirstMatchingSceneWins() {
        let displays = [makeDisplay(id: 1, enabled: true)]
        let first = makeScene(id: "first", state: ["1": true])
        let second = makeScene(id: "second", state: ["1": true])
        let match = SceneManager.matchedScene(displays: displays, among: [first, second])
        XCTAssertEqual(match?.id, "first")
    }

    func testNoScenesMeansNoMatch() {
        let displays = [makeDisplay(id: 1, enabled: true)]
        XCTAssertNil(SceneManager.matchedScene(displays: displays, among: []))
    }

    func testSceneWithStaleExtraEntryStillMatches() {
        // A scene saved with an extra (disconnected) display still matches —
        // matching only requires all *current* displays to agree.
        let displays = [makeDisplay(id: 1, enabled: true)]
        let scene = makeScene(id: "s1", state: ["1": true, "999": false])
        let match = SceneManager.matchedScene(displays: displays, among: [scene])
        XCTAssertEqual(match?.id, "s1")
    }

    func testEmptyDisplaySetMatchesAnyScene() {
        // allSatisfy over an empty collection is true: with no displays connected,
        // the first scene is reported as matched. Documents current behavior.
        let scene = makeScene(id: "s1", state: ["1": true])
        let match = SceneManager.matchedScene(displays: [], among: [scene])
        XCTAssertEqual(match?.id, "s1")
    }

    // MARK: - Exclusion list parsing (AutoQuitManager)

    func testParseExclusionsTrimsAndDropsEmpties() {
        XCTAssertEqual(
            AutoQuitManager.parseExclusions("com.apple.Safari, com.audible.Audible ,,com.foo"),
            ["com.apple.Safari", "com.audible.Audible", "com.foo"]
        )
    }

    func testParseExclusionsHandlesEmptyAndWhitespaceInput() {
        XCTAssertEqual(AutoQuitManager.parseExclusions(""), [])
        XCTAssertEqual(AutoQuitManager.parseExclusions("   "), [])
        XCTAssertEqual(AutoQuitManager.parseExclusions(",,,"), [])
    }

    func testParseExclusionsSingleEntry() {
        XCTAssertEqual(AutoQuitManager.parseExclusions("com.example.app"), ["com.example.app"])
    }
}

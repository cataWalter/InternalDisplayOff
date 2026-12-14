import XCTest
import Carbon
@testable import InternalDisplayOffApp

/// Tests for the pure parts of HotKeyPreferences: validation, Carbon modifier
/// translation, and display-string rendering. UserDefaults-backed accessors are
/// not covered here (shared state), only the deterministic functions.
final class HotKeyPreferencesTests: XCTestCase {

    // MARK: - Validation

    func testHotKeyWithCommandModifierIsValid() {
        XCTAssertTrue(HotKeyPreferences.isValid(keyCode: kVK_ANSI_D, modifiers: [.command]))
    }

    func testHotKeyWithControlModifierIsValid() {
        XCTAssertTrue(HotKeyPreferences.isValid(keyCode: kVK_ANSI_D, modifiers: [.control]))
    }

    func testHotKeyWithOptionOrShiftIsValid() {
        XCTAssertTrue(HotKeyPreferences.isValid(keyCode: kVK_ANSI_D, modifiers: [.option]))
        XCTAssertTrue(HotKeyPreferences.isValid(keyCode: kVK_ANSI_D, modifiers: [.shift]))
    }

    func testPlainKeyWithoutModifiersIsInvalid() {
        XCTAssertFalse(HotKeyPreferences.isValid(keyCode: kVK_ANSI_D, modifiers: []))
    }

    func testFunctionOnlyModifierIsInvalid() {
        // Fn alone must not count as a modifier — otherwise plain keys get hijacked.
        XCTAssertFalse(HotKeyPreferences.isValid(keyCode: kVK_ANSI_D, modifiers: [.function]))
    }

    // MARK: - Carbon modifier translation

    func testDefaultShortcutMapsToControlPlusCommand() {
        let carbon = HotKeyPreferences.carbonModifiers(from: HotKeyPreferences.defaultModifiers)
        let expected = UInt32(cmdKey) | UInt32(controlKey)
        XCTAssertEqual(carbon, expected)
    }

    func testEachModifierMapsIndependently() {
        XCTAssertEqual(HotKeyPreferences.carbonModifiers(from: [.shift]), UInt32(shiftKey))
        XCTAssertEqual(HotKeyPreferences.carbonModifiers(from: [.option]), UInt32(optionKey))
        XCTAssertEqual(HotKeyPreferences.carbonModifiers(from: []), 0)
    }

    func testFunctionModifierIsIgnored() {
        XCTAssertEqual(HotKeyPreferences.carbonModifiers(from: [.function]), 0)
    }

    // MARK: - Display string

    func testDefaultShortcutDisplaysAsControlCommandD() {
        let display = HotKeyPreferences.displayString(
            keyCode: HotKeyPreferences.defaultKeyCode,
            modifiers: HotKeyPreferences.defaultModifiers
        )
        XCTAssertEqual(display, "⌃⌘D")
    }

    func testModifierOrderIsControlOptionShiftCommand() {
        let display = HotKeyPreferences.displayString(
            keyCode: kVK_ANSI_A,
            modifiers: [.command, .shift, .option, .control]
        )
        XCTAssertEqual(display, "⌃⌥⇧⌘A")
    }

    func testSpecialKeysRenderWithSymbols() {
        XCTAssertEqual(HotKeyPreferences.keyName(for: kVK_Space), "Space")
        XCTAssertEqual(HotKeyPreferences.keyName(for: kVK_Return), "↩")
        XCTAssertEqual(HotKeyPreferences.keyName(for: kVK_Escape), "⎋")
    }

    func testUnknownKeyCodeRendersPlaceholder() {
        XCTAssertEqual(HotKeyPreferences.keyName(for: 0x7FF), "?")
    }
}
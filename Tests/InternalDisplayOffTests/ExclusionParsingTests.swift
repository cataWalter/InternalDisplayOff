import XCTest
@testable import InternalDisplayOffApp

/// Tests for AutoQuitManager.parseExclusions(), the comma-separated exclusion-list
/// parser used by the "quit apps without windows" feature.
final class ExclusionParsingTests: XCTestCase {

    func testEmptyStringYieldsNoExclusions() {
        XCTAssertTrue(AutoQuitManager.parseExclusions("").isEmpty)
    }

    func testSingleBundleID() {
        XCTAssertEqual(AutoQuitManager.parseExclusions("com.example.app"), ["com.example.app"])
    }

    func testCommaSeparatedListPreservesOrder() {
        XCTAssertEqual(
            AutoQuitManager.parseExclusions("com.a.app,com.b.app,com.c.app"),
            ["com.a.app", "com.b.app", "com.c.app"]
        )
    }

    func testWhitespaceAroundEntriesIsTrimmed() {
        XCTAssertEqual(
            AutoQuitManager.parseExclusions("  com.a.app ,\tcom.b.app  "),
            ["com.a.app", "com.b.app"]
        )
    }

    func testEmptyEntriesAreFilteredOut() {
        XCTAssertEqual(
            AutoQuitManager.parseExclusions("com.a.app,,com.b.app,"),
            ["com.a.app", "com.b.app"]
        )
    }

    func testCommasOnlyYieldNoExclusions() {
        XCTAssertTrue(AutoQuitManager.parseExclusions(",,,,").isEmpty)
    }

    func testWhitespaceOnlyYieldNoExclusions() {
        XCTAssertTrue(AutoQuitManager.parseExclusions("   ").isEmpty)
    }

    func testDuplicateEntriesArePreservedByParser() {
        // The parser is deliberately dumb; deduplication (if any) happens at the call site.
        XCTAssertEqual(
            AutoQuitManager.parseExclusions("com.a.app,com.a.app"),
            ["com.a.app", "com.a.app"]
        )
    }
}
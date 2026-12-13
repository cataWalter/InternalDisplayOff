import XCTest
@testable import InternalDisplayOffApp

/// Tests for the SkyLight headless-placeholder detection used by DisplayManager.
///
/// When every physical display is off or unplugged, SkyLight keeps
/// CGGetActiveDisplayList non-empty by inserting a placeholder with vendor
/// 'unkn' and model 'virt'. The app must treat that placeholder as
/// non-existent, otherwise "no display left" safety checks never trigger.
final class HeadlessPlaceholderDisplayTests: XCTestCase {

    // MARK: - Helpers

    private func isPlaceholder(
        builtin: Bool = false,
        vendor: UInt32,
        model: UInt32,
        trackedSession: Bool = false,
        virtualDevice: Bool = false,
        airPlay: Bool = false
    ) -> Bool {
        DisplayManager.isHeadlessPlaceholderDisplay(
            isBuiltin: builtin,
            vendorID: vendor,
            modelID: model,
            hasTrackedVirtualSession: trackedSession,
            isVirtualDevice: virtualDevice,
            isAirPlay: airPlay
        )
    }

    // MARK: - Real placeholders

    func testUnknownVendorVirtModelIsPlaceholder() {
        XCTAssertTrue(isPlaceholder(
            vendor: DisplayManager.unknownDisplayVendorID,
            model: DisplayManager.virtualDisplayModelID
        ))
    }

    func testPlaceholderDetectionIgnoresTrackedSessionFlagForUnknownVendorPair() {
        // Even if a session is tracked, the canonical 'unkn'/'virt' pair is a placeholder.
        XCTAssertTrue(isPlaceholder(
            vendor: DisplayManager.unknownDisplayVendorID,
            model: DisplayManager.virtualDisplayModelID,
            trackedSession: true
        ))
    }

    func testAppVendorIDWithoutTrackedSessionIsPlaceholder() {
        // The app's virtual HiDPI vendor ID only counts as a placeholder when the
        // session that created it is no longer tracked (leaked/stale entry).
        XCTAssertTrue(isPlaceholder(
            vendor: DisplayManager.internalVirtualHiDPIVendorID,
            model: 0x1234,
            trackedSession: false
        ))
    }

    func testAppVendorIDWithTrackedSessionIsNotPlaceholder() {
        XCTAssertFalse(isPlaceholder(
            vendor: DisplayManager.internalVirtualHiDPIVendorID,
            model: 0x1234,
            trackedSession: true
        ))
    }

    func testUnknownVendorVirtualDeviceWithoutAirPlayIsPlaceholder() {
        XCTAssertTrue(isPlaceholder(
            vendor: DisplayManager.unknownDisplayVendorID,
            model: 0x9999,
            virtualDevice: true,
            airPlay: false
        ))
    }

    func testUnknownVendorVirtualDeviceWithAirPlayIsNotPlaceholder() {
        // AirPlay displays report as virtual devices but are real, user-visible outputs.
        XCTAssertFalse(isPlaceholder(
            vendor: DisplayManager.unknownDisplayVendorID,
            model: 0x9999,
            virtualDevice: true,
            airPlay: true
        ))
    }

    // MARK: - Real displays must never be treated as placeholders

    func testBuiltinDisplayIsNeverPlaceholder() {
        // Built-in panel with the exact placeholder vendor/model pair — must still be real.
        XCTAssertFalse(isPlaceholder(
            builtin: true,
            vendor: DisplayManager.unknownDisplayVendorID,
            model: DisplayManager.virtualDisplayModelID
        ))
    }

    func testNormalExternalDisplayIsNotPlaceholder() {
        XCTAssertFalse(isPlaceholder(
            vendor: 0x1002,  // AMD
            model: 0x9990,
            virtualDevice: false,
            airPlay: false
        ))
    }

    func testVendorIDCollisionAloneIsNotPlaceholder() {
        // Unknown vendor but a non-'virt' model and not a virtual device: real display.
        XCTAssertFalse(isPlaceholder(
            vendor: DisplayManager.unknownDisplayVendorID,
            model: 0x4321,
            virtualDevice: false,
            airPlay: false
        ))
    }

    func testVirtualDeviceFlagAloneIsNotPlaceholder() {
        // Virtual device flag with a known (non-'unkn') vendor: not treated as placeholder.
        XCTAssertFalse(isPlaceholder(
            vendor: 0x05AC,  // Apple
            model: 0x0001,
            virtualDevice: true,
            airPlay: false
        ))
    }

    // MARK: - Constant sanity

    func testConstantsMatchExpectedFourCCs() {
        XCTAssertEqual(DisplayManager.unknownDisplayVendorID, 0x756e6b6e) // 'unkn'
        XCTAssertEqual(DisplayManager.virtualDisplayModelID, 0x76697274)  // 'virt'
        XCTAssertEqual(DisplayManager.internalVirtualHiDPIVendorID, 0x4944) // 'ID'
    }
}

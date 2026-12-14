import Foundation
import CoreGraphics
import AppKit
import OSLog

// Shared by the private-API helper and the DisplayManager code in this module.
let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "InternalDisplayOff", category: "DisplayManager")

// MARK: - Private API Helper

class PrivateAPI {
    typealias SLSConfigureDisplayEnabledFunc = @convention(c) (OpaquePointer?, CGDirectDisplayID, Int32) -> CGError
    typealias CoreDisplayInfoDictFunc = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    // dlopen/dlsym handles: immutable after first use, initialized once per process.
    nonisolated(unsafe) static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    nonisolated(unsafe) static let coreDisplay = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)

    static let ConfigureDisplayEnabled: SLSConfigureDisplayEnabledFunc? = {
        guard skyLight != nil else { return nil }
        let names = ["SLSConfigureDisplayEnabled", "CGSConfigureDisplayEnabled"]
        for name in names {
            if let sym = dlsym(skyLight, name) {
                logger.debug("Found private API: \(name)")
                return unsafeBitCast(sym, to: SLSConfigureDisplayEnabledFunc.self)
            }
        }
        return nil
    }()

    static let DisplayCreateInfoDictionary: CoreDisplayInfoDictFunc? = {
        guard let coreDisplay, let sym = dlsym(coreDisplay, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        return unsafeBitCast(sym, to: CoreDisplayInfoDictFunc.self)
    }()

    static func displayInfoDictionary(for displayID: CGDirectDisplayID) -> [String: Any]? {
        DisplayCreateInfoDictionary?(displayID)?.takeRetainedValue() as? [String: Any]
    }
}

// MARK: - Reconfiguration callback

func displayReconfigurationCallBack(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags, userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo = userInfo else { return }
    let manager = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
    if manager.isVirtualHiDPIDisplay(display) {
        return
    }
    guard !flags.contains(.beginConfigurationFlag) else { return }

    if flags.contains(.removeFlag) || flags.contains(.disabledFlag) {
        if flags.contains(.removeFlag) {
            manager.handlePhysicalDisplayRemoved(display)
            // Proactive CGError 1014 fix: if this was the last external display while the
            // built-in is off, start the restore now instead of waiting for the fallback timer.
            manager.handlePotentialLastExternalRemoval(display)
        }
        // A physical removal or disable can leave zero active displays (CGError 1014
        // while the reconfiguration settles). The emergency restore chain below plus
        // the fallback timer in DisplayManager covers that case.
        manager.emergencyHardwareCheck()
        DispatchQueue.main.async { manager.handleHardwareDisplayChange() }
    } else if flags.contains(.addFlag) {
        manager.disableReturningDisplayIfNeeded(display)
        DispatchQueue.main.async { manager.handleHardwareDisplayChange() }
    }
}

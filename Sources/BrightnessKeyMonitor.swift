import Cocoa
import OSLog

/// Monitors F1/F2 brightness keys via a listen-only CGEventTap at the HID level
/// and reroutes them to external displays while the internal display is off.
///
/// CGEventTap at the HID level receives NX_SYSDEFINED (media key) events.
/// On macOS 15+, this requires Accessibility permission. Compared to IOHIDManager
/// (which needs Input Monitoring), Accessibility is obtainable for self-signed apps.
final class BrightnessKeyMonitor {
    private var eventTap: CFMachPort?
    private var tapRunLoopSource: CFRunLoopSource?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "InternalDisplayOff",
                              category: "BrightnessKeyMonitor")

    /// True while a tap is installed.
    var isInstalled: Bool { eventTap != nil }

    /// Installs the event tap if brightness key rerouting is enabled and
    /// Accessibility access is available.
    ///
    /// - Parameter requestAccess: when true, prompts for Accessibility permission
    ///   if it has not been granted yet (menu-bar-only apps may not show the TCC
    ///   dialog reliably, so callers also retry on later events).
    func install(requestAccess: Bool) {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.rerouteBrightnessKeys), eventTap == nil else { return }

        // IOHIDRequestAccess triggers the Input Monitoring TCC permission prompt.
        // IOHIDManagerOpen alone does NOT show the prompt — the explicit request is required.
        // IOHIDRequestAccess blocks until the user responds. For LSUIElement (menu-bar-only)
        // apps the TCC dialog may not appear, so we call it on a background thread and
        // schedule a re-try that installs the manager once access is granted.
        let trusted: Bool
        if requestAccess {
            // kAXTrustedCheckOptionPrompt is a global-var import that is not
            // concurrency-safe; use the literal TCC option key instead.
            trusted = AXIsProcessTrustedWithOptions(
                ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
            )
        } else {
            trusted = AXIsProcessTrusted()
        }
        guard trusted else {
            logger.warning("Accessibility not granted — brightness key rerouting requires Accessibility permission")
            return
        }

        // NX_SYSDEFINED = 14; matches NSEvent.EventType.systemDefined media-key events.
        let eventMask = CGEventMask(1 << 14)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let userInfo,
                   let tap = Unmanaged<BrightnessKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue().eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }
            guard type.rawValue == 14 else { return Unmanaged.passUnretained(event) }
            let nsEvent = NSEvent(cgEvent: event)
            // NX_SUBTYPE_AUX_CONTROL_BUTTONS = 8 (media key subtype)
            guard nsEvent?.subtype.rawValue == 8,
                  nsEvent?.data2 != 0,
                  UserDefaults.standard.bool(forKey: DefaultsKey.rerouteBrightnessKeys),
                  DisplayManager.shared.isInternalDisplayOff else {
                return Unmanaged.passUnretained(event)
            }

            let keyCode = Int((nsEvent?.data1 ?? 0) >> 16) & 0xFF
            // NX_KEYTYPE_BRIGHTNESS_UP = 2, NX_KEYTYPE_BRIGHTNESS_DOWN = 3
            let increase = keyCode == 2
            let decrease = keyCode == 3
            if increase || decrease {
                DispatchQueue.main.async {
                    BrightnessController.shared.adjustAllExternalBrightness(increase: increase)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            logger.warning("CGEventTap creation failed — brightness key rerouting unavailable")
            return
        }

        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        tapRunLoopSource = src
        logger.info("CGEventTap installed for F1/F2 brightness key monitoring")
    }

    /// Disables and removes the event tap.
    func uninstall() {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source = tapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        tapRunLoopSource = nil
    }
}

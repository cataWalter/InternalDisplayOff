import AppKit
import Carbon

/// User-configurable global hotkey for toggling the built-in display.
///
/// The shortcut is persisted as a virtual key code plus an `NSEvent.ModifierFlags`
/// raw value in UserDefaults, and translated to Carbon modifier masks when
/// registering with `RegisterEventHotKey`. Falls back to ⌃⌘D when unset.
enum HotKeyPreferences {
    /// Notification posted (on the main thread) after the user records a new shortcut,
    /// so the AppDelegate can re-register the Carbon hotkey.
    static let didChangeNotification = Notification.Name("ToggleHotKeyDidChange")

    static let defaultKeyCode = kVK_ANSI_D
    static let defaultModifiers: NSEvent.ModifierFlags = [.command, .control]

    static var keyCode: Int {
        let stored = UserDefaults.standard.object(forKey: DefaultsKey.toggleHotKeyCode) as? Int
        return stored ?? defaultKeyCode
    }

    static var modifiers: NSEvent.ModifierFlags {
        guard let raw = UserDefaults.standard.object(forKey: DefaultsKey.toggleHotKeyModifiers) as? Int else {
            return defaultModifiers
        }
        // ModifierFlags(rawValue:) is non-failable; unknown bits simply decode as-is.
        return NSEvent.ModifierFlags(rawValue: UInt(raw))
    }

    /// At least one modifier is required so the hotkey does not hijack plain keys.
    static func isValid(keyCode: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        return !relevant.intersection(modifiers).isEmpty
    }

    static func save(keyCode: Int, modifiers: NSEvent.ModifierFlags) {
        UserDefaults.standard.set(keyCode, forKey: DefaultsKey.toggleHotKeyCode)
        UserDefaults.standard.set(Int(modifiers.rawValue), forKey: DefaultsKey.toggleHotKeyModifiers)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// Translates Cocoa modifier flags into the Carbon modifier mask used by
    /// `RegisterEventHotKey`. Fn is not representable and is ignored.
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var carbon: UInt32 = 0
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }

    /// Human-readable representation of the current shortcut, e.g. "⌃⌘D".
    static var displayString: String {
        displayString(keyCode: keyCode, modifiers: modifiers)
    }

    static func displayString(keyCode: Int, modifiers: NSEvent.ModifierFlags) -> String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        result += keyName(for: keyCode)
        return result
    }

    /// Maps a virtual key code to its display character for the common keys.
    static func keyName(for keyCode: Int) -> String {
        switch keyCode {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Escape: return "⎋"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        default: return "?"
        }
    }
}
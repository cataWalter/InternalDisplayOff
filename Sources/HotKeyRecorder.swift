import AppKit
import Combine
import Carbon

/// Drives the "press keys…" recorder in the Settings tab.
///
/// While recording, a local key-down monitor captures the next keystroke and its
/// modifier flags, validates the combination (at least one modifier required), and
/// persists it through `HotKeyPreferences` — which posts the change notification so
/// the AppDelegate re-registers the Carbon hotkey.
///
/// Like the rest of the AppKit-facing classes, instances are used from the main
/// thread only; the monitor callback delivers on the main run loop.
final class HotKeyRecorder: ObservableObject {
    @Published private(set) var display: String = HotKeyPreferences.displayString
    @Published private(set) var isRecording = false
    @Published private(set) var validationMessage: String?

    private var monitor: Any?

    func toggleRecording() {
        isRecording ? stop() : start()
    }

    func start() {
        guard monitor == nil else { return }
        isRecording = true
        validationMessage = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            // Always swallow the key while recording so it cannot reach other controls.
            self?.handleKeyDown(event)
            return nil
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        isRecording = false
    }

    private func handleKeyDown(_ event: NSEvent) {
        // Escape cancels without changing the stored shortcut.
        guard Int(event.keyCode) != kVK_Escape else {
            validationMessage = nil
            stop()
            return
        }

        let relevant: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let modifiers = event.modifierFlags.intersection(relevant)
        guard HotKeyPreferences.isValid(keyCode: Int(event.keyCode), modifiers: modifiers) else {
            validationMessage = "Press a key together with ⌘, ⌃, ⌥, or ⇧"
            return
        }

        HotKeyPreferences.save(keyCode: Int(event.keyCode), modifiers: modifiers)
        display = HotKeyPreferences.displayString
        validationMessage = nil
        stop()
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}
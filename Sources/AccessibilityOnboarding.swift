import Cocoa
import SwiftUI

/// One-time onboarding panel shown on first launch when Accessibility
/// permission has not been granted yet. Several features (brightness-key
/// rerouting, auto-quit) require it, so instead of only logging a warning we
/// surface a small window with a deep link straight to the relevant pane in
/// System Settings.
///
/// The panel is gated by `DefaultsKey.permissionPromptShown` so it appears at
/// most once; the in-popover notice bar handles the "grant it later" case.
@MainActor
final class AccessibilityOnboardingWindowController {
    static let settingsDeepLink = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

    private var window: NSWindow?

    /// Shows the onboarding window if the user hasn't seen it yet and
    /// Accessibility is still missing. Call once per launch.
    func showIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: DefaultsKey.permissionPromptShown) else { return }
        UserDefaults.standard.set(true, forKey: DefaultsKey.permissionPromptShown)
        guard !AXIsProcessTrusted() else { return }
        show()
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: AccessibilityOnboardingView())
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable]
        window.title = "InternalDisplayOff"
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func openSettings() {
        if let url = URL(string: settingsDeepLink) {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct AccessibilityOnboardingView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield")
                .font(.system(size: 40))
                .foregroundStyle(.tint)

            Text("Accessibility Permission Needed")
                .font(.headline)

            Text("InternalDisplayOff uses Accessibility access to reroute brightness keys to external displays and to auto-quit windowless apps. Everything else works without it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button("Open System Settings…") {
                AccessibilityOnboardingWindowController.openSettings()
            }
            .keyboardShortcut(.defaultAction)

            Text("After granting access, restart the app to activate the features.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(24)
        .frame(width: 380)
    }
}
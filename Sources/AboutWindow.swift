import Cocoa
import SwiftUI

/// Simple About panel showing the app name, version, and build number read
/// from the bundle. Kept deliberately small — the app has no marketing page.
@MainActor
final class AboutWindowController {
    private var window: NSWindow?

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: AboutView())
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable]
        window.title = "About InternalDisplayOff"
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct AboutView: View {
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    var body: some View {
        VStack(spacing: 10) {
            if let icon = NSImage(named: "AppIcon") ?? NSImage(systemSymbolName: "display", accessibilityDescription: nil) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 72, height: 72)
            }

            Text("InternalDisplayOff")
                .font(.title2.bold())

            Text("Version \(version) (build \(build))")
                .font(.callout)
                .foregroundStyle(.secondary)

            Text("Toggle and manage macOS displays from the menu bar.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(width: 340)
    }
}
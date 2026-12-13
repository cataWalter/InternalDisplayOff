import Cocoa

enum ToastType {
    case success
    case error
    case info
}

// Panels are main-thread UI objects; the singleton reference itself is immutable.
final class ToastManager: @unchecked Sendable {
    static let shared = ToastManager()

    private var panel: NSPanel?
    private var dismissWork: DispatchWorkItem?

    func showToast(message: String, type: ToastType = .success) {
        let show = UserDefaults.standard.object(forKey: DefaultsKey.showStatusNotifications) as? Bool ?? true
        guard show else { return }

        DispatchQueue.main.async { [self] in
            self.displayToast(message: message, type: type)
        }
    }

    // All AppKit panel access below runs on the main queue via showToast's
    // dispatch. It is annotated nonisolated so callers off the main actor
    // (e.g. DisplayManager background callbacks) can invoke it safely.
    nonisolated private func displayToast(message: String, type: ToastType) {
        MainActor.assumeIsolated {
            _displayToastOnMain(message: message, type: type)
        }
    }

    @MainActor
    private func _displayToastOnMain(message: String, type: ToastType) {
        dismissWork?.cancel()
        panel?.orderOut(nil)

        let content = makeContent(message: message, type: type)
        let panel = makePanel()
        panel.contentView = content
        let size = content.fittingSize
        panel.setContentSize(size)
        content.layer?.cornerRadius = size.height / 2

        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main
        let targetOrigin: NSPoint
        if let visibleFrame = screen?.visibleFrame {
            targetOrigin = NSPoint(x: visibleFrame.midX - size.width / 2, y: visibleFrame.minY + 56)
        } else {
            targetOrigin = .zero
        }

        let startOrigin = NSPoint(x: targetOrigin.x, y: targetOrigin.y - 10)
        panel.setFrameOrigin(startOrigin)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(targetOrigin)
        }

        self.panel = panel
        let work = DispatchWorkItem { [weak self] in self?.dismiss(panel) }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    @MainActor
    private func dismiss(_ panel: NSPanel) {
        if self.panel === panel { self.panel = nil }
        let endOrigin = NSPoint(x: panel.frame.origin.x, y: panel.frame.origin.y - 6)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrameOrigin(endOrigin)
        }, completionHandler: {
            // The animation completion handler runs on the main thread but is
            // not statically known to the compiler; hop back to the main actor.
            Task { @MainActor in
                panel.orderOut(nil)
            }
        })
    }

    @MainActor
    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .stationary, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        return panel
    }

    @MainActor
    private func makeContent(message: String, type: ToastType) -> NSView {
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 18
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        let symbol: String
        let tint: NSColor
        switch type {
        case .success:
            symbol = "checkmark.circle.fill"
            tint = .systemGreen
        case .error:
            symbol = "exclamationmark.triangle.fill"
            tint = .systemOrange
        case .info:
            symbol = "info.circle.fill"
            tint = .controlAccentColor
        }

        let iconBadge = NSView()
        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 11
        iconBadge.layer?.backgroundColor = tint.withAlphaComponent(0.18).cgColor
        iconBadge.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        icon.contentTintColor = tint
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(icon)
        NSLayoutConstraint.activate([
            iconBadge.widthAnchor.constraint(equalToConstant: 22),
            iconBadge.heightAnchor.constraint(equalToConstant: 22),
            icon.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor)
        ])

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [iconBadge, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 15)
        stack.translatesAutoresizingMaskIntoConstraints = false

        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor)
        ])
        return background
    }
}

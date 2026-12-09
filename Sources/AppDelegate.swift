import Cocoa
import SwiftUI
import Carbon
import Combine
import OSLog

private var brightnessEventTap: CFMachPort?

class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let displayManager = DisplayManager.shared
    private var cancellables = Set<AnyCancellable>()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "InternalDisplayOff", category: "AppDelegate")

    private var hotKeyRef: EventHotKeyRef?
    private var restartHotKeyRef: EventHotKeyRef?
    private var carbonEventHandlerRef: EventHandlerRef?
    private var eventTap: CFMachPort?
    private var tapRunLoopSource: CFRunLoopSource?
    private var keepAwakeActivity: NSObjectProtocol?
    private var isRestarting = false

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        setupPopover()
        setupDisplayObserver()
        setKeepScreenAwake(UserDefaults.standard.bool(forKey: "KeepScreenAwake"))
        AutoQuitManager.shared.setEnabled(UserDefaults.standard.bool(forKey: "QuitAppsWithoutWindows"))

        setupGlobalHotKey()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.displayManager.restoreSavedLayout()
        }
    }

    private func setupGlobalHotKey() {
        // id=1 → ⌃⌘D (toggle internal display)
        let eventSpec = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))]

        let handler: EventHandlerUPP = { (_, event, _) -> OSStatus in
            var hkID = EventHotKeyID()
            GetEventParameter(event, UInt32(kEventParamDirectObject),
                              UInt32(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            DispatchQueue.main.async {
                if hkID.id == 1 {
                    DisplayManager.shared.toggleInternalDisplay()
                    (NSApp.delegate as? AppDelegate)?.updateStatusIcon()
                } else if hkID.id == 2 {
                    (NSApp.delegate as? AppDelegate)?.restartApplication()
                }
            }
            return noErr
        }

        InstallEventHandler(GetApplicationEventTarget(), handler, 1, eventSpec, nil, &carbonEventHandlerRef)

        let sig = OSType(0x49444f66)  // "IDOf"
        if RegisterEventHotKey(UInt32(2), UInt32(cmdKey | controlKey),
                                EventHotKeyID(signature: sig, id: 1),
                                GetApplicationEventTarget(), 0, &hotKeyRef) == noErr {
            logger.info("Registered hotkey: ⌃⌘D")
        }
        if RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | shiftKey),
                               EventHotKeyID(signature: sig, id: 2),
                               GetApplicationEventTarget(), 0, &restartHotKeyRef) == noErr {
            logger.info("Registered hotkey: ⌘⇧R (restart)")
        }

        setupBrightnessKeyMonitor(requestAccess: false)
    }

    func brightnessKeyReroutingPreferenceDidChange(_ isEnabled: Bool) {
        if isEnabled {
            setupBrightnessKeyMonitor(requestAccess: true)
        } else {
            stopBrightnessKeyMonitor()
        }
    }

    private func setupBrightnessKeyMonitor(requestAccess: Bool) {
        guard UserDefaults.standard.bool(forKey: "RerouteBrightnessKeys"), eventTap == nil else { return }

        // IOHIDManager receives raw Consumer Control HID events directly from the keyboard
        // driver — before the OS routes them to CoreBrightness. This works even when the
        // internal display is off (where CGEventTap and NSEvent monitors don't receive events).
        //
        // kHIDPage_Consumer = 0x0C
        // kHIDUsage_Csmr_BrightnessDecrement = 0x6F  (F1 / 🔅)
        // kHIDUsage_Csmr_BrightnessIncrement = 0x70  (F2 / 🔆)

        // IOHIDRequestAccess triggers the Input Monitoring TCC permission prompt.
        // IOHIDManagerOpen alone does NOT show the prompt — the explicit request is required.
        // IOHIDRequestAccess blocks until the user responds. For LSUIElement (menu-bar-only)
        // apps the TCC dialog may not appear, so we call it on a background thread and
        // schedule a re-try that installs the manager once access is granted.
        // CGEventTap at the HID level receives NX_SYSDEFINED (media key) events.
        // On macOS 15+, this requires Accessibility permission. Compared to IOHIDManager
        // (which needs Input Monitoring), Accessibility is obtainable for self-signed apps.
        let trusted: Bool
        if requestAccess {
            trusted = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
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
        let callback: CGEventTapCallBack = { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = brightnessEventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            guard type.rawValue == 14 else { return Unmanaged.passUnretained(event) }
            let nsEvent = NSEvent(cgEvent: event)
            // NX_SUBTYPE_AUX_CONTROL_BUTTONS = 8 (media key subtype)
            guard nsEvent?.subtype.rawValue == 8,
                  nsEvent?.data2 != 0,
                  UserDefaults.standard.bool(forKey: "RerouteBrightnessKeys"),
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
            userInfo: nil
        ) else {
            logger.warning("CGEventTap creation failed — brightness key rerouting unavailable")
            return
        }

        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        brightnessEventTap = tap
        tapRunLoopSource = src
        logger.info("CGEventTap installed for F1/F2 brightness key monitoring")
    }

    private func stopBrightnessKeyMonitor() {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source = tapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        brightnessEventTap = nil
        tapRunLoopSource = nil
    }

    func setKeepScreenAwake(_ enabled: Bool) {
        if enabled {
            guard keepAwakeActivity == nil else { return }
            keepAwakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: "Keep the display awake while enabled in InternalDisplayOff"
            )
            logger.info("Keep Screen Awake enabled.")
        } else {
            guard let activity = keepAwakeActivity else { return }
            ProcessInfo.processInfo.endActivity(activity)
            keepAwakeActivity = nil
            logger.info("Keep Screen Awake disabled.")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        logger.info("Application terminating: restoring all displays.")
        setKeepScreenAwake(false)
        AutoQuitManager.shared.setEnabled(false)
        displayManager.teardownAllVirtualHiDPIDisplays()
        if !isRestarting {
            displayManager.saveCurrentLayoutForNextLaunch()
            displayManager.forceEnableAll()
        }
        displayManager.cleanup()
        if let ref = hotKeyRef { UnregisterEventHotKey(ref) }
        if let ref = restartHotKeyRef { UnregisterEventHotKey(ref) }
        if let ref = carbonEventHandlerRef { RemoveEventHandler(ref) }
        stopBrightnessKeyMonitor()
    }

    // MARK: - Status Bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            let image = NSImage(systemSymbolName: "display", accessibilityDescription: "Displays")
            image?.isTemplate = true
            button.image = image
            updateStatusIcon()
        }
    }

    // MARK: - Popover

    private func setupPopover() {
        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        // contentViewController is set fresh each time the popover opens —
        // see showPopover(). Keeping a permanent NSHostingController alive
        // in the background keeps @ObservedObject subscriptions and
        // repeatForever animations running even when the popover is closed.
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        // Deallocate the hosting controller regardless of how the popover closed.
        // Without this, transient closes leave the NSHostingController alive indefinitely,
        // keeping @ObservedObject subscriptions active and burning ~9% CPU.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.popover.contentViewController = nil
        }
    }

    private func makePopoverController() -> NSHostingController<PopoverView> {
        let contentView = PopoverView(
            displayManager: displayManager,
            sceneManager: SceneManager.shared
        )
        let hc = NSHostingController(rootView: contentView)
        hc.sizingOptions = .preferredContentSize
        return hc
    }

    // MARK: - Display Observer

    private func setupDisplayObserver() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.displayManager.refreshDisplayInfo()
        }

        // Update status icon whenever display state changes.
        // Use DispatchQueue.main (not RunLoop.main) — RunLoop.main fires on every
        // run loop iteration, which during Core Animation can be 60fps, causing
        // updateStatusIcon() to run at screen refresh rate and burn CPU.
        displayManager.$displays
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)

        displayManager.$isInternalDisplayOff
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)
    }

    // MARK: - Status Icon

    func updateStatusIcon() {
        guard let button = statusItem.button else { return }

        let displays = displayManager.displays
        let onCount = displays.filter(\.isEnabled).count
        let totalCount = displays.count
        let isOff = displayManager.isInternalDisplayOff

        let symbolName = !isOff && totalCount > 1 && onCount == totalCount ? "display.2" : "display"

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Displays")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14.5, weight: .regular)) {
            image.isTemplate = true
            button.image = image
        }

        if onCount == totalCount || totalCount == 0 {
            button.toolTip = "All Displays On (⌃⌘D toggles built-in)"
        } else if isOff {
            button.toolTip = "Internal Display: OFF (⌃⌘D to restore)"
        } else {
            button.toolTip = "\(onCount)/\(totalCount) displays on (⌃⌘D toggles built-in)"
        }
    }

    // MARK: - Actions

    @objc func togglePopover(_ sender: AnyObject?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showStatusMenu()
            return
        }
        if popover.isShown { closePopover() } else { showPopover() }
    }

    private func showStatusMenu() {
        guard let button = statusItem.button else { return }

        let menu = NSMenu()
        let controlsItem = NSMenuItem(title: "Open Display Controls", action: #selector(openPopoverFromMenu), keyEquivalent: "")
        controlsItem.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
        menu.addItem(controlsItem)

        let toggleDisplayItem = NSMenuItem(title: "Toggle Built-in Display", action: #selector(toggleInternalDisplayFromMenu), keyEquivalent: "d")
        toggleDisplayItem.keyEquivalentModifierMask = [.command, .control]
        toggleDisplayItem.image = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil)
        menu.addItem(toggleDisplayItem)

        let enableDisplaysItem = NSMenuItem(title: "Enable All Displays", action: #selector(enableAllDisplaysFromMenu), keyEquivalent: "")
        enableDisplaysItem.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)
        menu.addItem(enableDisplaysItem)

        let restartItem = NSMenuItem(title: "Restart App", action: #selector(restartFromMenu), keyEquivalent: "r")
        restartItem.keyEquivalentModifierMask = [.command, .shift]
        restartItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        menu.addItem(restartItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit InternalDisplayOff", action: #selector(quitFromMenu), keyEquivalent: "q")
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quitItem)

        for item in menu.items {
            item.target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
    }

    @objc private func openPopoverFromMenu() {
        showPopover()
    }

    @objc private func toggleInternalDisplayFromMenu() {
        displayManager.toggleInternalDisplay()
    }

    @objc private func enableAllDisplaysFromMenu() {
        displayManager.enableAll()
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    @objc private func restartFromMenu() {
        restartApplication()
    }

    func restartApplication() {
        guard !isRestarting else { return }
        isRestarting = true
        closePopover()
        displayManager.saveCurrentLayoutForNextLaunch()
        displayManager.forceEnableAll()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] application, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard application != nil else {
                    self.isRestarting = false
                    if let error {
                        self.logger.error("Could not restart app: \(error.localizedDescription, privacy: .public)")
                    }
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        displayManager.refreshDisplayInfo()
        LaunchManager.shared.refreshStatus()
        setupBrightnessKeyMonitor(requestAccess: false)
        // Fresh controller every open — stops background @ObservedObject
        // subscriptions and Core Animation loops from the previous session.
        popover.contentViewController = makePopoverController()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.popover.isShown else { return }
            self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func closePopover() {
        popover.performClose(nil)
        // NSPopoverDelegate.popoverDidClose handles the contentViewController cleanup.
    }

}

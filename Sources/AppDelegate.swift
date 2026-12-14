import Cocoa
import SwiftUI
import Carbon
import Combine
import OSLog

// NSApplicationDelegate/AppKit code is main-actor confined; the annotation makes
// that explicit and removes strict-concurrency warnings around menu/popover setup.
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let displayManager = DisplayManager.shared
    private var cancellables = Set<AnyCancellable>()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "InternalDisplayOff", category: "AppDelegate")

    private var hotKeyRef: EventHotKeyRef?
    private var restartHotKeyRef: EventHotKeyRef?
    private var carbonEventHandlerRef: EventHandlerRef?
    private let brightnessKeyMonitor = BrightnessKeyMonitor()
    private let onboardingWindow = AccessibilityOnboardingWindowController()
    private let aboutWindow = AboutWindowController()
    private var keepAwakeActivity: NSObjectProtocol?
    private var isRestarting = false

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        setupPopover()
        setupDisplayObserver()
        setKeepScreenAwake(UserDefaults.standard.bool(forKey: DefaultsKey.keepScreenAwake))
        AutoQuitManager.shared.setEnabled(UserDefaults.standard.bool(forKey: DefaultsKey.quitAppsWithoutWindows))

        setupGlobalHotKey()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(toggleHotKeyDidChange),
            name: HotKeyPreferences.didChangeNotification,
            object: nil
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.displayManager.restoreSavedLayout()
        }
        // Reconcile the persisted internal-off flag with live display state in case a
        // previous session ended mid-toggle (crash, force-quit).
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            self?.displayManager.reconcileStaleDisplayState()
        }
        // One-time onboarding for the Accessibility permission (shown at most once).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.onboardingWindow.showIfNeeded()
        }
    }

    @objc private func toggleHotKeyDidChange() {
        // The user recorded a new shortcut in the popover; swap the Carbon registration.
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        registerToggleHotKey()
        updateStatusIcon()
    }

    private func setupGlobalHotKey() {
        // id=1 → toggle internal display (user-configurable, default ⌃⌘D)
        // id=2 → restart the app (fixed ⌘⇧R)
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

        registerToggleHotKey()
        registerRestartHotKey()

        brightnessKeyMonitor.install(requestAccess: false)
    }

    private func registerToggleHotKey() {
        let sig = OSType(0x49444f66)  // "IDOf"
        let keyCode = UInt32(HotKeyPreferences.keyCode)
        let carbonMods = HotKeyPreferences.carbonModifiers(from: HotKeyPreferences.modifiers)
        if RegisterEventHotKey(keyCode, carbonMods,
                                EventHotKeyID(signature: sig, id: 1),
                                GetApplicationEventTarget(), 0, &hotKeyRef) == noErr {
            logger.info("Registered toggle hotkey: \(HotKeyPreferences.displayString, privacy: .public)")
        } else {
            logger.error("Failed to register toggle hotkey \(HotKeyPreferences.displayString, privacy: .public) (already in use?)")
        }
    }

    private func registerRestartHotKey() {
        let sig = OSType(0x49444f66)  // "IDOf"
        if RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | shiftKey),
                               EventHotKeyID(signature: sig, id: 2),
                               GetApplicationEventTarget(), 0, &restartHotKeyRef) == noErr {
            logger.info("Registered hotkey: ⌘⇧R (restart)")
        }
    }

    func brightnessKeyReroutingPreferenceDidChange(_ isEnabled: Bool) {
        if isEnabled {
            brightnessKeyMonitor.install(requestAccess: true)
        } else {
            brightnessKeyMonitor.uninstall()
        }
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
        brightnessKeyMonitor.uninstall()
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

        let hotKey = HotKeyPreferences.displayString
        if onCount == totalCount || totalCount == 0 {
            button.toolTip = "All Displays On (\(hotKey) toggles built-in)"
        } else if isOff {
            button.toolTip = "Internal Display: OFF (\(hotKey) to restore)"
        } else {
            button.toolTip = "\(onCount)/\(totalCount) displays on (\(hotKey) toggles built-in)"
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
        let aboutItem = NSMenuItem(title: "About InternalDisplayOff", action: #selector(showAboutFromMenu), keyEquivalent: "")
        aboutItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        menu.addItem(aboutItem)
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

    @objc private func showAboutFromMenu() {
        aboutWindow.show()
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
            DispatchQueue.main.async { [weak self] in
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
        brightnessKeyMonitor.install(requestAccess: false)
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

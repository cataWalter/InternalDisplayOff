import Foundation
import CoreGraphics
import AppKit
import OSLog

// MARK: - DisplayManager

// DisplayManager is thread-confined by convention: published state and hardware
// mutations happen on the main thread or inside stateLock-guarded sections.
// Marked @unchecked Sendable so the `shared` singleton can be referenced from
// C callbacks and background queues under -strict-concurrency=complete.
final class DisplayManager: ObservableObject, @unchecked Sendable {
    static let shared = DisplayManager()

    @Published var isInternalDisplayOff = UserDefaults.standard.bool(forKey: DefaultsKey.isInternalDisplayOff) {
        didSet {
            UserDefaults.standard.set(isInternalDisplayOff, forKey: DefaultsKey.isInternalDisplayOff)
            updateFallbackTimer()
        }
    }
    @Published var autoMode = UserDefaults.standard.bool(forKey: DefaultsKey.autoMode) {
        didSet { UserDefaults.standard.set(autoMode, forKey: DefaultsKey.autoMode) }
    }
    @Published var displays: [DisplayState] = []
    @Published var externalDisplayCount = 0
    @Published var lastError: String? = nil
    @Published private(set) var displayTransitionTargets: [CGDirectDisplayID: Bool] = [:]
    static let internalRestoreFailedMessage = "Could not turn the built-in display back on."

    // Vendor/model IDs used to detect SkyLight's headless placeholder display.
    // Internal so tests can verify placeholder detection without real hardware.
    static let unknownDisplayVendorID: UInt32 = 0x756e6b6e    // 'unkn' (kDisplayVendorIDUnknown)
    static let virtualDisplayModelID: UInt32 = 0x76697274     // 'virt'
    static let internalVirtualHiDPIVendorID: UInt32 = 0x4944  // "ID" (this app's virtual HiDPI display)

    var hasDisplayTransition: Bool { !displayTransitionTargets.isEmpty }

    func displayTransitionTarget(for displayID: CGDirectDisplayID) -> Bool? {
        displayTransitionTargets[displayID]
    }

    func isDisplayTransitioning(_ displayID: CGDirectDisplayID) -> Bool {
        displayTransitionTargets[displayID] != nil
    }

    private func beginDisplayTransitions(_ changes: [(CGDirectDisplayID, Bool)]) {
        var targets = displayTransitionTargets
        for (displayID, enabled) in changes {
            targets[displayID] = enabled
        }
        displayTransitionTargets = targets
    }

    private func finishDisplayTransitions(_ displayIDs: some Sequence<CGDirectDisplayID>) {
        var targets = displayTransitionTargets
        for displayID in displayIDs {
            targets.removeValue(forKey: displayID)
        }
        displayTransitionTargets = targets
    }

    private let stateLock = NSLock()
    private var cachedInternalDisplayID: CGDirectDisplayID?
    private var disabledDisplayCache: [CGDirectDisplayID: DisplayState] = [:]
    private var pendingDisabledIDs: Set<CGDirectDisplayID> = []
    private var lastKnownFrames: [CGDirectDisplayID: CGRect] = [:]
    private var fallbackTimer: DispatchSourceTimer?
    // Tracks external count as of the last hardware-change event (not polluted by
    // intermediate refreshes from didChangeScreenParametersNotification).
    private var lastHardwareExternalCount = 0
    // Saved before sleep so we can re-apply the setting after wake.
    // Sleep/wake snapshot bookkeeping lives in its own coordinator.
    private let sleepWake = SleepWakeCoordinator()
    // All UserDefaults / disk persistence goes through the store.
    private let stateStore = DisplayStateStore()
    private var internalRestoreRetryWork: DispatchWorkItem?
    private var internalRestoreAttempts = 0
    private var internalRestoreGaveUp = false
    private var internalRestoreInFlight = false
    private static let internalRestoreQueue = DispatchQueue(label: "InternalDisplayOff.internalRestore")
    private var virtualHiDPISessions: [CGDirectDisplayID: VirtualHiDPISession] = [:]
    private var physicalDisplayModeCache: [CGDirectDisplayID: CachedPhysicalDisplayInfo] = [:]

    // SkyLight creates an 'unkn'/'virt' placeholder whenever zero physical displays remain,
    // keeping CGGetActiveDisplayList non-empty even when every real monitor is off or unplugged.
    // (Vendor/model ID constants are declared above so tests can reference them.)
    private static let emergencyRestoreSettleDelay: TimeInterval = 0.5

    private var knownExternalDisplayIDs = Set<CGDirectDisplayID>()

    func saveCurrentLayoutForNextLaunch() {
        let state = Dictionary(uniqueKeysWithValues: displays.map {
            (String($0.id), $0.isEnabled)
        })
        // Never persist a layout with no enabled display; it would blank the screen on relaunch.
        guard state.values.contains(true) else { return }
        stateStore.saveLayout(state)
        logger.info("Saved display layout for next launch.")
    }

    func restoreSavedLayout() {
        guard let state = stateStore.savedLayout(), !state.isEmpty else { return }

        refreshDisplayInfo { [weak self] in
            guard let self else { return }
            let availableIDs = Set(self.displays.map { String($0.id) })
            var connectedState: [String: Bool] = [:]
            for (id, isEnabled) in state where availableIDs.contains(id) {
                connectedState[id] = isEnabled
            }
            guard self.displays.contains(where: {
                guard let target = connectedState[String($0.id)] else { return false }
                return target != $0.isEnabled
            }) else { return }

            // Skip layouts that would leave no enabled display.
            let resultingEnabled = self.displays.contains {
                connectedState[String($0.id)] ?? $0.isEnabled
            }
            guard resultingEnabled else {
                logger.info("Skipping saved layout: it would leave no enabled display.")
                return
            }

            logger.info("Restoring the previous display layout.")
            self.applySceneState(connectedState, sceneName: "Previous Layout")
        }
    }

    private func persistDisabledExternalIDs() {
        let ids = disabledDisplayCache.values
            .filter { !$0.isBuiltin }
            .map { Int($0.id) }
        stateStore.persistDisabledExternalIDs(ids)
    }

    private func restorePersistedExternalDisplays() {
        let ids = stateStore.disabledExternalIDs()
        guard !ids.isEmpty else { return }

        logger.info("Restoring \(ids.count) persisted disabled external display(s) from previous session.")
        let failed = enableDisplaysIndividually(ids.map { CGDirectDisplayID(truncatingIfNeeded: $0) })
        storeRemainingExternalIDs(failed)
    }

    // Enables each display in its own transaction so one failure cannot block the others.
    private func enableDisplaysIndividually(_ ids: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        var failed: [CGDirectDisplayID] = []
        for id in ids {
            if activeDisplayIDs()?.contains(id) == true { continue }
            if configureDisplays([(id, true)]) != .success { failed.append(id) }
        }
        return failed
    }

    private func storeRemainingExternalIDs(_ ids: [CGDirectDisplayID]) {
        stateStore.storeRemainingDisabledIDs(ids)
    }

    private init() {
        if let id = stateStore.loadInternalDisplayID() {
            cachedInternalDisplayID = id
        } else if let backup = UserDefaults.standard.object(forKey: DefaultsKey.backupInternalDisplayID) as? Int {
            cachedInternalDisplayID = CGDirectDisplayID(backup)
        }

        // Migration: if internal was previously disabled, pre-populate cache so it
        // appears in the displays array with isEnabled=false on first refresh.
        if isInternalDisplayOff, let id = cachedInternalDisplayID {
            disabledDisplayCache[id] = DisplayState(
                id: id, name: "Built-in Display", isBuiltin: true,
                physicalSizeInches: 0, resolution: .zero, frame: .zero, isEnabled: false
            )
        }

        // Recover any external displays that were left disabled by a previous session
        // (crash, force-quit, etc.). SLSConfigureDisplayEnabled(0) fully removes the
        // display from the system; persisting the ID is the only way to restore it.
        restorePersistedExternalDisplays()

        refreshDisplayInfo()
        setupObservers()
        updateFallbackTimer()
    }

    // Only the built-in-off state can leave no display, so the timer runs only then (and not while asleep).
    private func updateFallbackTimer() {
        let shouldRun = isInternalDisplayOff && !isSleeping
        guard shouldRun else {
            fallbackTimer?.cancel()
            fallbackTimer = nil
            return
        }
        guard fallbackTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 10.0, repeating: 10.0, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in self?.performEmergencyCheck() }
        timer.resume()
        fallbackTimer = timer
    }

    private var isSleeping: Bool {
        sleepWake.isAsleep
    }

    private var isAsleepOrWaking: Bool {
        sleepWake.isAsleep || sleepWake.isWakeRestorePendingFlag
    }

    private func setupObservers() {
        // Save state before sleep; macOS re-enables all displays on wake, which
        // causes refreshDisplayInfo() to clear isInternalDisplayOff. We use the
        // saved flag to re-apply the user's setting after the wake settles.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.captureDisplayStateBeforeSleep()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.captureDisplayStateBeforeSleep()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleWakeFromSleep()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleWakeFromSleep()
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallBack, userInfo)
    }

    private func captureDisplayStateBeforeSleep() {
        let snapshot = sleepWake.captureBeforeSleep(
            internalDisplayOff: isInternalDisplayOff,
            disabledExternalStates: disabledDisplayCache.filter { !$0.value.isBuiltin }
        )

        // Cancel any pending restore triggered during WindowServer's Will Sleep -> Did Sleep display teardown.
        internalRestoreRetryWork?.cancel()
        internalRestoreRetryWork = nil
        updateFallbackTimer()

        if snapshot.firstCapture {
            logger.info("Saved display state before sleep: internalOff=\(snapshot.internalOff), disabledExternalCount=\(snapshot.externalCount)")
        }
    }

    private func handleWakeFromSleep() {
        guard let wake = sleepWake.beginWakeRestore() else { return }
        let shouldDisableInternal = wake.shouldDisableInternal
        let externalIDsToRestore = wake.externalIDsToRestore

        internalRestoreGaveUp = false
        updateFallbackTimer()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            self.waitForDisplaysAfterWake(deadline: .now() + 4.0) {
                self.refreshDisplayInfo {
                    let disabledAfterWake = self.restoreDisabledExternalDisplaysAfterWake(externalIDsToRestore)
                    self.scheduleSavedHiDPIReapply(after: 1.0)
                    self.endWakeRestore()

                    if shouldDisableInternal && !self.isInternalDisplayOff {
                        let activeExternalIDs = Set(self.displays.filter { !$0.isBuiltin && $0.isEnabled }.map(\.id))
                        if !activeExternalIDs.subtracting(disabledAfterWake).isEmpty {
                            logger.info("Wake from sleep: re-applying internal display off setting.")
                            self.disableInternalDisplay()
                            return
                        }
                        logger.warning("Wake from sleep: keeping internal display on because no external display would remain active.")
                    }

                    // If external monitors were unplugged while asleep, restore the built-in display now.
                    self.scheduleInternalRestoreIfNeeded(resetGaveUp: true, delay: 0)
                }
            }
        }
    }

    // Called from the reconfiguration callback thread. macOS re-enables every display on wake,
    // so re-disable the ones that were off before sleep as soon as they reappear.
    func disableReturningDisplayIfNeeded(_ displayID: CGDirectDisplayID) {
        guard !isHeadlessPlaceholderDisplay(displayID) else { return }
        let externalState = sleepWake.externalStateBeforeSleep(for: displayID)
        let isInternalToKeepOff = sleepWake.internalWasOffBeforeSleep && CGDisplayIsBuiltin(displayID) != 0
        guard externalState != nil || isInternalToKeepOff else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let externalState {
                guard let activeIDs = self.activeDisplayIDs(),
                      activeIDs.contains(where: { $0 != displayID }) else { return }
                self.disabledDisplayCache[displayID] = externalState
                if self.configureDisplays([(displayID, false)]) != .success {
                    self.disabledDisplayCache.removeValue(forKey: displayID)
                }
                self.persistDisabledExternalIDs()
            } else if self.hasActiveExternalDisplay() {
                self.disableInternalDisplay()
            }
        }
    }

    private func endWakeRestore() {
        sleepWake.endWakeRestore()
    }

    func isVirtualHiDPIDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return virtualHiDPISessions.values.contains { $0.virtualDisplayID == displayID }
    }

    private func physicalDisplayID(forVirtualDisplay displayID: CGDirectDisplayID) -> CGDirectDisplayID? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return virtualHiDPISessions.values.first { $0.virtualDisplayID == displayID }?.physicalDisplayID
    }

    private func virtualHiDPISession(forPhysicalDisplay displayID: CGDirectDisplayID) -> VirtualHiDPISession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return virtualHiDPISessions[displayID]
    }

    func handlePhysicalDisplayRemoved(_ displayID: CGDirectDisplayID) {
        let hadSession = virtualHiDPISession(forPhysicalDisplay: displayID) != nil
        DispatchQueue.main.async { [weak self] in
            self?.physicalDisplayModeCache.removeValue(forKey: displayID)
            if hadSession {
                _ = self?.teardownVirtualHiDPI(for: displayID, restoreNativeMode: false)
            }
        }
    }

    /// Proactive CGError 1014 mitigation, called from the reconfiguration callback thread
    /// when a physical display is removed. If the removed display was the last external one
    /// and the built-in display is off, start restoring immediately instead of waiting for
    /// the emergency fallback timer — the display state is still settling (the 1014 window).
    /// Called off the main thread; hops to main for all state reads.
    func handlePotentialLastExternalRemoval(_ removedDisplayID: CGDirectDisplayID) {
        guard CGDisplayIsBuiltin(removedDisplayID) == 0 else { return }
        guard isInternalDisplayOff else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isAsleepOrWaking else { return }
            // Skip when another external display remains active — the user still has a screen.
            if let active = self.activeDisplayIDs(),
               active.contains(where: { CGDisplayIsBuiltin($0) == 0 }) {
                return
            }
            self.scheduleInternalRestoreIfNeeded(
                resetGaveUp: true,
                delay: 0,
                rescheduleExisting: true
            )
        }
    }

    /// Reconciles the persisted internal-off flag with live display state shortly after launch.
    /// If a previous session ended mid-toggle (crash, force-quit), the flag can claim the
    /// built-in display is off while it is actually active, or claim off while no external
    /// display exists to justify it. Both cases are corrected here instead of trusting the flag.
    func reconcileStaleDisplayState() {
        guard !isAsleepOrWaking, isInternalDisplayOff else { return }

        if liveBuiltInDisplayID() != nil {
            // The built-in display is actually active — the flag is stale.
            logger.warning("Reconciling stale state: built-in display is active but the saved flag says off.")
            if let id = getInternalDisplayID() {
                disabledDisplayCache.removeValue(forKey: id)
            }
            isInternalDisplayOff = false
            lastError = nil
            persistDisabledExternalIDs()
            refreshDisplayInfo()
            return
        }

        if !hasActiveExternalDisplay() {
            // Nothing is active and the built-in is off — reuse the restore chain.
            logger.warning("Reconciling stale state: no active displays; restoring built-in display.")
            scheduleInternalRestoreIfNeeded(
                resetGaveUp: true,
                delay: 0,
                rescheduleExisting: true
            )
        }
    }

    static func isHeadlessPlaceholderDisplay(
        isBuiltin: Bool,
        vendorID: UInt32,
        modelID: UInt32,
        hasTrackedVirtualSession: Bool,
        isVirtualDevice: Bool,
        isAirPlay: Bool
    ) -> Bool {
        guard !isBuiltin else { return false }
        if vendorID == unknownDisplayVendorID && modelID == virtualDisplayModelID {
            return true
        }
        if vendorID == internalVirtualHiDPIVendorID && !hasTrackedVirtualSession {
            return true
        }
        if vendorID == unknownDisplayVendorID && isVirtualDevice && !isAirPlay {
            return true
        }
        return false
    }

    private func isHeadlessPlaceholderDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        let isBuiltin = CGDisplayIsBuiltin(displayID) != 0
        guard !isBuiltin else { return false }
        let vendorID = CGDisplayVendorNumber(displayID)
        let modelID = CGDisplayModelNumber(displayID)
        let hasSession = physicalDisplayID(forVirtualDisplay: displayID) != nil
        if Self.isHeadlessPlaceholderDisplay(
            isBuiltin: false,
            vendorID: vendorID,
            modelID: modelID,
            hasTrackedVirtualSession: hasSession,
            isVirtualDevice: false,
            isAirPlay: false
        ) {
            return true
        }
        guard vendorID == Self.unknownDisplayVendorID,
              let info = PrivateAPI.displayInfoDictionary(for: displayID) else {
            return false
        }
        let isVirtual = (info["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue == true
        let isAirPlay = (info["kCGDisplayIsAirPlay"] as? NSNumber)?.boolValue == true
        return Self.isHeadlessPlaceholderDisplay(
            isBuiltin: false,
            vendorID: vendorID,
            modelID: modelID,
            hasTrackedVirtualSession: hasSession,
            isVirtualDevice: isVirtual,
            isAirPlay: isAirPlay
        )
    }

    private func activeDisplayIDs() -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success else { return nil }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return nil }

        var resolved: [CGDirectDisplayID] = []
        var seen = Set<CGDirectDisplayID>()
        for id in ids.prefix(Int(count)) {
            if let physicalID = physicalDisplayID(forVirtualDisplay: id) {
                guard CGDisplayIsOnline(physicalID) != 0,
                      CGDisplayIsAsleep(physicalID) == 0,
                      !disabledDisplayCache.keys.contains(physicalID) else { continue }
                if seen.insert(physicalID).inserted {
                    resolved.append(physicalID)
                }
            } else {
                guard !isHeadlessPlaceholderDisplay(id),
                      CGDisplayIsAsleep(id) == 0 else { continue }
                if seen.insert(id).inserted {
                    resolved.append(id)
                }
            }
        }
        return resolved
    }

    private func liveBuiltInDisplayID() -> CGDirectDisplayID? {
        activeDisplayIDs()?.first(where: { CGDisplayIsBuiltin($0) != 0 })
    }

    private func hasActiveExternalDisplay() -> Bool {
        activeDisplayIDs()?.contains(where: { CGDisplayIsBuiltin($0) == 0 }) ?? false
    }

    // Polls until macOS has re-added the built-in and an external display, or the deadline passes.
    // body is only ever invoked from main-queue dispatches, so it is safe to send across queues.
    private func waitForDisplaysAfterWake(deadline: DispatchTime, then body: @escaping @Sendable () -> Void) {
        guard !displaysReadyAfterWake(), DispatchTime.now() < deadline else {
            body()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.waitForDisplaysAfterWake(deadline: deadline, then: body)
        }
    }

    private func displaysReadyAfterWake() -> Bool {
        guard let active = activeDisplayIDs() else { return false }
        let builtinActive = active.contains { CGDisplayIsBuiltin($0) != 0 }
        let externalActive = active.contains { CGDisplayIsBuiltin($0) == 0 }
        return builtinActive && externalActive
    }

    /// Pure decision for restoreDisabledExternalDisplaysAfterWake: which of the displays
    /// disabled before sleep should be re-disabled now. Never returns a set that would
    /// blank every display: when no other display would stay on, everything is kept enabled.
    /// Kept free of side effects so it can be unit tested.
    static func planWakeRestore(
        rememberedIDs: Set<CGDirectDisplayID>,
        displays: [(id: CGDirectDisplayID, isBuiltin: Bool, enabled: Bool)]
    ) -> (toDisable: Set<CGDirectDisplayID>, keptEnabledDueToNoOtherDisplay: Bool) {
        guard !rememberedIDs.isEmpty else { return ([], false) }
        let candidates = Set(
            displays
                .filter { rememberedIDs.contains($0.id) && !$0.isBuiltin && $0.enabled }
                .map(\.id)
        )
        guard !candidates.isEmpty else { return ([], false) }

        let hasRemainingEnabledDisplay = displays.contains {
            $0.enabled && !candidates.contains($0.id)
        }
        guard hasRemainingEnabledDisplay else {
            return ([], true)
        }
        return (candidates, false)
    }

    private func restoreDisabledExternalDisplaysAfterWake(
        _ externalIDs: Set<CGDirectDisplayID>
    ) -> Set<CGDirectDisplayID> {
        let plan = Self.planWakeRestore(
            rememberedIDs: externalIDs,
            displays: displays.map { (id: $0.id, isBuiltin: $0.isBuiltin, enabled: $0.isEnabled) }
        )
        if plan.keptEnabledDueToNoOtherDisplay {
            logger.warning("Wake from sleep: keeping external display(s) enabled because no other display is active.")
            return []
        }
        guard !plan.toDisable.isEmpty else { return [] }

        let displaysToDisable = displays.filter {
            plan.toDisable.contains($0.id) && !$0.isBuiltin && $0.isEnabled
        }

        for display in displaysToDisable {
            disabledDisplayCache[display.id] = display
        }

        let result = configureDisplays(displaysToDisable.map { ($0.id, false) })
        guard result == .success else {
            for display in displaysToDisable {
                disabledDisplayCache.removeValue(forKey: display.id)
            }
            persistDisabledExternalIDs()
            lastError = "Failed to restore disabled displays after wake (Error: \(result.rawValue))"
            logger.error("Failed to restore external display states after wake: \(result.rawValue)")
            return []
        }

        persistDisabledExternalIDs()
        logger.info("Wake from sleep: re-disabled \(displaysToDisable.count) external display(s).")
        return Set(displaysToDisable.map(\.id))
    }

    func cleanup() {
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallBack, userInfo)
    }

    func handleHardwareDisplayChange() {
        logger.info("Hardware display reconfiguration detected.")
        let snapshot = lastHardwareExternalCount
        refreshDisplayInfo {
            defer { self.lastHardwareExternalCount = self.externalDisplayCount }
            guard self.autoMode && !self.isInternalDisplayOff
                  && self.externalDisplayCount > 0 && snapshot == 0 else { return }

            // Delay so macOS fully settles the external monitor before we disable the
            // internal display. Without this, NSScreen.screens is still in flux:
            // disabledDisplayCache gets a zero-frame fallback entry and a second
            // reconfiguration event can evict it, leaving the display untracked.
            logger.info("Auto mode: external connected, scheduling internal disable in 2s.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                // Re-check — user may have manually re-enabled or disconnected by now
                guard self.autoMode && !self.isInternalDisplayOff
                      && self.externalDisplayCount > 0 else {
                    logger.info("Auto mode: conditions changed, skipping disable.")
                    return
                }
                logger.info("Auto mode: disabling internal display.")
                self.disableInternalDisplay()
            }
        }
    }

    // MARK: - Helpers

    private func sizeInInches(_ displayID: CGDirectDisplayID) -> Double {
        let size = CGDisplayScreenSize(displayID)
        guard size.width > 0, size.height > 0 else { return 0 }
        return sqrt(size.width * size.width + size.height * size.height) / 25.4
    }

    private var virtualSessionCounter: UInt32 = 1

    private static var supportsVirtualHiDPI: Bool {
        NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
    }

    private func cachedOrLivePhysicalInfo(for displayID: CGDirectDisplayID) -> CachedPhysicalDisplayInfo? {
        let isMirroredToVirtual = virtualHiDPISession(forPhysicalDisplay: displayID) != nil
        if !isMirroredToVirtual {
            let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            if let rawModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] {
                let usable = rawModes.filter { $0.isUsableForDesktopGUI() && $0.width > 0 && $0.height > 0 }
                let oneX = usable.filter { $0.pixelWidth == $0.width && $0.pixelHeight == $0.height }
                let bestNative = oneX.max(by: {
                    if $0.pixelWidth != $1.pixelWidth { return $0.pixelWidth < $1.pixelWidth }
                    if $0.pixelHeight != $1.pixelHeight { return $0.pixelHeight < $1.pixelHeight }
                    return $0.refreshRate < $1.refreshRate
                }) ?? usable.max(by: {
                    if $0.pixelWidth != $1.pixelWidth { return $0.pixelWidth < $1.pixelWidth }
                    return $0.pixelHeight < $1.pixelHeight
                })
                if let bestNative {
                    let info = CachedPhysicalDisplayInfo(
                        nativeWidth: bestNative.pixelWidth,
                        nativeHeight: bestNative.pixelHeight,
                        nativeRefreshRate: bestNative.refreshRate > 0 ? bestNative.refreshRate : 60.0,
                        usableModes: usable
                    )
                    physicalDisplayModeCache[displayID] = info
                    return info
                }
            }
        }
        return physicalDisplayModeCache[displayID]
    }

    func availableDisplayModes(for displayID: CGDirectDisplayID) -> GroupedDisplayModes {
        guard CGDisplayIsBuiltin(displayID) == 0,
              CGDisplayIsOnline(displayID) != 0,
              let info = cachedOrLivePhysicalInfo(for: displayID) else {
            return GroupedDisplayModes(hiDPI: [], standard: [], zoomed: [])
        }

        let vendorID = CGDisplayVendorNumber(displayID)
        let productID = CGDisplayModelNumber(displayID)
        let activeVirtual = virtualHiDPISession(forPhysicalDisplay: displayID)
        let isVirtualMirrorActive = activeVirtual.map {
            CGDisplayMirrorsDisplay(displayID) == $0.virtualDisplayID
        } ?? false
        let currentMode = CGDisplayCopyDisplayMode(displayID)

        func matchesCurrent(_ pointW: Int, _ pointH: Int, _ pixelW: Int, _ pixelH: Int, _ hz: Double, isVirtual: Bool) -> Bool {
            if isVirtualMirrorActive, let activeVirtual {
                return isVirtual
                    && activeVirtual.pointWidth == pointW
                    && activeVirtual.pointHeight == pointH
                    && abs(activeVirtual.refreshRate - hz) < 0.01
            }
            guard !isVirtual, let currentMode else { return false }
            return currentMode.width == pointW
                && currentMode.height == pointH
                && currentMode.pixelWidth == pixelW
                && currentMode.pixelHeight == pixelH
                && (hz <= 0 || currentMode.refreshRate <= 0 || abs(currentMode.refreshRate - hz) < 0.01)
        }

        var rawHiDPI: [DisplayResolutionMode] = []
        var rawStandard: [DisplayResolutionMode] = []

        for mode in info.usableModes {
            let pointW = mode.width
            let pointH = mode.height
            let pixelW = mode.pixelWidth
            let pixelH = mode.pixelHeight
            let refresh = mode.refreshRate
            let ioModeID = mode.ioDisplayModeID

            if pixelW == pointW * 2 && pixelH == pointH * 2 {
                rawHiDPI.append(DisplayResolutionMode(
                    displayID: displayID,
                    vendorID: vendorID,
                    productID: productID,
                    pointWidth: pointW,
                    pointHeight: pointH,
                    pixelWidth: pixelW,
                    pixelHeight: pixelH,
                    refreshRate: refresh,
                    ioModeID: ioModeID,
                    kind: .nativeHiDPI,
                    isCurrent: matchesCurrent(pointW, pointH, pixelW, pixelH, refresh, isVirtual: false),
                    mode: mode
                ))
            } else if pixelW == pointW && pixelH == pointH {
                rawStandard.append(DisplayResolutionMode(
                    displayID: displayID,
                    vendorID: vendorID,
                    productID: productID,
                    pointWidth: pointW,
                    pointHeight: pointH,
                    pixelWidth: pixelW,
                    pixelHeight: pixelH,
                    refreshRate: refresh,
                    ioModeID: ioModeID,
                    kind: .standard,
                    isCurrent: matchesCurrent(pointW, pointH, pixelW, pixelH, refresh, isVirtual: false),
                    mode: mode
                ))
            }
        }

        // If macOS omits scaled HiDPI modes, synthesize 2x modes at the monitor's native
        // aspect ratio. Keep these available even when their backing pixels exceed panel size.
        let maxNativeHiDPIWidth = rawHiDPI.map(\.pointWidth).max() ?? 0
        if Self.supportsVirtualHiDPI,
           info.nativeWidth > 0,
           info.nativeHeight > 0,
           maxNativeHiDPIWidth < 2560,
           maxNativeHiDPIWidth <= info.nativeWidth / 2 {
            let nativeAspect = Double(info.nativeWidth) / Double(info.nativeHeight)
            let nativeRefresh = info.nativeRefreshRate
            var candidatePoints: [(Int, Int)] = []
            var seenPointPairs = Set<String>()

            func addCandidate(_ w: Int, _ h: Int) {
                guard w > maxNativeHiDPIWidth, w <= info.nativeWidth, h > 0, h <= info.nativeHeight else { return }
                let key = "\(w)x\(h)"
                if seenPointPairs.insert(key).inserted {
                    candidatePoints.append((w, h))
                }
            }

            // Include the monitor's own aspect-matched 1x resolutions as HiDPI targets
            for m in rawStandard where m.pointWidth > maxNativeHiDPIWidth && m.pointWidth <= info.nativeWidth {
                let aspect = Double(m.pointWidth) / Double(m.pointHeight)
                if abs(aspect - nativeAspect) / nativeAspect <= 0.02 {
                    addCandidate(m.pointWidth, m.pointHeight)
                }
            }

            // Also include common scaled Retina widths that match the panel aspect ratio cleanly
            let standardWidths = [3840, 3440, 3008, 2560, 2304, 2048, 1920, 1680, 1600, 1440, 1344, 1280]
            for w in standardWidths where w > maxNativeHiDPIWidth && w <= info.nativeWidth {
                let exactNumerator = w * info.nativeHeight
                let h: Int
                if exactNumerator % info.nativeWidth == 0 {
                    h = exactNumerator / info.nativeWidth
                } else {
                    let rounded = Int((Double(w) / nativeAspect).rounded())
                    h = rounded % 2 == 0 ? rounded : rounded + 1
                }
                let aspect = Double(w) / Double(h)
                if abs(aspect - nativeAspect) / nativeAspect <= 0.01 {
                    addCandidate(w, h)
                }
            }

            for (w, h) in candidatePoints {
                let pxW = w * 2
                let pxH = h * 2
                rawHiDPI.append(DisplayResolutionMode(
                    displayID: displayID,
                    vendorID: vendorID,
                    productID: productID,
                    pointWidth: w,
                    pointHeight: h,
                    pixelWidth: pxW,
                    pixelHeight: pxH,
                    refreshRate: nativeRefresh,
                    ioModeID: -1,
                    kind: .virtualHiDPI,
                    isCurrent: matchesCurrent(w, h, pxW, pxH, nativeRefresh, isVirtual: true),
                    mode: nil
                ))
            }
        }

        func sortAndDedupe(_ list: [DisplayResolutionMode]) -> [DisplayResolutionMode] {
            let sorted = list.sorted {
                if $0.pointWidth != $1.pointWidth { return $0.pointWidth > $1.pointWidth }
                if $0.pointHeight != $1.pointHeight { return $0.pointHeight > $1.pointHeight }
                return $0.refreshRate > $1.refreshRate
            }
            var seen = Set<String>()
            return sorted.filter {
                let refreshMilli = Int(($0.refreshRate * 1000).rounded())
                let key = "\($0.pointWidth)x\($0.pointHeight)-\($0.pixelWidth)x\($0.pixelHeight)-\(refreshMilli)"
                return seen.insert(key).inserted
            }
        }

        let allHiDPI = sortAndDedupe(rawHiDPI)
        let allStandard = sortAndDedupe(rawStandard)
        let minPrimaryWidth = min(1280, max(640, info.nativeWidth / 2))

        let primaryHiDPI = allHiDPI.filter { $0.pointWidth >= minPrimaryWidth }
        let primaryStandard = allStandard.filter { $0.pointWidth >= minPrimaryWidth }
        let zoomed = sortAndDedupe(
            allHiDPI.filter { $0.pointWidth < minPrimaryWidth }
                + allStandard.filter { $0.pointWidth < minPrimaryWidth }
        )

        return GroupedDisplayModes(hiDPI: primaryHiDPI, standard: primaryStandard, zoomed: zoomed)
    }

    func currentDisplayModeInfo(for displayID: CGDirectDisplayID) -> CurrentDisplayModeInfo? {
        if let activeVirtual = virtualHiDPISession(forPhysicalDisplay: displayID),
           CGDisplayMirrorsDisplay(displayID) == activeVirtual.virtualDisplayID {
            return CurrentDisplayModeInfo(
                pointWidth: activeVirtual.pointWidth,
                pointHeight: activeVirtual.pointHeight,
                pixelWidth: activeVirtual.pointWidth * 2,
                pixelHeight: activeVirtual.pointHeight * 2,
                refreshRate: activeVirtual.refreshRate,
                isHiDPI: true
            )
        }
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            return CurrentDisplayModeInfo(
                pointWidth: mode.width,
                pointHeight: mode.height,
                pixelWidth: mode.pixelWidth,
                pixelHeight: mode.pixelHeight,
                refreshRate: mode.refreshRate,
                isHiDPI: mode.pixelWidth == mode.width * 2 && mode.pixelHeight == mode.height * 2
            )
        }
        if let activeVirtual = virtualHiDPISession(forPhysicalDisplay: displayID) {
            return CurrentDisplayModeInfo(
                pointWidth: activeVirtual.pointWidth,
                pointHeight: activeVirtual.pointHeight,
                pixelWidth: activeVirtual.pointWidth * 2,
                pixelHeight: activeVirtual.pointHeight * 2,
                refreshRate: activeVirtual.refreshRate,
                isHiDPI: true
            )
        }
        return nil
    }

    func currentDisplayModeDescription(for displayID: CGDirectDisplayID) -> String? {
        guard let info = currentDisplayModeInfo(for: displayID) else { return nil }
        let refresh = info.refreshLabel.map { " · \($0)" } ?? ""
        let hiDPI = info.isHiDPI ? " (HiDPI)" : ""
        return "\(info.pointWidth) × \(info.pointHeight) pt · \(info.pixelWidth) × \(info.pixelHeight) px\(refresh)\(hiDPI)"
    }

    // Keyed by serial so identical monitors keep separate preferences.
    private func displayModePreferenceKey(for displayID: CGDirectDisplayID) -> String {
        let serial = CGDisplaySerialNumber(displayID)
        let base = "\(CGDisplayVendorNumber(displayID))-\(CGDisplayModelNumber(displayID))"
        return serial != 0 ? "\(base)-\(serial)" : "\(base)-id\(displayID)"
    }

    private func saveDisplayModePreference(for displayID: CGDirectDisplayID, width: Int, height: Int, refreshRate: Double, isHiDPI: Bool) {
        let scaleTag = isHiDPI ? "2x" : "1x"
        stateStore.setModePreference(
            "\(width)x\(height)-\(Int((refreshRate * 1000).rounded()))-\(scaleTag)",
            for: displayModePreferenceKey(for: displayID)
        )
    }

    private func savedDisplayModePreference(for displayID: CGDirectDisplayID) -> (width: Int, height: Int, refreshMilli: Int?, isHiDPI: Bool)? {
        guard let value = stateStore.allModePreferences()[displayModePreferenceKey(for: displayID)] else { return nil }
        let parts = value.split(separator: "-", omittingEmptySubsequences: true)
        guard let dimensions = parts.first?.split(separator: "x").compactMap({ Int($0) }),
              dimensions.count == 2 else { return nil }
        let refreshMilli = parts.count > 1 ? Int(parts[1]) : nil
        let isHiDPI = parts.count > 2 ? (parts[2] == "2x") : true
        return (dimensions[0], dimensions[1], refreshMilli, isHiDPI)
    }

    // BetterDisplay sets modes itself; writing here would override its choice.
    var isResolutionManagedExternally: Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "pro.betterdisplay.BetterDisplay" }
    }

    private func createVirtualHiDPISession(
        for physicalDisplayID: CGDirectDisplayID,
        selectedMode: DisplayResolutionMode,
        availableModes: [DisplayResolutionMode],
        nativeWidth: Int,
        nativeHeight: Int
    ) -> VirtualHiDPISession? {
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type else {
            logger.error("CoreGraphics virtual-display classes are unavailable.")
            return nil
        }

        let displayName = displays.first(where: { $0.id == physicalDisplayID })?.name
            ?? NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == physicalDisplayID
            })?.localizedName
            ?? "External Display"

        let descriptor = descriptorClass.init()
        descriptor.setValue(displayName, forKey: "name")
        let allVirtualModes = [selectedMode] + availableModes.filter { $0.id != selectedMode.id }
        let maxPixelWidth = max(nativeWidth * 2, allVirtualModes.map(\.pixelWidth).max() ?? selectedMode.pixelWidth)
        let maxPixelHeight = max(nativeHeight * 2, allVirtualModes.map(\.pixelHeight).max() ?? selectedMode.pixelHeight)
        descriptor.setValue(UInt32(maxPixelWidth), forKey: "maxPixelsWide")
        descriptor.setValue(UInt32(maxPixelHeight), forKey: "maxPixelsHigh")
        descriptor.setValue(UInt32(0x4944), forKey: "vendorID")
        descriptor.setValue(CGDisplayModelNumber(physicalDisplayID), forKey: "productID")
        virtualSessionCounter &+= 1
        let serial = UInt32((CGDisplaySerialNumber(physicalDisplayID) ^ 0x5644_0000) &+ virtualSessionCounter)
        descriptor.setValue(serial == 0 ? 1 : serial, forKey: "serialNum")
        let physSize = CGDisplayScreenSize(physicalDisplayID)
        let effectiveSize = (physSize.width > 0 && physSize.height > 0) ? physSize : CGSize(width: 530, height: 300)
        descriptor.setValue(NSValue(size: effectiveSize), forKey: "sizeInMillimeters")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")

        let allocSelector = NSSelectorFromString("alloc")
        let initSelector = NSSelectorFromString("initWithDescriptor:")
        guard let uninitialized = displayClass.perform(allocSelector)?.takeUnretainedValue(),
              let vdObj = uninitialized.perform(initSelector, with: descriptor)?.takeRetainedValue() as? NSObject,
              let vdID = vdObj.value(forKey: "displayID") as? CGDirectDisplayID,
              vdID != 0, vdID != kCGNullDirectDisplay else {
            return nil
        }

        let modeInitSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        typealias InitModeFn = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> AnyObject
        let modeInitImp = unsafeBitCast(class_getMethodImplementation(modeClass, modeInitSel), to: InitModeFn.self)
        var virtualModes: [AnyObject] = []
        for candidate in allVirtualModes where candidate.kind == .virtualHiDPI {
            guard let uninitializedMode = modeClass.perform(allocSelector)?.takeUnretainedValue() else { return nil }
            let hz = candidate.refreshRate > 0 ? candidate.refreshRate : 60.0
            // HiDPI virtual modes take logical dimensions and double them for backing pixels.
            let virtualMode = modeInitImp(
                uninitializedMode,
                modeInitSel,
                UInt32(candidate.pointWidth),
                UInt32(candidate.pointHeight),
                hz
            )
            virtualModes.append(virtualMode)
        }
        guard !virtualModes.isEmpty else { return nil }

        let settings = settingsClass.init()
        settings.setValue(UInt32(1), forKey: "hiDPI")
        settings.setValue(virtualModes, forKey: "modes")
        let applySettingsSelector = NSSelectorFromString("applySettings:")
        guard let applySettingsMethod = class_getInstanceMethod(displayClass, applySettingsSelector) else {
            return nil
        }
        typealias ApplySettingsFunction = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let applySettingsImplementation = method_getImplementation(applySettingsMethod)
        let applySettings = unsafeBitCast(applySettingsImplementation, to: ApplySettingsFunction.self)
        guard applySettings(vdObj, applySettingsSelector, settings) else {
            logger.error("Virtual display \(vdID) rejected its \(virtualModes.count) HiDPI modes.")
            return nil
        }

        return VirtualHiDPISession(
            physicalDisplayID: physicalDisplayID,
            virtualDisplay: vdObj,
            virtualDisplayID: vdID,
            pointWidth: selectedMode.pointWidth,
            pointHeight: selectedMode.pointHeight,
            refreshRate: selectedMode.refreshRate
        )
    }

    private func virtualDisplayMode(
        on virtualDisplayID: CGDirectDisplayID,
        matching target: DisplayResolutionMode
    ) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        if let matchingMode = matchingVirtualDisplayMode(on: virtualDisplayID, matching: target) {
            return matchingMode
        }

        guard let modes = CGDisplayCopyAllDisplayModes(virtualDisplayID, options) as? [CGDisplayMode] else {
            logger.error("Could not read modes from virtual display \(virtualDisplayID), and its current mode does not match \(target.pointWidth)x\(target.pointHeight)/\(target.pixelWidth)x\(target.pixelHeight).")
            return nil
        }
        let available = modes.map {
            "\($0.width)x\($0.height)/\($0.pixelWidth)x\($0.pixelHeight)"
        }.joined(separator: ", ")
        logger.error("Virtual display \(virtualDisplayID) has modes [\(available)] but not \(target.pointWidth)x\(target.pointHeight)/\(target.pixelWidth)x\(target.pixelHeight).")
        return nil
    }

    private func matchingVirtualDisplayMode(
        on virtualDisplayID: CGDirectDisplayID,
        matching target: DisplayResolutionMode
    ) -> CGDisplayMode? {
        func matches(_ mode: CGDisplayMode) -> Bool {
            mode.width == target.pointWidth
                && mode.height == target.pointHeight
                && mode.pixelWidth == target.pixelWidth
                && mode.pixelHeight == target.pixelHeight
                && (target.refreshRate <= 0 || mode.refreshRate <= 0 || abs(mode.refreshRate - target.refreshRate) < 0.01)
        }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        if let modes = CGDisplayCopyAllDisplayModes(virtualDisplayID, options) as? [CGDisplayMode],
           let matchingMode = modes.first(where: matches) {
            return matchingMode
        }
        if let currentMode = CGDisplayCopyDisplayMode(virtualDisplayID), matches(currentMode) {
            return currentMode
        }
        return nil
    }

    private func waitForVirtualDisplayMode(
        on virtualDisplayID: CGDirectDisplayID,
        matching target: DisplayResolutionMode,
        timeout: TimeInterval = 8
    ) -> CGDisplayMode? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if CGDisplayIsOnline(virtualDisplayID) != 0,
               let mode = matchingVirtualDisplayMode(on: virtualDisplayID, matching: target) {
                return mode
            }

            let nextCheck = min(deadline, Date().addingTimeInterval(0.05))
            if Thread.isMainThread {
                RunLoop.main.run(mode: .default, before: nextCheck)
            } else {
                Thread.sleep(forTimeInterval: min(0.05, max(0, deadline.timeIntervalSinceNow)))
            }
        } while Date() < deadline

        guard CGDisplayIsOnline(virtualDisplayID) != 0 else { return nil }
        return virtualDisplayMode(on: virtualDisplayID, matching: target)
    }

    private func teardownVirtualHiDPI(for physicalDisplayID: CGDirectDisplayID, restoreNativeMode: Bool) -> CGError? {
        stateLock.lock()
        let session = virtualHiDPISessions[physicalDisplayID]
        stateLock.unlock()
        guard let session else { return nil }

        if CGDisplayIsOnline(physicalDisplayID) != 0 && CGDisplayMirrorsDisplay(physicalDisplayID) == session.virtualDisplayID {
            var cfg: CGDisplayConfigRef?
            var result = CGBeginDisplayConfiguration(&cfg)
            guard result == .success else { return result }

            result = CGConfigureDisplayMirrorOfDisplay(cfg, physicalDisplayID, kCGNullDirectDisplay)
            guard result == .success else {
                CGCancelDisplayConfiguration(cfg)
                return result
            }
            result = CGCompleteDisplayConfiguration(cfg, .forSession)
            guard result == .success else { return result }
        }

        stateLock.lock()
        if virtualHiDPISessions[physicalDisplayID] === session {
            virtualHiDPISessions.removeValue(forKey: physicalDisplayID)
        }
        stateLock.unlock()

        _ = session.virtualDisplay
        if restoreNativeMode,
           let info = physicalDisplayModeCache[physicalDisplayID],
           let nativeMode = info.usableModes.first(where: {
               $0.width == info.nativeWidth && $0.height == info.nativeHeight
                   && $0.pixelWidth == info.nativeWidth && $0.pixelHeight == info.nativeHeight
           }) {
            let result = CGDisplaySetDisplayMode(physicalDisplayID, nativeMode, nil)
            if result != .success { return result }
        }
        return nil
    }

    func teardownAllVirtualHiDPIDisplays() {
        stateLock.lock()
        let ids = Array(virtualHiDPISessions.keys)
        stateLock.unlock()
        for id in ids {
            if let error = teardownVirtualHiDPI(for: id, restoreNativeMode: false) {
                logger.error("Failed to remove virtual HiDPI mode from display \(id): \(error.rawValue)")
            }
        }
    }

    private func pruneStaleVirtualHiDPISessions() {
        stateLock.lock()
        let sessions = Array(virtualHiDPISessions.values)
        stateLock.unlock()

        for session in sessions {
            let physOnline = CGDisplayIsOnline(session.physicalDisplayID) != 0
            let stillMirrored = physOnline && CGDisplayMirrorsDisplay(session.physicalDisplayID) == session.virtualDisplayID
            if !physOnline || !stillMirrored {
                stateLock.lock()
                virtualHiDPISessions.removeValue(forKey: session.physicalDisplayID)
                stateLock.unlock()
            }
        }
    }

    // macOS resets external HiDPI modes after sleep or reconnect, so re-apply the saved choice.
    private func reapplySavedHiDPIModes(only ids: Set<CGDirectDisplayID>? = nil) {
        guard !isResolutionManagedExternally else { return }
        pruneStaleVirtualHiDPISessions()

        var onlineCount: UInt32 = 0
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 32)
        guard CGGetOnlineDisplayList(32, &onlineIDs, &onlineCount) == .success else { return }

        for displayID in onlineIDs.prefix(Int(onlineCount)) {
            guard !isVirtualHiDPIDisplay(displayID),
                  CGDisplayIsBuiltin(displayID) == 0,
                  ids?.contains(displayID) ?? true,
                  let preference = savedDisplayModePreference(for: displayID) else { continue }

            let grouped = availableDisplayModes(for: displayID)
            let allModes = grouped.hiDPI + grouped.standard + grouped.zoomed
            guard let target = allModes.first(where: {
                guard $0.isHiDPI == preference.isHiDPI
                        && $0.pointWidth == preference.width
                        && $0.pointHeight == preference.height else { return false }
                guard let refreshMilli = preference.refreshMilli else { return true }
                return abs(Int(($0.refreshRate * 1000).rounded()) - refreshMilli) <= 10
            }), !target.isCurrent else { continue }

            switch applyDisplayMode(for: displayID, mode: target, persistPreference: false) {
            case .success:
                logger.info("Re-applied display mode \(preference.width)x\(preference.height) (hiDPI=\(preference.isHiDPI)) to display \(displayID).")
            case .failure(let error):
                logger.error("Failed to re-apply display mode to display \(displayID): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func scheduleSavedHiDPIReapply(after delay: Double = 1.5, only ids: Set<CGDirectDisplayID>? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reapplySavedHiDPIModes(only: ids)
        }
    }

    func applyDisplayMode(
        for displayID: CGDirectDisplayID,
        mode: DisplayResolutionMode,
        persistPreference: Bool = true
    ) -> Result<Void, Error> {
        guard !isResolutionManagedExternally else {
            return .failure(DisplayResolutionError.managedByBetterDisplay)
        }
        guard CGDisplayIsBuiltin(displayID) == 0 else {
            return .failure(DisplayResolutionError.builtInDisplay)
        }
        guard CGDisplayIsOnline(displayID) != 0 else {
            return .failure(DisplayResolutionError.displayOffline)
        }
        guard mode.displayID == displayID else {
            return .failure(DisplayResolutionError.modeUnavailable(mode.pointWidth, mode.pointHeight))
        }
        if mode.isCurrent {
            if persistPreference {
                saveDisplayModePreference(
                    for: displayID,
                    width: mode.pointWidth,
                    height: mode.pointHeight,
                    refreshRate: mode.refreshRate,
                    isHiDPI: mode.isHiDPI
                )
            }
            lastError = nil
            return .success(())
        }

        if mode.kind == .virtualHiDPI {
            guard let info = cachedOrLivePhysicalInfo(for: displayID) else {
                logger.error("Could not read physical mode information for display \(displayID) while applying virtual HiDPI.")
                return .failure(DisplayResolutionError.modeUnavailable(mode.pointWidth, mode.pointHeight))
            }
            let grouped = availableDisplayModes(for: displayID)
            let virtualModes = (grouped.hiDPI + grouped.zoomed).filter { $0.kind == .virtualHiDPI }
            guard virtualModes.contains(where: { $0.id == mode.id }) else {
                logger.error("Requested virtual HiDPI mode \(mode.pointWidth)x\(mode.pointHeight) is absent from the current display mode list.")
                return .failure(DisplayResolutionError.modeUnavailable(mode.pointWidth, mode.pointHeight))
            }

            if let currentSession = virtualHiDPISession(forPhysicalDisplay: displayID) {
                guard CGDisplayMirrorsDisplay(displayID) == currentSession.virtualDisplayID,
                      let cgMode = virtualDisplayMode(on: currentSession.virtualDisplayID, matching: mode) else {
                    logger.error("Virtual HiDPI session for display \(displayID) is not active or lacks \(mode.pointWidth)x\(mode.pointHeight).")
                    return .failure(DisplayResolutionError.modeUnavailable(mode.pointWidth, mode.pointHeight))
                }

                let result = CGDisplaySetDisplayMode(currentSession.virtualDisplayID, cgMode, nil)
                guard result == .success else {
                    logger.error("Failed to change HiDPI mode on virtual display \(currentSession.virtualDisplayID): \(result.rawValue)")
                    return .failure(DisplayResolutionError.applyFailed(result, "set the HiDPI virtual display mode"))
                }

                let updatedSession = VirtualHiDPISession(
                    physicalDisplayID: displayID,
                    virtualDisplay: currentSession.virtualDisplay,
                    virtualDisplayID: currentSession.virtualDisplayID,
                    pointWidth: mode.pointWidth,
                    pointHeight: mode.pointHeight,
                    refreshRate: mode.refreshRate
                )
                stateLock.lock()
                if virtualHiDPISessions[displayID] === currentSession {
                    virtualHiDPISessions[displayID] = updatedSession
                }
                stateLock.unlock()
            } else {
                guard let newSession = createVirtualHiDPISession(
                    for: displayID,
                    selectedMode: mode,
                    availableModes: virtualModes,
                    nativeWidth: info.nativeWidth,
                    nativeHeight: info.nativeHeight
                ) else {
                    logger.error("Could not create virtual display for \(mode.pointWidth)x\(mode.pointHeight) points at \(mode.pixelWidth)x\(mode.pixelHeight) pixels.")
                    return .failure(DisplayResolutionError.virtualDisplayUnavailable)
                }

                stateLock.lock()
                virtualHiDPISessions[displayID] = newSession
                stateLock.unlock()

                func removeNewSession() {
                    stateLock.lock()
                    if virtualHiDPISessions[displayID] === newSession {
                        virtualHiDPISessions.removeValue(forKey: displayID)
                    }
                    stateLock.unlock()
                }

                guard waitForVirtualDisplayMode(on: newSession.virtualDisplayID, matching: mode) != nil else {
                    removeNewSession()
                    logger.error("Virtual display \(newSession.virtualDisplayID) did not become ready with \(mode.pointWidth)x\(mode.pointHeight) within 8 seconds.")
                    return .failure(DisplayResolutionError.virtualDisplayUnavailable)
                }

                var cfg: CGDisplayConfigRef?
                var result = CGBeginDisplayConfiguration(&cfg)
                guard result == .success else {
                    removeNewSession()
                    logger.error("Failed to start HiDPI display configuration on display \(displayID): \(result.rawValue)")
                    return .failure(DisplayResolutionError.applyFailed(result, "start the HiDPI display configuration"))
                }

                result = CGConfigureDisplayMirrorOfDisplay(cfg, displayID, newSession.virtualDisplayID)
                guard result == .success else {
                    CGCancelDisplayConfiguration(cfg)
                    removeNewSession()
                    logger.error("Failed to configure HiDPI mirror on display \(displayID): \(result.rawValue)")
                    return .failure(DisplayResolutionError.applyFailed(result, "configure the HiDPI mirror"))
                }

                result = CGCompleteDisplayConfiguration(cfg, .forSession)
                guard result == .success else {
                    removeNewSession()
                    logger.error("Failed to apply HiDPI display mode on display \(displayID): \(result.rawValue)")
                    return .failure(DisplayResolutionError.applyFailed(result, "apply the HiDPI display mode"))
                }

                guard let cgMode = virtualDisplayMode(on: newSession.virtualDisplayID, matching: mode) else {
                    if let rollbackError = teardownVirtualHiDPI(for: displayID, restoreNativeMode: true) {
                        logger.error("Failed to roll back HiDPI mirroring on display \(displayID): \(rollbackError.rawValue)")
                    }
                    return .failure(DisplayResolutionError.modeUnavailable(mode.pointWidth, mode.pointHeight))
                }
                let modeResult = CGDisplaySetDisplayMode(newSession.virtualDisplayID, cgMode, nil)
                guard modeResult == .success else {
                    if let rollbackError = teardownVirtualHiDPI(for: displayID, restoreNativeMode: true) {
                        logger.error("Failed to roll back HiDPI mirroring on display \(displayID): \(rollbackError.rawValue)")
                    }
                    logger.error("Failed to set initial HiDPI mode on virtual display \(newSession.virtualDisplayID): \(modeResult.rawValue)")
                    return .failure(DisplayResolutionError.applyFailed(modeResult, "set the HiDPI virtual display mode"))
                }
            }
        } else {
            if let error = teardownVirtualHiDPI(for: displayID, restoreNativeMode: false) {
                return .failure(DisplayResolutionError.virtualDisplayTeardownFailed(error))
            }

            let grouped = availableDisplayModes(for: displayID)
            let candidates = mode.isHiDPI ? (grouped.hiDPI + grouped.zoomed) : (grouped.standard + grouped.zoomed)
            guard let selectedMode = candidates.first(where: {
                $0.kind == mode.kind
                    && $0.pointWidth == mode.pointWidth
                    && $0.pointHeight == mode.pointHeight
                    && abs($0.refreshRate - mode.refreshRate) < 0.01
            }), let cgMode = selectedMode.mode else {
                return .failure(DisplayResolutionError.modeUnavailable(mode.pointWidth, mode.pointHeight))
            }

            let result = CGDisplaySetDisplayMode(displayID, cgMode, nil)
            guard result == .success else {
                logger.error("Failed to set display mode on display \(displayID): \(result.rawValue)")
                return .failure(DisplayResolutionError.applyFailed(result, "set the display mode"))
            }
        }

        if persistPreference {
            saveDisplayModePreference(
                for: displayID,
                width: mode.pointWidth,
                height: mode.pointHeight,
                refreshRate: mode.refreshRate,
                isHiDPI: mode.isHiDPI
            )
        }
        lastError = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.refreshDisplayInfo()
        }
        return .success(())
    }

    // Applies multiple enable/disable changes in one display configuration session.
    private func configureDisplays(_ changes: [(CGDirectDisplayID, Bool)]) -> CGError {
        guard !changes.isEmpty else { return .success }
        guard changes.allSatisfy({ !isDisplayTransitioning($0.0) }) else { return .failure }
        guard let configEnabled = PrivateAPI.ConfigureDisplayEnabled else { return .failure }

        beginDisplayTransitions(changes)
        let changedIDs = changes.map(\.0)

        // macOS fires one reconfiguration event per disabled display, not one per
        // transaction. Without tracking, refreshDisplayInfo() sees a display that is
        // "still in NSScreen.screens" during an intermediate event and evicts it from
        // disabledDisplayCache, making it unrestorable. Guard against this by holding
        // the IDs until the notification flurry settles.
        let disablingIDs = changes.filter { !$0.1 }.map { $0.0 }
        pendingDisabledIDs.formUnion(disablingIDs)

        for id in disablingIDs {
            if let teardownError = teardownVirtualHiDPI(for: id, restoreNativeMode: false) {
                pendingDisabledIDs.subtract(disablingIDs)
                finishDisplayTransitions(changedIDs)
                return teardownError
            }
        }

        var configRef: CGDisplayConfigRef?
        var result = CGBeginDisplayConfiguration(&configRef)
        guard result == .success else {
            pendingDisabledIDs.subtract(disablingIDs)
            finishDisplayTransitions(changedIDs)
            return result
        }
        for (id, enabled) in changes {
            result = configEnabled(configRef, id, enabled ? 1 : 0)
            if result != .success {
                CGCancelDisplayConfiguration(configRef)
                pendingDisabledIDs.subtract(disablingIDs)
                finishDisplayTransitions(changedIDs)
                return result
            }
        }
        result = CGCompleteDisplayConfiguration(configRef, .forSession)
        if result != .success {
            pendingDisabledIDs.subtract(disablingIDs)
            finishDisplayTransitions(changedIDs)
            return result
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.pendingDisabledIDs.subtract(disablingIDs)
            self.reapplySavedHiDPIModes()
            self.refreshDisplayInfo {
                self.finishDisplayTransitions(changedIDs)
            }
        }

        return result
    }

    // MARK: - Multi-Display Operations

    func toggle(_ id: CGDirectDisplayID) {
        guard let display = displays.first(where: { $0.id == id }),
              !isDisplayTransitioning(id),
              !hasDisplayTransition else { return }

        if display.isEnabled {
            // Prevent turning off the last enabled display
            guard displays.filter({ $0.isEnabled }).count > 1 else { return }
            if let activeIDs = activeDisplayIDs(), activeIDs.filter({ $0 != id }).isEmpty {
                return
            }
            // Route internal display through its existing method (has extra checks)
            if display.isBuiltin { disableInternalDisplay(); return }
            disabledDisplayCache[id] = display
        } else {
            if display.isBuiltin { enableInternalDisplay(); return }
            disabledDisplayCache.removeValue(forKey: id)
        }

        let newEnabled = !display.isEnabled
        NotificationCenter.default.post(name: NSNotification.Name("DisplayWillToggle"), object: nil)
        let result = configureDisplays([(id, newEnabled)])

        if result == .success {
            if newEnabled {
                disabledDisplayCache.removeValue(forKey: id)
            }
            persistDisabledExternalIDs()
            if newEnabled {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshDisplayInfo() }
            }
            ToastManager.shared.showToast(message: newEnabled ? "\(display.name) Enabled" : "\(display.name) Disabled")
        } else {
            // Undo cache change
            if newEnabled { disabledDisplayCache[id] = display } else { disabledDisplayCache.removeValue(forKey: id) }
            persistDisabledExternalIDs()
            DispatchQueue.main.async { self.lastError = "Failed to toggle display (Error: \(result.rawValue))" }
        }
    }

    func solo(_ id: CGDirectDisplayID) {
        let previousCache = disabledDisplayCache
        NotificationCenter.default.post(name: NSNotification.Name("DisplayWillToggle"), object: nil)

        // Only include displays whose state actually needs to change.
        // Calling SLSConfigureDisplayEnabled on an already-disabled display
        // returns an error that fails the entire configuration transaction.
        let changes = displays.compactMap { d -> (CGDirectDisplayID, Bool)? in
            let target = (d.id == id)
            return d.isEnabled != target ? (d.id, target) : nil
        }
        guard !changes.isEmpty else {
            let name = displays.first(where: { $0.id == id })?.name ?? "Display"
            ToastManager.shared.showToast(message: "Only \(name) on")
            return
        }
        for d in displays where d.id != id {
            disabledDisplayCache[d.id] = d
        }
        let result = configureDisplays(changes)

        if result == .success {
            disabledDisplayCache.removeValue(forKey: id)
            persistDisabledExternalIDs()
            let isInternal = cachedInternalDisplayID == id
            DispatchQueue.main.async { self.isInternalDisplayOff = !isInternal }
            let name = displays.first(where: { $0.id == id })?.name ?? "Display"
            ToastManager.shared.showToast(message: "Only \(name) on")
        } else {
            disabledDisplayCache = previousCache
            persistDisabledExternalIDs()
            DispatchQueue.main.async { self.lastError = "Failed to solo display" }
        }
    }

    func enableAll() {
        guard !hasDisplayTransition else { return }
        let disabled = displays.filter { !$0.isEnabled }
        guard !disabled.isEmpty else {
            ToastManager.shared.showToast(message: "All displays on")
            return
        }
        for d in disabled { disabledDisplayCache.removeValue(forKey: d.id) }
        persistDisabledExternalIDs()
        NotificationCenter.default.post(name: NSNotification.Name("DisplayWillToggle"), object: nil)

        let result = configureDisplays(disabled.map { ($0.id, true) })

        if result == .success {
            DispatchQueue.main.async { self.isInternalDisplayOff = false }
            ToastManager.shared.showToast(message: "All displays on")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshDisplayInfo() }
        } else {
            for d in disabled { disabledDisplayCache[d.id] = d }
            persistDisabledExternalIDs()
            DispatchQueue.main.async { self.lastError = "Failed to enable all displays" }
        }
    }

    // state keys are String(CGDirectDisplayID)
    /// Pure planning for applySceneState: computes the minimal set of display changes
    /// implied by a scene's [String(CGDirectDisplayID): Bool] state, and the resulting
    /// enabled state of every display. Kept free of side effects so it can be unit tested.
    static func planSceneChanges(
        displays: [(id: CGDirectDisplayID, enabled: Bool)],
        targets: [String: Bool]
    ) -> (changes: [(CGDirectDisplayID, Bool)], resultingEnabled: [CGDirectDisplayID: Bool]) {
        var changes: [(CGDirectDisplayID, Bool)] = []
        var resultingEnabled: [CGDirectDisplayID: Bool] = [:]
        for display in displays {
            let target = targets[String(display.id)] ?? display.enabled
            resultingEnabled[display.id] = target
            if target != display.enabled {
                changes.append((display.id, target))
            }
        }
        return (changes, resultingEnabled)
    }

    func applySceneState(_ state: [String: Bool], sceneName: String) {
        guard !hasDisplayTransition else { return }
        let plan = Self.planSceneChanges(
            displays: displays.map { (id: $0.id, enabled: $0.isEnabled) },
            targets: state
        )
        guard plan.resultingEnabled.values.contains(true) else {
            lastError = "Cannot apply \(sceneName): at least one display must stay on."
            logger.warning("Refusing to apply scene '\(sceneName, privacy: .public)': it would leave no enabled display.")
            return
        }
        let changes = plan.changes
        for (displayID, targetEnabled) in changes {
            if !targetEnabled {
                if let display = displays.first(where: { $0.id == displayID }) {
                    disabledDisplayCache[displayID] = display
                }
            } else {
                disabledDisplayCache.removeValue(forKey: displayID)
            }
        }
        persistDisabledExternalIDs()

        guard !changes.isEmpty else {
            ToastManager.shared.showToast(message: "Applied: \(sceneName)")
            return
        }

        NotificationCenter.default.post(name: NSNotification.Name("DisplayWillToggle"), object: nil)
        let result = configureDisplays(changes)

        if result == .success {
            if let internal_ = displays.first(where: { $0.isBuiltin }),
               let targetEnabled = state[String(internal_.id)] {
                DispatchQueue.main.async { self.isInternalDisplayOff = !targetEnabled }
            }
            ToastManager.shared.showToast(message: "Applied: \(sceneName)")
            let hasEnables = changes.contains { $0.1 }
            if hasEnables {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshDisplayInfo() }
            }
        } else {
            for (id, enabled) in changes {
                if !enabled { disabledDisplayCache.removeValue(forKey: id) }
                else if let d = displays.first(where: { $0.id == id }) { disabledDisplayCache[d.id] = d }
            }
            persistDisabledExternalIDs()
            DispatchQueue.main.async { self.lastError = "Failed to apply scene" }
        }
    }

    // MARK: - Refresh

    // completion is only invoked on the main queue by the dispatch below, so it is
    // safe to send across queues even though closures are not Sendable by default.
    func refreshDisplayInfo(completion: (@Sendable () -> Void)? = nil) {
        pruneStaleVirtualHiDPISessions()
        let screens = NSScreen.screens
        var enabledDisplays: [DisplayState] = []
        var seenIDs = Set<CGDirectDisplayID>()
        var foundInternalID: CGDirectDisplayID?

        for screen in screens {
            guard let screenDisplayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            let displayID = physicalDisplayID(forVirtualDisplay: screenDisplayID) ?? screenDisplayID
            guard !seenIDs.contains(displayID) else { continue }
            guard !isHeadlessPlaceholderDisplay(displayID) else {
                logger.debug("Ignoring headless virtual display: ID=\(displayID)")
                continue
            }
            seenIDs.insert(displayID)

            let isBuiltin = CGDisplayIsBuiltin(displayID) != 0
            let name = screen.localizedName.trimmingCharacters(in: .whitespaces)
            if !isBuiltin && name.isEmpty {
                logger.debug("Ignoring ghost display: ID=\(displayID)")
                continue
            }

            if isBuiltin { foundInternalID = displayID }

            let inches = sizeInInches(displayID)
            let displayName = !name.isEmpty ? name : (inches > 0 ? "\(Int(inches.rounded()))\" Display" : "External Display")

            if !isBuiltin {
                _ = cachedOrLivePhysicalInfo(for: displayID)
            }

            let state = DisplayState(
                id: displayID, name: displayName, isBuiltin: isBuiltin,
                physicalSizeInches: inches,
                resolution: CGSize(width: screen.frame.width, height: screen.frame.height),
                frame: screen.frame, isEnabled: true
            )
            enabledDisplays.append(state)
            if !pendingDisabledIDs.contains(displayID) {
                disabledDisplayCache.removeValue(forKey: displayID)
            }
        }

        // When the primary display changes (e.g. external disabled → internal becomes main),
        // macOS shifts the coordinate origin to the new primary. Cached frames for disabled
        // displays are still in the old coordinate system, causing them to overlap with the
        // enabled display in the spatial map. Detect the shift and adjust cached frames.
        if let newPrimary = enabledDisplays.first(where: { $0.frame.origin == .zero }),
           let oldFrame = lastKnownFrames[newPrimary.id],
           oldFrame.origin != .zero,
           !disabledDisplayCache.isEmpty {
            let shiftX = oldFrame.minX
            let shiftY = oldFrame.minY
            for id in Array(disabledDisplayCache.keys) {
                disabledDisplayCache[id]?.frame.origin.x -= shiftX
                disabledDisplayCache[id]?.frame.origin.y -= shiftY
            }
        }
        for d in enabledDisplays { lastKnownFrames[d.id] = d.frame }

        let enabledIDs = Set(enabledDisplays.map { $0.id })
        var allDisplays = enabledDisplays
        for var cached in disabledDisplayCache.values {
            guard !enabledIDs.contains(cached.id) else { continue }
            cached.isEnabled = false
            allDisplays.append(cached)
        }
        allDisplays.sort { a, b in
            if a.isBuiltin != b.isBuiltin { return a.isBuiltin }
            return a.physicalSizeInches > b.physicalSizeInches
        }

        let externalIDs = Set(enabledDisplays.filter { !$0.isBuiltin }.map(\.id))
        let newExternalIDs = externalIDs.subtracting(knownExternalDisplayIDs)
        knownExternalDisplayIDs = externalIDs
        if !newExternalIDs.isEmpty { scheduleSavedHiDPIReapply(after: 1.0, only: newExternalIDs) }

        let validExternals = enabledDisplays.filter { !$0.isBuiltin }.count

        // Snapshot locals so the @Sendable closure captures immutable values, not mutable vars.
        let displaySnapshot = allDisplays
        let internalSnapshot = foundInternalID
        DispatchQueue.main.async {
            if self.displays != displaySnapshot { self.displays = displaySnapshot }
            if self.externalDisplayCount != validExternals { self.externalDisplayCount = validExternals }

            if validExternals > 0 && self.lastError == "No external display detected." {
                self.lastError = nil
            }

            // The snapshot can predate a disable, so confirm against live state before clearing the flag.
            if let id = internalSnapshot, self.liveBuiltInDisplayID() != nil {
                if self.cachedInternalDisplayID != id {
                    self.cachedInternalDisplayID = id
                    UserDefaults.standard.set(Int(id), forKey: DefaultsKey.backupInternalDisplayID)
                    self.stateStore.saveInternalDisplayID(id)
                }
                if self.isInternalDisplayOff {
                    self.isInternalDisplayOff = false
                }
            }

            self.scheduleInternalRestoreIfNeeded(resetGaveUp: false, delay: Self.emergencyRestoreSettleDelay)

            // Safety net: if we believe the internal display is disabled but it has
            // no entry in displays (cache miss), re-add a placeholder so the UI
            // can still show it and "All On" / enableInternalDisplay can restore it.
            if self.isInternalDisplayOff,
               let internalID = self.cachedInternalDisplayID,
               !self.displays.contains(where: { $0.id == internalID }) {
                let placeholder = DisplayState(
                    id: internalID, name: "Built-in Display", isBuiltin: true,
                    physicalSizeInches: 0, resolution: .zero, frame: .zero, isEnabled: false
                )
                self.disabledDisplayCache[internalID] = placeholder
                self.displays.append(placeholder)
            }
            completion?()
        }
    }

    // MARK: - Internal Display (legacy path, also used by ⌃⌘D hotkey)

    func getInternalDisplayID() -> CGDirectDisplayID? {
        if let cached = cachedInternalDisplayID { return cached }
        if let id = stateStore.loadInternalDisplayID() { cachedInternalDisplayID = id; return id }
        if let backup = UserDefaults.standard.object(forKey: DefaultsKey.backupInternalDisplayID) as? Int {
            cachedInternalDisplayID = CGDirectDisplayID(backup); return cachedInternalDisplayID
        }
        var onlineCount: UInt32 = 0
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 32)
        if CGGetOnlineDisplayList(32, &onlineIDs, &onlineCount) == .success,
           let builtin = onlineIDs.prefix(Int(onlineCount)).first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            cachedInternalDisplayID = builtin
            return builtin
        }
        refreshDisplayInfo()
        return cachedInternalDisplayID
    }

    func toggleInternalDisplay() {
        isInternalDisplayOff ? enableInternalDisplay() : disableInternalDisplay()
    }

    func disableInternalDisplay() {
        NotificationCenter.default.post(name: NSNotification.Name("DisplayWillToggle"), object: nil)
        // Do NOT call refreshDisplayInfo() here: the async state update it queues would
        // overwrite displays with a stale snapshot that shows the internal as enabled,
        // racing with the success handler. externalDisplayCount is already current from
        // the last screen-change notification.

        guard let configEnabled = PrivateAPI.ConfigureDisplayEnabled else {
            lastError = "Private API (SkyLight) not found."
            return
        }
        // Decide from live state, not cached counts or IDs, so a stale value cannot disable the only active display.
        guard let activeIDs = activeDisplayIDs() else {
            lastError = "Could not read active displays."
            return
        }
        guard let displayID = activeIDs.first(where: { CGDisplayIsBuiltin($0) != 0 }) else {
            lastError = "Built-in display is not active."
            return
        }
        guard activeIDs.contains(where: { CGDisplayIsBuiltin($0) == 0 }) else {
            lastError = "No external display detected."
            return
        }
        guard !isDisplayTransitioning(displayID), !hasDisplayTransition else { return }

        // Always rebuild the cache entry from the freshest source so that the spatial
        // map thumbnail has correct frame/size data after disabling.
        // Prefer a live NSScreen lookup, then the displays array, then a zero fallback.
        let cacheState: DisplayState
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }) {
            let inches = sizeInInches(displayID)
            let name = screen.localizedName.trimmingCharacters(in: .whitespaces)
            cacheState = DisplayState(
                id: displayID,
                name: name.isEmpty ? "Built-in Display" : name,
                isBuiltin: true,
                physicalSizeInches: inches,
                resolution: CGSize(width: screen.frame.width, height: screen.frame.height),
                frame: screen.frame,
                isEnabled: true
            )
        } else if let existing = displays.first(where: { $0.id == displayID }) {
            cacheState = existing
        } else {
            cacheState = DisplayState(id: displayID, name: "Built-in Display", isBuiltin: true,
                                      physicalSizeInches: 0, resolution: .zero, frame: .zero, isEnabled: true)
        }
        disabledDisplayCache[displayID] = cacheState
        beginDisplayTransitions([(displayID, false)])

        logger.info("Disabling internal display \(displayID)")
        var configRef: CGDisplayConfigRef?
        var result = CGBeginDisplayConfiguration(&configRef)
        if result == .success {
            result = configEnabled(configRef, displayID, 0)
            if result == .success {
                result = CGCompleteDisplayConfiguration(configRef, .forSession)
            } else {
                CGCancelDisplayConfiguration(configRef)
            }
        }

        if result == .success {
            DispatchQueue.main.async {
                self.isInternalDisplayOff = true
                self.lastError = nil
            }
            ToastManager.shared.showToast(message: "Internal Display Disabled")
            scheduleSavedHiDPIReapply()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.refreshDisplayInfo { self.finishDisplayTransitions([displayID]) }
            }
        } else {
            disabledDisplayCache.removeValue(forKey: displayID)
            finishDisplayTransitions([displayID])
            let errStr = "Failed to disable (Error: \(result.rawValue))"
            DispatchQueue.main.async { self.lastError = errStr }
            logger.error("Failed to disable display: \(result.rawValue)")
        }
    }

    func enableInternalDisplay() {
        NotificationCenter.default.post(name: NSNotification.Name("DisplayWillToggle"), object: nil)
        guard let displayID = getInternalDisplayID() else {
            lastError = "Internal display ID lost."
            return
        }
        guard let configEnabled = PrivateAPI.ConfigureDisplayEnabled else {
            lastError = "Private API not found."
            return
        }
        guard !isDisplayTransitioning(displayID), !hasDisplayTransition else { return }

        disabledDisplayCache.removeValue(forKey: displayID)
        if activeDisplayIDs()?.contains(displayID) == true {
            DispatchQueue.main.async { self.isInternalDisplayOff = false; self.lastError = nil }
            return
        }

        logger.info("Enabling internal display \(displayID)")
        beginDisplayTransitions([(displayID, true)])
        var configRef: CGDisplayConfigRef?
        var result = CGBeginDisplayConfiguration(&configRef)
        if result == .success {
            result = configEnabled(configRef, displayID, 1)
            if result == .success {
                result = CGCompleteDisplayConfiguration(configRef, .forSession)
            } else {
                CGCancelDisplayConfiguration(configRef)
            }
        }

        if result == .success {
            DispatchQueue.main.async {
                self.isInternalDisplayOff = false
                self.lastError = nil
            }
            ToastManager.shared.showToast(message: "Internal Display Enabled")
            scheduleSavedHiDPIReapply()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.refreshDisplayInfo { self.finishDisplayTransitions([displayID]) }
            }
        } else {
            finishDisplayTransitions([displayID])
            let errStr = "Failed to enable (Error: \(result.rawValue))"
            DispatchQueue.main.async { self.lastError = errStr }
            logger.error("Failed to enable display: \(result.rawValue)")
        }
    }

    // Touches only CoreGraphics/SkyLight, so it can run off the main thread.
    private static func configureInternalDisplayEnabled(
        _ displayID: CGDirectDisplayID,
        configEnabled: PrivateAPI.SLSConfigureDisplayEnabledFunc
    ) -> CGError {
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let configRef else {
            return .failure
        }
        let configureResult = configEnabled(configRef, displayID, 1)
        guard configureResult == .success else {
            CGCancelDisplayConfiguration(configRef)
            return configureResult
        }
        return CGCompleteDisplayConfiguration(configRef, .forSession)
    }

    @discardableResult
    func forceEnableFromBackup() -> Bool {
        guard let displayID = getInternalDisplayID() else {
            logger.error("No backed-up internal display ID to restore.")
            return false
        }
        if activeDisplayIDs()?.contains(displayID) == true {
            disabledDisplayCache.removeValue(forKey: displayID)
            UserDefaults.standard.set(false, forKey: DefaultsKey.isInternalDisplayOff)
            DispatchQueue.main.async {
                self.finishDisplayTransitions([displayID])
                self.isInternalDisplayOff = false
                self.lastError = nil
            }
            return true
        }
        guard let configEnabled = PrivateAPI.ConfigureDisplayEnabled else {
            logger.error("Private API not found during forced restore.")
            return false
        }

        let completeResult = Self.configureInternalDisplayEnabled(displayID, configEnabled: configEnabled)
        guard completeResult == .success else {
            logger.error("Could not complete internal display restore: \(completeResult.rawValue)")
            return false
        }

        disabledDisplayCache.removeValue(forKey: displayID)
        if Thread.isMainThread {
            finishDisplayTransitions([displayID])
            isInternalDisplayOff = false
            lastError = nil
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.finishDisplayTransitions([displayID])
                self?.isInternalDisplayOff = false
                self?.lastError = nil
            }
        }
        UserDefaults.standard.set(false, forKey: DefaultsKey.isInternalDisplayOff)
        return true
    }

    func retryInternalRestore() {
        internalRestoreGaveUp = false
        internalRestoreRetryWork?.cancel()
        internalRestoreRetryWork = nil
        internalRestoreAttempts = 0
        lastError = nil
        attemptInternalRestore()
    }

    // Schedules a restore check without cancelling an in-flight retry backoff unless explicitly requested.
    private func scheduleInternalRestoreIfNeeded(
        resetGaveUp: Bool,
        delay: TimeInterval,
        rescheduleExisting: Bool = false
    ) {
        guard !isAsleepOrWaking else { return }
        if resetGaveUp {
            internalRestoreGaveUp = false
        }
        // After giving up, only the fallback timer retries until a hardware event resets this state.
        guard !internalRestoreGaveUp else { return }

        if !rescheduleExisting {
            if let activeIDs = activeDisplayIDs(), !activeIDs.isEmpty {
                internalRestoreRetryWork?.cancel()
                internalRestoreRetryWork = nil
                internalRestoreAttempts = 0
                internalRestoreGaveUp = false
                return
            }
            guard internalRestoreRetryWork == nil else { return }
        } else {
            internalRestoreRetryWork?.cancel()
            internalRestoreRetryWork = nil
            internalRestoreAttempts = 0
        }

        if delay <= 0 {
            attemptInternalRestore()
        } else {
            let work = DispatchWorkItem { [weak self] in self?.attemptInternalRestore() }
            internalRestoreRetryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    // One attempt, with the SkyLight call run off the main thread; schedules another only while under the retry limit.
    private func attemptInternalRestore() {
        internalRestoreRetryWork = nil
        guard !isAsleepOrWaking, !internalRestoreInFlight else { return }

        if let activeIDs = activeDisplayIDs() {
            guard activeIDs.isEmpty else {
                internalRestoreAttempts = 0
                internalRestoreGaveUp = false
                return
            }
        } else {
            guard isInternalDisplayOff else { return }
            logger.warning("Could not read active displays while built-in display is off; attempting restore.")
        }

        logger.warning("No active physical display detected; restoring built-in display.")
        guard let displayID = getInternalDisplayID(), let configEnabled = PrivateAPI.ConfigureDisplayEnabled else {
            logger.error("No backed-up internal display ID or private API for restore.")
            scheduleInternalRestoreRetry()
            return
        }

        // SkyLight can block for about 10 seconds before failing with 1014 while a previous reconfiguration settles.
        // Waiting on a background queue keeps the UI responsive and lets that reconfiguration finish.
        internalRestoreInFlight = true
        // Capture only what the background work needs; the main-queue hop re-binds
        // [weak self] so no mutable var is captured by the concurrently-executing closure.
        Self.internalRestoreQueue.async { [weak self] in
            guard let self else { return }
            let result = Self.configureInternalDisplayEnabled(displayID, configEnabled: configEnabled)
            DispatchQueue.main.async { [weak self] in
                self?.finishInternalRestoreAttempt(displayID: displayID, result: result)
            }
        }
    }

    private func finishInternalRestoreAttempt(displayID: CGDirectDisplayID, result: CGError) {
        internalRestoreInFlight = false
        guard result == .success else {
            logger.error("Could not complete internal display restore: \(result.rawValue)")
            scheduleInternalRestoreRetry()
            return
        }

        disabledDisplayCache.removeValue(forKey: displayID)
        finishDisplayTransitions([displayID])
        isInternalDisplayOff = false
        lastError = nil
        UserDefaults.standard.set(false, forKey: DefaultsKey.isInternalDisplayOff)
        internalRestoreAttempts = 0
        internalRestoreGaveUp = false
        ToastManager.shared.showToast(message: "Internal Display Restored")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshDisplayInfo()
        }
    }

    private func scheduleInternalRestoreRetry() {
        guard internalRestoreAttempts < 5 else {
            // Stays set so the fallback timer's single attempts neither log nor chain again.
            if !internalRestoreGaveUp {
                internalRestoreGaveUp = true
                logger.error("Giving up restoring the internal display after repeated failures.")
                lastError = Self.internalRestoreFailedMessage
                blackoutFallbackRestore()
            }
            return
        }

        internalRestoreAttempts += 1
        let delay = pow(2.0, Double(internalRestoreAttempts - 1))
        logger.warning("Internal display restore failed; retrying in \(delay, privacy: .public)s.")
        let work = DispatchWorkItem { [weak self] in self?.attemptInternalRestore() }
        internalRestoreRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Last-resort recovery when restoring the built-in display keeps failing: re-enable any
    /// connected-but-disabled external display so the user is never left with no visible
    /// display at all (the "blackout fallback" — a working external beats a blank Mac).
    private func blackoutFallbackRestore() {
        let cached = disabledDisplayCache.values.filter { !$0.isBuiltin }.map(\.id)
        let persisted = stateStore.disabledExternalIDs()
            .map { CGDirectDisplayID(truncatingIfNeeded: $0) }
        let candidates = Set(cached + persisted)
        // Only displays that are still physically connected can save the session.
        let online = candidates.filter { CGDisplayIsOnline($0) != 0 }
        guard !online.isEmpty else {
            logger.error("Blackout fallback: no connected display available to restore.")
            return
        }

        logger.warning("Blackout fallback: attempting to re-enable \(online.count) disabled external display(s).")
        let failed = Set(enableDisplaysIndividually(Array(online)))
        for id in online where !failed.contains(id) {
            disabledDisplayCache.removeValue(forKey: id)
        }
        storeRemainingExternalIDs(Array(failed))

        guard failed.count < online.count else { return }
        // At least one external came back — the restore goal is met, so clear the gave-up state.
        internalRestoreGaveUp = false
        lastError = nil
        ToastManager.shared.showToast(message: "Restored an external display")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshDisplayInfo()
        }
    }

    func forceEnableAll() {
        forceEnableFromBackup()
        var pending = Set(disabledDisplayCache.values.filter { !$0.isBuiltin }.map(\.id))
        let persisted = stateStore.disabledExternalIDs()
        pending.formUnion(persisted.map { CGDirectDisplayID(truncatingIfNeeded: $0) })

        let failed = Set(enableDisplaysIndividually(Array(pending)))
        for id in pending where !failed.contains(id) {
            disabledDisplayCache.removeValue(forKey: id)
        }
        // Only IDs that could not be re-enabled stay persisted for the next launch.
        storeRemainingExternalIDs(Array(failed))
    }

    // MARK: - Emergency

    func emergencyHardwareCheck() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isAsleepOrWaking else { return }
            // A real unplug/disable is a fresh trigger, so reset gave-up state and settle before restoring.
            self.scheduleInternalRestoreIfNeeded(
                resetGaveUp: true,
                delay: Self.emergencyRestoreSettleDelay,
                rescheduleExisting: true
            )
        }
    }

    private func performEmergencyCheck() {
        // Decides from live state only: cached flags can be stale after sleep or a missed callback.
        guard !isAsleepOrWaking else { return }
        // A retry chain already in progress covers this state. After giving up, keep trying here so the
        // built-in display returns once SkyLight settles, instead of waiting for a hardware event or Retry.
        guard internalRestoreRetryWork == nil else { return }
        attemptInternalRestore()
    }
}

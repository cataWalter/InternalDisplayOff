import SwiftUI
import AppKit

enum PopoverTab: String, CaseIterable {
    case displays = "Displays"
    case settings = "Settings"
}

private struct ContentHeightKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct PopoverView: View {
    @ObservedObject var displayManager: DisplayManager
    @ObservedObject var sceneManager: SceneManager
    @ObservedObject var launchManager = LaunchManager.shared

    @Environment(\.colorScheme) private var colorScheme

    @AppStorage(DefaultsKey.showStatusNotifications) private var showNotifications = true
    @AppStorage(DefaultsKey.rerouteBrightnessKeys) private var rerouteBrightnessKeys = false
    @AppStorage(DefaultsKey.keepScreenAwake) private var keepScreenAwake = false
    @AppStorage(DefaultsKey.quitAppsWithoutWindows) private var quitAppsWithoutWindows = false
    @AppStorage(DefaultsKey.autoQuitExclusions) private var autoQuitExclusionsRaw = ""

    @StateObject private var hotKeyRecorder = HotKeyRecorder()

    @State private var selectedTab: PopoverTab
    @State private var newAutoQuitExclusion = ""
    @State private var scrollContentHeight: CGFloat = 420
    @State private var isAccessibilityTrusted = AXIsProcessTrusted()

    // Inline scene editor (replaces blocking NSAlert modals that dismiss the transient popover)
    @State private var sceneEditorMode: SceneEditorMode?
    @State private var sceneEditorName = ""
    @FocusState private var isSceneNameFocused: Bool

    // Inline RGB/color troubleshooting drawer per display
    @State private var expandedColorGuideDisplayID: CGDirectDisplayID?

    private enum SceneEditorMode: Equatable {
        case create
        case rename(DisplayScene)

        static func == (lhs: SceneEditorMode, rhs: SceneEditorMode) -> Bool {
            switch (lhs, rhs) {
            case (.create, .create): return true
            case (.rename(let a), .rename(let b)): return a.id == b.id
            default: return false
            }
        }
    }

    init(
        displayManager: DisplayManager,
        sceneManager: SceneManager,
        initialTab: PopoverTab = .displays
    ) {
        self.displayManager = displayManager
        self.sceneManager = sceneManager
        _selectedTab = State(initialValue: initialTab)
    }

    private let popoverWidth: CGFloat = 388

    private var displays: [DisplayState] { displayManager.displays }
    private var enabledExternals: [DisplayState] { displays.filter { !$0.isBuiltin && $0.isEnabled } }
    private var hasEnabledExternal: Bool { !enabledExternals.isEmpty }
    private var hasEnabledBuiltin: Bool { displays.contains { $0.isBuiltin && $0.isEnabled } }

    private var onCount: Int {
        displays.filter {
            displayManager.displayTransitionTarget(for: $0.id) ?? $0.isEnabled
        }.count
    }

    private var allDisplaysOn: Bool {
        !displays.isEmpty && onCount == displays.count
    }

    private var allScenes: [DisplayScene] { sceneManager.userScenes }
    private var activeScene: DisplayScene? { sceneManager.matchedScene(displays: displays, among: allScenes) }
    private var canSaveScene: Bool { displays.count > 1 && !displayManager.hasDisplayTransition }
    private var autoQuitExclusions: [String] { AutoQuitManager.parseExclusions(autoQuitExclusionsRaw) }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var maxScrollHeight: CGFloat {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main
        let maxTotal = min(820, max(440, (screen?.frame.height ?? 800) - 110))
        return max(260, maxTotal - 96) // reserve header + footer
    }

    private var cardFill: Color {
        Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.50 : 0.72)
    }

    private var cardBorder: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08)
    }

    private var hairlineColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            hairline

            ScrollView(.vertical, showsIndicators: scrollContentHeight > maxScrollHeight) {
                VStack(alignment: .leading, spacing: 14) {
                    if let error = displayManager.lastError {
                        errorBanner(error)
                    }

                    if selectedTab == .displays {
                        displaysTabContent
                    } else {
                        settingsTabContent
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                    }
                )
            }
            .frame(height: min(max(scrollContentHeight, 220), maxScrollHeight))
            .onPreferenceChange(ContentHeightKey.self) { height in
                if height > 0 && abs(height - scrollContentHeight) > 1 {
                    scrollContentHeight = height
                }
            }

            hairline
            footerBar
        }
        .frame(width: popoverWidth)
        .onAppear {
            isAccessibilityTrusted = AXIsProcessTrusted()
        }
        .onChange(of: keepScreenAwake) { isEnabled in
            (NSApp.delegate as? AppDelegate)?.setKeepScreenAwake(isEnabled)
        }
        .onChange(of: rerouteBrightnessKeys) { isEnabled in
            (NSApp.delegate as? AppDelegate)?.brightnessKeyReroutingPreferenceDidChange(isEnabled)
            isAccessibilityTrusted = AXIsProcessTrusted()
        }
        .onChange(of: quitAppsWithoutWindows) { isEnabled in
            AutoQuitManager.shared.setEnabled(isEnabled)
            isAccessibilityTrusted = AXIsProcessTrusted()
        }
    }

    private var hairline: some View {
        Rectangle()
            .fill(hairlineColor)
            .frame(height: 0.5)
    }

    // MARK: - Header

    private var headerSymbolName: String {
        if displayManager.isInternalDisplayOff { return "laptopcomputer.slash" }
        return displays.count > 1 && allDisplaysOn ? "display.2" : "display"
    }

    private var headerIconTint: Color {
        if displayManager.lastError != nil { return .orange }
        return displayManager.isInternalDisplayOff ? .indigo : .accentColor
    }

    private var headerTitle: String {
        selectedTab == .displays ? "Displays" : "Settings"
    }

    private var headerSubtitle: String {
        if selectedTab == .settings {
            return "Internal Display Off · v\(appVersion)"
        }
        if displayManager.hasDisplayTransition { return "Updating displays…" }
        if displays.isEmpty { return "No displays connected" }
        let countText = allDisplaysOn
            ? (displays.count == 1 ? "1 display active" : "All \(displays.count) on")
            : "\(onCount) of \(displays.count) on"
        if let activeScene {
            return "\(activeScene.name) · \(countText)"
        }
        return countText
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(headerIconTint.opacity(colorScheme == .dark ? 0.22 : 0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(headerIconTint.opacity(0.25), lineWidth: 0.5)
                    )
                Image(systemName: selectedTab == .settings ? "gearshape.fill" : headerSymbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(headerIconTint)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(headerTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 4.5) {
                    if selectedTab == .displays {
                        Circle()
                            .fill(displayManager.hasDisplayTransition ? Color.orange : (allDisplaysOn ? Color.green : Color.accentColor))
                            .frame(width: 5.5, height: 5.5)
                    }
                    Text(headerSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            tabSwitcher
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var tabSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(PopoverTab.allCases, id: \.self) { tab in
                let isSelected = selectedTab == tab
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selectedTab = tab
                        if tab == .settings {
                            sceneEditorMode = nil
                            expandedColorGuideDisplayID = nil
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tab == .displays ? "display.2" : "gearshape")
                            .font(.system(size: 10.5, weight: .semibold))
                        if isSelected {
                            Text(tab.rawValue)
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.horizontal, isSelected ? 9 : 7)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.95 : 1.0) : Color.clear)
                            .shadow(color: isSelected ? Color.black.opacity(colorScheme == .dark ? 0.3 : 0.10) : .clear, radius: 1.5, y: 0.5)
                    )
                }
                .buttonStyle(TactilePressStyle(pressedScale: 0.96))
                .help(tab.rawValue)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
        )
    }

    // MARK: - Displays Tab

    private var displaysTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            DisplayMapView(
                displays: displays,
                transitionTargets: displayManager.displayTransitionTargets,
                onToggle: { displayManager.toggle($0) },
                onSolo: { displayManager.solo($0) }
            )

            quickActions

            section("Scenes", trailing: scenesHeaderTrailing) {
                VStack(alignment: .leading, spacing: 8) {
                    if let editorMode = sceneEditorMode {
                        inlineSceneEditor(mode: editorMode)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    SceneListView(
                        scenes: allScenes,
                        displays: displays,
                        activeSceneID: activeScene?.id,
                        canSaveScene: canSaveScene,
                        onApply: { displayManager.applySceneState($0.state, sceneName: $0.name) },
                        onSave: { beginCreateScene() },
                        onRename: { beginRenameScene($0) },
                        onDelete: { scene in
                            if case .rename(let editing) = sceneEditorMode, editing.id == scene.id {
                                sceneEditorMode = nil
                            }
                            sceneManager.delete(scene.id)
                        }
                    )
                    .disabled(displayManager.hasDisplayTransition)
                }
            }

            section("Resolution", trailing: resolutionHeaderTrailing) {
                resolutionSection
            }
        }
    }

    private func inlineSceneEditor(mode: SceneEditorMode) -> some View {
        let isRename: Bool
        let titleText: String
        let commitLabel: String
        switch mode {
        case .create:
            isRename = false
            titleText = "Save current layout as scene"
            commitLabel = "Save"
        case .rename(let scene):
            isRename = true
            titleText = "Rename \"\(scene.name)\""
            commitLabel = "Rename"
        }

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: isRename ? "pencil" : "plus.rectangle.on.rectangle")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(titleText)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer()
            }

            HStack(spacing: 6) {
                TextField("Scene name", text: $sceneEditorName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .focused($isSceneNameFocused)
                    .onSubmit { commitSceneEditor() }

                Button("Cancel") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        sceneEditorMode = nil
                    }
                }
                .controlSize(.small)

                Button(commitLabel) {
                    commitSceneEditor()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(sceneEditorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.13 : 0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 0.75)
        )
    }

    private var quickActions: some View {
        HStack(spacing: 8) {
            if !allDisplaysOn && !displays.isEmpty {
                ActionPillButton(
                    title: "All Displays On",
                    systemImage: "checkmark.circle.fill",
                    isProminent: true,
                    isDisabled: displayManager.hasDisplayTransition
                ) {
                    displayManager.enableAll()
                }
            } else if hasEnabledBuiltin && hasEnabledExternal {
                ActionPillButton(
                    title: "Built-in Off",
                    systemImage: "laptopcomputer.slash",
                    isProminent: true,
                    isDisabled: displayManager.hasDisplayTransition
                ) {
                    displayManager.disableInternalDisplay()
                }
            } else {
                ActionPillButton(
                    title: "All Displays On",
                    systemImage: "checkmark.circle",
                    isProminent: false,
                    isDisabled: true
                ) {}
            }

            ActionPillButton(
                title: "Save Scene",
                systemImage: "plus.rectangle.on.rectangle",
                isProminent: false,
                isDisabled: !canSaveScene
            ) {
                beginCreateScene()
            }
        }
    }

    @ViewBuilder
    private var scenesHeaderTrailing: some View {
        if !allScenes.isEmpty {
            Text("\(allScenes.count)")
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
    }

    @ViewBuilder
    private var resolutionHeaderTrailing: some View {
        if hasEnabledExternal && displayManager.isResolutionManagedExternally {
            HStack(spacing: 3) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 9.5))
                Text("BetterDisplay")
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
    }

    // MARK: - Error Banner

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            Text(error)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if error == DisplayManager.internalRestoreFailedMessage {
                Button("Retry") { displayManager.retryInternalRestore() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button {
                displayManager.lastError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75)
        )
    }

    // MARK: - Section & Card Helpers

    private func section<Content: View, Trailing: View>(
        _ title: String,
        trailing: Trailing,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center) {
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                Spacer()
                trailing
            }
            .padding(.horizontal, 2)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        section(title, trailing: EmptyView(), content: content)
    }

    private func groupedCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 0.75)
        )
    }

    // MARK: - Resolution

    @ViewBuilder
    private var resolutionSection: some View {
        if !hasEnabledExternal {
            HStack(spacing: 10) {
                Image(systemName: "display")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("Connect an external display to choose a resolution or HiDPI mode.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardFill))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 0.75))
        } else {
            groupedCard {
                ForEach(Array(enabledExternals.enumerated()), id: \.element.id) { index, display in
                    if index > 0 {
                        hairline.padding(.leading, 44)
                    }
                    resolutionRow(for: display)
                }
            }
        }
    }

    private func resolutionRow(for display: DisplayState) -> some View {
        let grouped = displayManager.availableDisplayModes(for: display.id)
        let modeInfo = displayManager.currentDisplayModeInfo(for: display.id)
        let isManaged = displayManager.isResolutionManagedExternally
        let firstMode = grouped.hiDPI.first ?? grouped.standard.first ?? grouped.zoomed.first
        let hardwareID = firstMode.map {
            String(format: "%04X:%04X", $0.vendorID, $0.productID)
        } ?? String(format: "%04X:%04X", CGDisplayVendorNumber(display.id), CGDisplayModelNumber(display.id))

        let isGuideExpanded = expandedColorGuideDisplayID == display.id

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12))
                    Image(systemName: "display")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(display.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 4.5) {
                        if let modeInfo {
                            if modeInfo.isHiDPI {
                                Text("HiDPI")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.teal)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.teal.opacity(colorScheme == .dark ? 0.22 : 0.14)))
                            }
                            let details = ["\(modeInfo.pixelWidth)×\(modeInfo.pixelHeight)", modeInfo.refreshLabel].compactMap { $0 }.joined(separator: " · ")
                            Text(details)
                                .font(.system(size: 10))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        } else {
                            Text("Mode unavailable")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 4)

                Menu {
                    if grouped.isEmpty {
                        Text("No display modes available")
                    } else {
                        if !grouped.hiDPI.isEmpty {
                            Section("HiDPI (2×)") {
                                ForEach(grouped.hiDPI) { mode in
                                    modeButton(for: display, mode: mode)
                                }
                            }
                        }
                        if !grouped.standard.isEmpty {
                            Section("Standard (1×)") {
                                ForEach(grouped.standard) { mode in
                                    modeButton(for: display, mode: mode)
                                }
                            }
                        }
                        if !grouped.zoomed.isEmpty {
                            Menu("More (Zoomed)") {
                                ForEach(grouped.zoomed) { mode in
                                    modeButton(for: display, mode: mode)
                                }
                            }
                        }
                    }
                } label: {
                    Text(modeInfo?.shortResolution ?? "Mode")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .padding(.leading, 8)
                .padding(.trailing, 19)
                .padding(.vertical, 4)
                .overlay(alignment: .trailing) {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 7)
                        .allowsHitTesting(false)
                }
                .background(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.10), lineWidth: 0.6)
                )
                .fixedSize()
                .disabled(grouped.isEmpty || isManaged || displayManager.hasDisplayTransition)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        expandedColorGuideDisplayID = isGuideExpanded ? nil : display.id
                    }
                } label: {
                    Image(systemName: isGuideExpanded ? "questionmark.circle.fill" : "questionmark.circle")
                        .font(.system(size: 12.5))
                        .foregroundStyle(isGuideExpanded ? Color.accentColor : Color.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("RGB and YCbCr troubleshooting")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)

            if isGuideExpanded {
                inlineColorGuide(for: display, hardwareID: hardwareID)
                    .transition(.opacity)
            }
        }
    }

    private func inlineColorGuide(for display: DisplayState, hardwareID: String) -> some View {
        let currentMode = displayManager.currentDisplayModeDescription(for: display.id) ?? "Unavailable"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("RGB / YCbCr Output Guide")
                    .font(.system(size: 10.5, weight: .semibold))
                Spacer()
                Button("Copy Info") {
                    let info = "\(display.name)\nHardware ID: \(hardwareID)\nCurrent mode: \(currentMode)"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(info, forType: .string)
                    ToastManager.shared.showToast(message: "Copied display info", type: .info)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Text("ID \(hardwareID) · \(currentMode)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            VStack(alignment: .leading, spacing: 3) {
                Text("1. Set Input Color Format to RGB in the monitor's OSD menu.")
                Text("2. Test a direct USB-C to DisplayPort cable (bypassing hubs).")
                Text("3. If direct works cleanly, the hub's EDID/link negotiation is responsible.")
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.03))
        .overlay(alignment: .top) { hairline }
    }

    private func modeButton(for display: DisplayState, mode: DisplayResolutionMode) -> some View {
        Button {
            switch displayManager.applyDisplayMode(for: display.id, mode: mode) {
            case .success:
                let suffix = mode.isHiDPI ? " HiDPI" : ""
                ToastManager.shared.showToast(message: "\(display.name): \(mode.pointWidth) × \(mode.pointHeight)\(suffix)")
            case .failure(let error):
                displayManager.lastError = error.localizedDescription
            }
        } label: {
            if mode.isCurrent {
                Label(mode.title, systemImage: "checkmark")
            } else {
                Text(mode.title)
            }
        }
        .disabled(mode.isCurrent)
    }

    // MARK: - Settings Tab

    private var settingsTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Display Behavior") {
                groupedCard {
                    settingRow(
                        icon: "laptopcomputer.and.arrow.down",
                        tint: .indigo,
                        title: "Auto Mode",
                        subtitle: "Turn off built-in when an external connects",
                        isOn: $displayManager.autoMode
                    )
                    hairline.padding(.leading, 44)
                    settingRow(
                        icon: "sun.max.fill",
                        tint: .orange,
                        title: "Reroute Brightness Keys",
                        subtitle: "F1 and F2 adjust external display brightness",
                        isOn: $rerouteBrightnessKeys
                    )
                    if rerouteBrightnessKeys && !isAccessibilityTrusted {
                        accessibilityNoticeBar
                    }
                    hairline.padding(.leading, 44)
                    settingRow(
                        icon: "cup.and.saucer.fill",
                        tint: Color(red: 0.85, green: 0.52, blue: 0.06),
                        title: "Keep Screen Awake",
                        subtitle: "Prevent display and system from sleeping",
                        isOn: $keepScreenAwake
                    )
                }
            }

            section("General") {
                groupedCard {
                    settingRow(
                        icon: "arrow.up.right.circle.fill",
                        tint: .blue,
                        title: "Launch at Login",
                        subtitle: "Start automatically when you log in",
                        isOn: $launchManager.isLaunchAtLoginEnabled
                    )
                    hairline.padding(.leading, 44)
                    settingRow(
                        icon: "bell.badge.fill",
                        tint: .teal,
                        title: "Status Notifications",
                        subtitle: "Show a HUD pill after display changes",
                        isOn: $showNotifications
                    )
                    hairline.padding(.leading, 44)
                    hotKeyRecorderRow
                }
            }

            section("Window Management") {
                groupedCard {
                    settingRow(
                        icon: "xmark.app.fill",
                        tint: .pink,
                        title: "Quit Apps Without Windows",
                        subtitle: "Quit an app 30s after its last window closes",
                        isOn: $quitAppsWithoutWindows
                    )
                    if quitAppsWithoutWindows {
                        hairline
                        autoQuitExclusionsView
                    }
                }
            }
        }
    }

    private func settingRow(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(tint.opacity(colorScheme == .dark ? 0.24 : 0.15))
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8.5)
    }

    // MARK: - Configurable Toggle Shortcut

    private var hotKeyRecorderRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(Color.purple.opacity(colorScheme == .dark ? 0.24 : 0.15))
                    Image(systemName: "keyboard")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.purple)
                }
                .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Toggle Shortcut")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("Global hotkey for turning the built-in display on/off")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 6)

                Button {
                    hotKeyRecorder.toggleRecording()
                } label: {
                    Text(hotKeyRecorder.isRecording ? "Press keys…" : hotKeyRecorder.display)
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if hotKeyRecorder.isRecording {
                Text("Press the new shortcut now — Esc to cancel.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 34)
            } else if let message = hotKeyRecorder.validationMessage {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .padding(.leading, 34)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8.5)
    }

    private var accessibilityNoticeBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
            Text("Requires Accessibility permission")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.orange)
            Spacer()
            Button("Open Settings") {
                openAccessibilitySettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.13 : 0.09))
    }

    private var availableRunningAppsToExclude: [(bundleID: String, name: String, icon: NSImage)] {
        let excluded = Set(autoQuitExclusions + ["com.apple.finder"])
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .compactMap { app in
                guard let bundleID = app.bundleIdentifier, !excluded.contains(bundleID) else { return nil }
                let name = app.localizedName ?? bundleID
                let icon = app.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
                return (bundleID, name, icon)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var autoQuitExclusionsView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !isAccessibilityTrusted {
                accessibilityNoticeBar
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            HStack {
                Text("PROTECTED APPS")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.4)
                    .foregroundStyle(.secondary)
                Spacer()
                let running = availableRunningAppsToExclude
                if !running.isEmpty {
                    Menu {
                        ForEach(running, id: \.bundleID) { app in
                            Button {
                                addExclusionBundleID(app.bundleID)
                            } label: {
                                Text(app.name)
                            }
                        }
                    } label: {
                        Label("Add Running App", systemImage: "plus")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            // Finder is always protected
            excludedAppRow(bundleID: "com.apple.finder", isLocked: true)

            ForEach(autoQuitExclusions, id: \.self) { bundleID in
                excludedAppRow(bundleID: bundleID, isLocked: false)
            }

            HStack(spacing: 6) {
                TextField("Bundle ID, e.g. com.apple.Safari", text: $newAutoQuitExclusion)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .onSubmit(addAutoQuitExclusion)
                Button("Add", action: addAutoQuitExclusion)
                    .controlSize(.small)
                    .disabled(newAutoQuitExclusion.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.02))
    }

    private func excludedAppRow(bundleID: String, isLocked: Bool) -> some View {
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let appName = appURL.flatMap { FileManager.default.displayName(atPath: $0.path) }
            .map { $0.replacingOccurrences(of: ".app", with: "") }
        let appIcon: NSImage? = appURL.map { NSWorkspace.shared.icon(forFile: $0.path) }

        return HStack(spacing: 7) {
            if let appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
            }

            VStack(alignment: .leading, spacing: 0) {
                Text(appName ?? bundleID)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                if appName != nil {
                    Text(bundleID)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if isLocked {
                HStack(spacing: 3) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9))
                    Text("Always")
                        .font(.system(size: 10))
                }
                .foregroundStyle(.secondary)
            } else {
                Button {
                    saveAutoQuitExclusions(autoQuitExclusions.filter { $0 != bundleID })
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove exclusion")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.035))
        )
    }

    private func addAutoQuitExclusion() {
        let bundleID = newAutoQuitExclusion.trimmingCharacters(in: .whitespaces)
        guard !bundleID.isEmpty else { return }
        addExclusionBundleID(bundleID)
        newAutoQuitExclusion = ""
    }

    private func addExclusionBundleID(_ bundleID: String) {
        var list = autoQuitExclusions
        if !list.contains(bundleID) { list.append(bundleID) }
        saveAutoQuitExclusions(list)
    }

    private func saveAutoQuitExclusions(_ list: [String]) {
        autoQuitExclusionsRaw = list.joined(separator: ",")
    }

    private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 6) {
            FooterQuickToggle(
                title: "Auto",
                systemImage: "laptopcomputer.and.arrow.down",
                isActive: displayManager.autoMode,
                activeColor: .indigo
            ) {
                displayManager.autoMode.toggle()
            }
            .help("Auto Mode: turn off built-in when an external connects")

            FooterQuickToggle(
                title: "Awake",
                systemImage: "cup.and.saucer.fill",
                isActive: keepScreenAwake,
                activeColor: Color(red: 0.85, green: 0.52, blue: 0.06)
            ) {
                keepScreenAwake.toggle()
            }
            .help("Keep Screen Awake: prevent display and system sleep")

            Spacer()

            FooterActionButton(title: "Restart", systemImage: "arrow.clockwise") {
                (NSApp.delegate as? AppDelegate)?.restartApplication()
            }
            .help("Restart App (⌘⇧R)")

            FooterActionButton(title: "Quit", systemImage: "power", isDestructive: true) {
                NSApp.terminate(nil)
            }
            .help("Quit InternalDisplayOff")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
    }

    // MARK: - Inline Scene Editor Actions

    private func beginCreateScene() {
        sceneEditorName = "Custom \(sceneManager.userScenes.count + 1)"
        withAnimation(.easeInOut(duration: 0.16)) {
            sceneEditorMode = .create
        }
        DispatchQueue.main.async { isSceneNameFocused = true }
    }

    private func beginRenameScene(_ scene: DisplayScene) {
        sceneEditorName = scene.name
        withAnimation(.easeInOut(duration: 0.16)) {
            sceneEditorMode = .rename(scene)
        }
        DispatchQueue.main.async { isSceneNameFocused = true }
    }

    private func commitSceneEditor() {
        let name = sceneEditorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let mode = sceneEditorMode else { return }
        switch mode {
        case .create:
            let state = Dictionary(uniqueKeysWithValues: displays.map { (String($0.id), $0.isEnabled) })
            let scene = DisplayScene(id: "user-\(UUID().uuidString)", name: name, state: state)
            sceneManager.save(scene)
            ToastManager.shared.showToast(message: "Saved scene \"\(name)\"")
        case .rename(let scene):
            if name != scene.name {
                sceneManager.rename(scene.id, to: name)
                ToastManager.shared.showToast(message: "Renamed to \"\(name)\"")
            }
        }
        withAnimation(.easeInOut(duration: 0.16)) {
            sceneEditorMode = nil
        }
    }
}

// MARK: - Reusable Button Components

private struct FooterQuickToggle: View {
    let title: String
    let systemImage: String
    let isActive: Bool
    let activeColor: Color
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
            }
            .foregroundStyle(isActive ? activeColor : (isHovering ? Color.primary : Color.secondary))
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(
                        isActive
                            ? activeColor.opacity(colorScheme == .dark ? 0.20 : 0.13)
                            : (isHovering ? Color.primary.opacity(0.07) : Color.clear)
                    )
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isActive ? activeColor.opacity(0.35) : Color.primary.opacity(isHovering ? 0.10 : 0),
                        lineWidth: 0.5
                    )
            )
        }
        .buttonStyle(TactilePressStyle(pressedScale: 0.96))
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }
}

private struct ActionPillButton: View {
    let title: String
    let systemImage: String
    let isProminent: Bool
    let isDisabled: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    private var background: Color {
        if isProminent {
            return Color.accentColor.opacity(isDisabled ? 0.35 : (isHovering ? 0.92 : 1.0))
        }
        return Color(nsColor: .controlBackgroundColor).opacity(
            isDisabled ? 0.35 : (isHovering ? (colorScheme == .dark ? 0.85 : 0.95) : (colorScheme == .dark ? 0.55 : 0.78))
        )
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isProminent ? Color.white : (isDisabled ? Color.secondary : Color.primary))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7.5)
            .padding(.horizontal, 10)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(
                        isProminent
                            ? Color.white.opacity(0.18)
                            : Color.primary.opacity(isHovering && !isDisabled ? 0.16 : 0.10),
                        lineWidth: 0.75
                    )
            )
            .shadow(color: isProminent && !isDisabled ? Color.accentColor.opacity(0.25) : .clear, radius: 4, y: 1.5)
        }
        .buttonStyle(TactilePressStyle(pressedScale: 0.98))
        .disabled(isDisabled)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }
}

private struct FooterActionButton: View {
    let title: String
    let systemImage: String
    var isDestructive: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(isHovering ? (isDestructive ? Color.red : Color.primary) : Color.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(isHovering ? (isDestructive ? Color.red.opacity(0.10) : Color.primary.opacity(0.07)) : Color.clear)
            )
        }
        .buttonStyle(TactilePressStyle(pressedScale: 0.96))
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }
}

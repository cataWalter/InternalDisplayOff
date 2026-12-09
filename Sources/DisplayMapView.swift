import SwiftUI

struct DisplayMapView: View {
    let displays: [DisplayState]
    let transitionTargets: [CGDirectDisplayID: Bool]
    let onToggle: (CGDirectDisplayID) -> Void
    let onSolo: (CGDirectDisplayID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredDisplayID: CGDirectDisplayID?

    private func isProjectedOn(_ display: DisplayState) -> Bool {
        transitionTargets[display.id] ?? display.isEnabled
    }

    private var projectedOnCount: Int {
        displays.filter(isProjectedOn).count
    }

    private var isAnyTransitioning: Bool {
        !transitionTargets.isEmpty
    }

    private var hasBuiltinDisplay: Bool {
        displays.contains(where: \.isBuiltin)
    }

    private var primaryDisplayID: CGDirectDisplayID? {
        if let originMain = displays.first(where: { isProjectedOn($0) && $0.frame.origin == .zero }) {
            return originMain.id
        }
        return displays.first(where: isProjectedOn)?.id
    }

    private var hintText: String {
        if isAnyTransitioning {
            return "Applying display configuration…"
        }
        if let hoveredID = hoveredDisplayID,
           let hovered = displays.first(where: { $0.id == hoveredID }) {
            let projectedOn = isProjectedOn(hovered)
            let canToggle = transitionTargets[hovered.id] == nil && (!projectedOn || projectedOnCount > 1)
            if !canToggle && projectedOn {
                return "\(hovered.name) is the only active display"
            }
            let verb = projectedOn ? "turn off" : "turn on"
            if displays.count > 1 {
                return "Click to \(verb) \(hovered.name) · Right-click to solo"
            }
            return "Click to \(verb) \(hovered.name)"
        }
        if displays.count <= 1 {
            return "Connect an external display to toggle screens"
        }
        return "Click a display to toggle · Right-click to solo"
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    canvasBackground

                    if displays.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "display.trianglebadge.exclamationmark")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            Text("No displays detected")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let rects = computeTileRects(in: geo.size)
                        ForEach(displays) { display in
                            let rect = rects[display.id] ?? CGRect(x: geo.size.width / 2 - 44, y: geo.size.height / 2 - 28, width: 88, height: 56)
                            let projectedOn = isProjectedOn(display)
                            let isPending = transitionTargets[display.id] != nil
                            let canToggle = !isPending && !isAnyTransitioning && (!projectedOn || projectedOnCount > 1)
                            let canSolo = !isAnyTransitioning && displays.count > 1 && !(projectedOn && projectedOnCount == 1)

                            DisplayTile(
                                display: display,
                                tileSize: rect.size,
                                isEnabled: projectedOn,
                                isPrimary: display.id == primaryDisplayID,
                                isPending: isPending,
                                canToggle: canToggle,
                                canSolo: canSolo,
                                onHoverChanged: { hovering in
                                    if hovering {
                                        hoveredDisplayID = display.id
                                    } else if hoveredDisplayID == display.id {
                                        hoveredDisplayID = nil
                                    }
                                },
                                onToggle: { onToggle(display.id) },
                                onSolo: { onSolo(display.id) }
                            )
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                        }
                    }
                }
            }
            .frame(height: 176)

            // Contextual footer bar
            HStack(spacing: 6) {
                Text(hintText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if hasBuiltinDisplay {
                    KeyCapBadge("⌃⌘D")
                        .help("Toggle built-in display")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.03))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.07))
                    .frame(height: 0.5)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.09), lineWidth: 0.75)
        )
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: transitionTargets)
        .animation(.easeOut(duration: 0.16), value: hoveredDisplayID)
    }

    private var canvasBackground: some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color.black.opacity(0.28), Color.black.opacity(0.16)]
                    : [Color.primary.opacity(0.055), Color.primary.opacity(0.025)],
                startPoint: .top,
                endPoint: .bottom
            )

            // Static dot-grid background — drawn once per layout, zero animation overhead.
            Canvas { context, size in
                let step: CGFloat = 14
                let dotSize: CGFloat = 1.25
                let dotColor = Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.07)
                var y: CGFloat = step / 2
                while y < size.height {
                    var x: CGFloat = step / 2
                    while x < size.width {
                        context.fill(
                            Path(ellipseIn: CGRect(x: x, y: y, width: dotSize, height: dotSize)),
                            with: .color(dotColor)
                        )
                        x += step
                    }
                    y += step
                }
            }
        }
    }

    // Places each display using its real arrangement. AppKit y-up is converted to SwiftUI y-down.
    // Disabled placeholders with zero frames are positioned beside real displays so tiles never overlap.
    private func computeTileRects(in size: CGSize) -> [CGDirectDisplayID: CGRect] {
        guard !displays.isEmpty else { return [:] }

        let positioned = displays.filter { $0.frame != .zero }
        let realBounds = positioned.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        let fallbackWidth = realBounds.isNull ? 1440 : max(900, min(1512, realBounds.width * 0.55))
        let fallbackHeight = fallbackWidth * 0.64

        var effectiveFrames: [CGDirectDisplayID: CGRect] = [:]
        var nextExternalOffsetX: CGFloat = 0

        for display in displays {
            if display.frame != .zero {
                effectiveFrames[display.id] = display.frame
            } else if !realBounds.isNull {
                if display.isBuiltin {
                    // Place disabled built-in display centered directly below the external monitors.
                    let x = realBounds.midX - fallbackWidth / 2
                    let y = realBounds.minY - fallbackHeight - 80
                    effectiveFrames[display.id] = CGRect(x: x, y: y, width: fallbackWidth, height: fallbackHeight)
                } else {
                    let x = realBounds.maxX + 80 + nextExternalOffsetX
                    let y = realBounds.midY - fallbackHeight / 2
                    effectiveFrames[display.id] = CGRect(x: x, y: y, width: fallbackWidth, height: fallbackHeight)
                    nextExternalOffsetX += fallbackWidth + 80
                }
            } else {
                effectiveFrames[display.id] = CGRect(x: nextExternalOffsetX, y: 0, width: fallbackWidth, height: fallbackHeight)
                nextExternalOffsetX += fallbackWidth + 80
            }
        }

        var occupiedFrames = displays
            .filter(isProjectedOn)
            .compactMap { effectiveFrames[$0.id] }
        for display in displays where !isProjectedOn(display) {
            guard let frame = effectiveFrames[display.id] else { continue }
            if occupiedFrames.contains(where: { $0.intersects(frame) }) {
                let occupiedBounds = occupiedFrames.reduce(CGRect.null) { $0.union($1) }
                let separatedFrame = CGRect(
                    x: occupiedBounds.midX - frame.width / 2,
                    y: occupiedBounds.minY - frame.height - 80,
                    width: frame.width,
                    height: frame.height
                )
                effectiveFrames[display.id] = separatedFrame
                occupiedFrames.append(separatedFrame)
            } else {
                occupiedFrames.append(frame)
            }
        }

        let inset: CGFloat = 14
        let area = CGRect(x: inset, y: inset, width: size.width - inset * 2, height: size.height - inset * 2)
        let bounds = effectiveFrames.values.reduce(CGRect.null) { $0.union($1) }
        guard bounds.width > 0, bounds.height > 0, area.width > 0, area.height > 0 else { return [:] }

        let scale = min(area.width / bounds.width, area.height / bounds.height) * 0.92
        let scaledSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let originX = area.midX - scaledSize.width / 2
        let originY = area.midY - scaledSize.height / 2

        let gap: CGFloat = displays.count > 1 ? 2.5 : 0
        var result: [CGDirectDisplayID: CGRect] = [:]
        for display in displays {
            guard let frame = effectiveFrames[display.id] else { continue }
            let rawW = max(frame.width * scale, 56)
            let rawH = max(frame.height * scale, 38)
            let x = originX + (frame.minX - bounds.minX) * scale
            let y = originY + (bounds.maxY - frame.maxY) * scale
            result[display.id] = CGRect(
                x: x + gap / 2,
                y: y + gap / 2,
                width: max(rawW - gap, 48),
                height: max(rawH - gap, 32)
            )
        }

        var occupiedTileRects = displays
            .filter(isProjectedOn)
            .compactMap { result[$0.id] }
        for display in displays where !isProjectedOn(display) {
            guard let rect = result[display.id] else { continue }
            if occupiedTileRects.contains(where: { $0.intersects(rect) }) {
                let occupiedBounds = occupiedTileRects.reduce(CGRect.null) { $0.union($1) }
                let separatedRect = CGRect(
                    x: occupiedBounds.midX - rect.width / 2,
                    y: occupiedBounds.maxY + 12,
                    width: rect.width,
                    height: rect.height
                )
                result[display.id] = separatedRect
                occupiedTileRects.append(separatedRect)
            } else {
                occupiedTileRects.append(rect)
            }
        }

        let tileBounds = result.values.reduce(CGRect.null) { $0.union($1) }
        let fitScale = min(1, area.width / tileBounds.width, area.height / tileBounds.height)
        let fittedOrigin = CGPoint(
            x: area.midX - tileBounds.midX * fitScale,
            y: area.midY - tileBounds.midY * fitScale
        )
        return result.mapValues { rect in
            CGRect(
                x: fittedOrigin.x + rect.minX * fitScale,
                y: fittedOrigin.y + rect.minY * fitScale,
                width: rect.width * fitScale,
                height: rect.height * fitScale
            )
        }
    }
}

private struct DisplayTile: View {
    let display: DisplayState
    let tileSize: CGSize
    let isEnabled: Bool
    let isPrimary: Bool
    let isPending: Bool
    let canToggle: Bool
    let canSolo: Bool
    let onHoverChanged: (Bool) -> Void
    let onToggle: () -> Void
    let onSolo: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    private var isCompact: Bool { tileSize.height < 64 || tileSize.width < 88 }

    private var statusText: String {
        if isPending { return isEnabled ? "Turning on…" : "Turning off…" }
        if !canToggle && isEnabled { return "Last display" }
        if !isEnabled { return isHovering && canToggle ? "Turn on" : "Off" }
        if isHovering && canToggle { return "Turn off" }
        if display.resolution.width > 0 && display.resolution.height > 0 && tileSize.width >= 96 {
            let res = "\(Int(display.resolution.width))×\(Int(display.resolution.height))"
            if display.physicalSizeInches > 0 && tileSize.width >= 132 {
                return "\(display.sizeLabel) · \(res)"
            }
            return res
        }
        return display.isBuiltin ? "Built-in" : "On"
    }

    private var activeGradient: LinearGradient {
        if display.isBuiltin {
            let top = colorScheme == .dark
                ? Color(red: 0.25, green: 0.34, blue: 0.74).opacity(isHovering && canToggle ? 0.68 : 0.54)
                : Color(red: 0.26, green: 0.44, blue: 0.90).opacity(isHovering && canToggle ? 0.36 : 0.26)
            let mid = colorScheme == .dark
                ? Color(red: 0.17, green: 0.26, blue: 0.58).opacity(isHovering && canToggle ? 0.62 : 0.48)
                : Color(red: 0.18, green: 0.36, blue: 0.82).opacity(isHovering && canToggle ? 0.28 : 0.20)
            let bottom = colorScheme == .dark
                ? Color(red: 0.11, green: 0.18, blue: 0.42).opacity(isHovering && canToggle ? 0.58 : 0.44)
                : Color(red: 0.14, green: 0.30, blue: 0.72).opacity(isHovering && canToggle ? 0.24 : 0.16)
            return LinearGradient(colors: [top, mid, bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
        } else {
            let top = colorScheme == .dark
                ? Color(red: 0.16, green: 0.48, blue: 0.88).opacity(isHovering && canToggle ? 0.66 : 0.52)
                : Color(red: 0.10, green: 0.50, blue: 0.96).opacity(isHovering && canToggle ? 0.35 : 0.25)
            let mid = colorScheme == .dark
                ? Color(red: 0.12, green: 0.36, blue: 0.72).opacity(isHovering && canToggle ? 0.60 : 0.46)
                : Color(red: 0.09, green: 0.40, blue: 0.84).opacity(isHovering && canToggle ? 0.27 : 0.19)
            let bottom = colorScheme == .dark
                ? Color(red: 0.09, green: 0.24, blue: 0.52).opacity(isHovering && canToggle ? 0.56 : 0.42)
                : Color(red: 0.08, green: 0.32, blue: 0.72).opacity(isHovering && canToggle ? 0.22 : 0.15)
            return LinearGradient(colors: [top, mid, bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private var offBackground: Color {
        if colorScheme == .dark {
            return Color.white.opacity(isHovering && canToggle ? 0.085 : 0.038)
        } else {
            return Color.black.opacity(isHovering && canToggle ? 0.075 : 0.04)
        }
    }

    private var borderColor: Color {
        if isPending { return Color.accentColor }
        if isEnabled {
            return isHovering && canToggle
                ? Color.accentColor
                : Color.accentColor.opacity(colorScheme == .dark ? 0.78 : 0.65)
        }
        return isHovering && canToggle
            ? Color.accentColor.opacity(0.75)
            : Color.secondary.opacity(0.38)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7.5, style: .continuous)
        Button(action: onToggle) {
            ZStack {
                // Screen surface
                if isEnabled {
                    shape.fill(activeGradient)
                    // Subtle glass specular highlight
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(colorScheme == .dark ? 0.14 : 0.32), .clear],
                            startPoint: .topLeading,
                            endPoint: .center
                        )
                    )
                } else {
                    shape.fill(offBackground)
                }

                // Primary display menu bar strip (like macOS System Settings -> Displays)
                if isEnabled && isPrimary {
                    VStack(spacing: 0) {
                        HStack(spacing: 2) {
                            Capsule()
                                .fill(Color.white.opacity(colorScheme == .dark ? 0.32 : 0.65))
                                .frame(width: 7, height: 1.8)
                            Spacer()
                            HStack(spacing: 1.5) {
                                Circle().fill(Color.white.opacity(colorScheme == .dark ? 0.30 : 0.60)).frame(width: 1.8, height: 1.8)
                                Capsule().fill(Color.white.opacity(colorScheme == .dark ? 0.30 : 0.60)).frame(width: 6, height: 1.8)
                            }
                        }
                        .padding(.horizontal, 5)
                        .frame(height: 5)
                        .background(Color.white.opacity(colorScheme == .dark ? 0.18 : 0.50))
                        Spacer()
                    }
                    .clipShape(shape)
                }

                // Subtle MacBook notch + chin cue on built-in displays
                if display.isBuiltin && tileSize.width >= 74 {
                    VStack(spacing: 0) {
                        UnevenTopNotch()
                            .fill(Color.black.opacity(isEnabled ? (colorScheme == .dark ? 0.55 : 0.32) : (colorScheme == .dark ? 0.35 : 0.18)))
                            .frame(width: 16, height: 3.5)
                        Spacer()
                        Rectangle()
                            .fill(Color.primary.opacity(isEnabled ? (colorScheme == .dark ? 0.16 : 0.12) : (colorScheme == .dark ? 0.08 : 0.06)))
                            .frame(height: 2.5)
                    }
                    .clipShape(shape)
                }

                // Top-right live indicator dot (only when enabled or transitioning — keeps off tiles calm)
                if isEnabled || isPending {
                    VStack {
                        HStack {
                            Spacer()
                            if isPending {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                            } else {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 5.5, height: 5.5)
                                    .shadow(color: Color.green.opacity(0.6), radius: 2.5)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.white.opacity(0.5), lineWidth: 0.75)
                                    )
                            }
                        }
                        Spacer()
                    }
                    .padding(.top, isEnabled && isPrimary ? 8 : 6)
                    .padding(.trailing, 6)
                }

                // Center monitor metadata
                VStack(spacing: isCompact ? 1.5 : 3) {
                    Image(systemName: isHovering && canToggle ? "power" : (display.isBuiltin ? "laptopcomputer" : "display"))
                        .font(.system(size: isCompact ? 10 : 12, weight: .semibold))
                        .foregroundStyle(isHovering && canToggle ? (isEnabled ? Color.orange : Color.accentColor) : (isEnabled ? Color.primary : Color.secondary))

                    Text(display.name)
                        .font(.system(size: isCompact ? 9.5 : 10.5, weight: .semibold))
                        .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)

                    Text(statusText)
                        .font(.system(size: isCompact ? 8.5 : 9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(
                            isHovering && canToggle
                                ? (isEnabled ? Color.orange : Color.accentColor)
                                : Color.secondary
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .padding(.horizontal, 8)
                .padding(.top, isEnabled && isPrimary ? 7 : 4)
                .padding(.bottom, display.isBuiltin ? 6 : 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(shape)
            .overlay(
                shape.strokeBorder(
                    borderColor,
                    style: StrokeStyle(
                        lineWidth: isPending ? 1.75 : (isHovering && canToggle ? 1.5 : 1.0),
                        dash: isEnabled ? [] : [4, 3]
                    )
                )
            )
            .shadow(
                color: Color.black.opacity(isEnabled ? (isHovering && canToggle ? 0.24 : 0.13) : 0),
                radius: isHovering && canToggle ? 5.5 : 2.5,
                y: isHovering && canToggle ? 2 : 1
            )
            .scaleEffect(isHovering && canToggle ? 1.018 : 1.0)
        }
        .buttonStyle(TactilePressStyle(pressedScale: 0.975))
        .disabled(!canToggle)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
            onHoverChanged(hovering)
        }
        .contextMenu {
            if canToggle {
                Button {
                    onToggle()
                } label: {
                    Label(isEnabled ? "Turn Off \(display.name)" : "Turn On \(display.name)", systemImage: "power")
                }
            }
            if canSolo {
                Button {
                    onSolo()
                } label: {
                    Label("Solo This Display", systemImage: "scope")
                }
            }
        }
        .help(isPending ? "Display change in progress" : (isEnabled ? (canToggle ? "Click to turn off \(display.name)" : "At least one display must stay on") : "Click to turn on \(display.name)"))
        .accessibilityLabel(display.name)
        .accessibilityValue(statusText)
        .accessibilityHint(isPending ? "Change in progress" : (canToggle ? "Toggle display" : "Unavailable"))
    }
}

private struct UnevenTopNotch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(rect.height, 2.5)
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

struct TactilePressStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.98

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

struct KeyCapBadge: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
    }
}

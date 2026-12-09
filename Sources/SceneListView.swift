import SwiftUI

struct SceneListView: View {
    let scenes: [DisplayScene]
    let displays: [DisplayState]
    let activeSceneID: String?
    let canSaveScene: Bool
    let onApply: (DisplayScene) -> Void
    let onSave: () -> Void
    let onRename: (DisplayScene) -> Void
    let onDelete: (DisplayScene) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if scenes.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text("Save a layout to switch displays in one click.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                if canSaveScene {
                    Button("Save") { onSave() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.50 : 0.72))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08), lineWidth: 0.75)
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(scenes) { scene in
                            SceneChip(
                                scene: scene,
                                displays: displays,
                                isActive: scene.id == activeSceneID,
                                onApply: { onApply(scene) },
                                onRename: { onRename(scene) },
                                onDelete: { onDelete(scene) }
                            )
                            .id(scene.id)
                        }
                    }
                    .padding(.vertical, 1.5)
                    .padding(.leading, 1.5)
                    .padding(.trailing, scenes.count >= 3 ? 16 : 1.5)
                }
                .mask(
                    HStack(spacing: 0) {
                        Color.black
                        if scenes.count >= 3 {
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 18)
                        }
                    }
                )
                .onChange(of: scenes.map(\.id)) { ids in
                    guard let last = ids.last else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(last, anchor: .trailing)
                    }
                }
            }
        }
    }
}

private struct SceneChip: View {
    let scene: DisplayScene
    let displays: [DisplayState]
    let isActive: Bool
    let onApply: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    private var chipBackground: Color {
        if isActive {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.26 : 0.16)
        }
        if isHovering {
            return Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08)
        }
        return Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.55 : 0.78)
    }

    private var chipBorder: Color {
        if isActive {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.75 : 0.65)
        }
        return Color.primary.opacity(isHovering ? 0.18 : (colorScheme == .dark ? 0.11 : 0.09))
    }

    var body: some View {
        Button(action: onApply) {
            HStack(spacing: 6) {
                HStack(spacing: 2.5) {
                    ForEach(displays) { display in
                        let enabledInScene = scene.state[String(display.id)] == true
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(enabledInScene ? (isActive ? Color.accentColor : Color.primary.opacity(0.8)) : Color.clear)
                            .overlay(
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .strokeBorder(
                                        enabledInScene
                                            ? (isActive ? Color.accentColor : Color.primary.opacity(0.8))
                                            : Color.secondary.opacity(0.45),
                                        lineWidth: 0.8
                                    )
                            )
                            .frame(width: display.isBuiltin ? 6 : 8, height: display.isBuiltin ? 5.5 : 7)
                    }
                }

                Text(scene.name)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                    .lineLimit(1)

                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(chipBackground))
            .overlay(Capsule().strokeBorder(chipBorder, lineWidth: isActive ? 1.0 : 0.75))
        }
        .buttonStyle(TactilePressStyle(pressedScale: 0.97))
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
        .contextMenu {
            Button {
                onApply()
            } label: {
                Label("Apply Scene", systemImage: "checkmark.circle")
            }
            Button {
                onRename()
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete Scene", systemImage: "trash")
            }
        }
    }
}

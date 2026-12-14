import SwiftUI

/// Remote controls a different machine. Returning from it keeps the local task intact.
private struct RemoteTaskButton: View {
    let openRemote: () -> Void

    var body: some View {
        Button(action: openRemote) {
            Label("Remote", systemImage: "desktopcomputer")
        }
        .accessibilityHint("Control BitMatch on a Mac")
    }
}

struct TabletTaskStrip: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let openRemote: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                strip
                strip.labelStyle(.titleOnly)
            }
            MobileTaskMenu(coordinator: coordinator, openRemote: openRemote)
        }
    }

    private var strip: some View {
        HStack(spacing: 2) {
            ForEach(AppMode.allCases) { mode in
                let selected = coordinator.currentMode == mode
                Button {
                    coordinator.switchMode(to: mode)
                } label: {
                    Label(mode.shortTitle, systemImage: mode.systemImage)
                }
                .foregroundStyle(selected || !coordinator.isModeSwitchLocked ? .primary : .secondary)
                .background(RoundedRectangle(cornerRadius: 9)
                    .fill(selected ? Color.primary.opacity(0.12) : .clear))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Divider()
            RemoteTaskButton(openRemote: openRemote)
                .foregroundStyle(coordinator.isModeSwitchLocked ? .secondary : .primary)
        }
        .buttonStyle(ModeRowStyle())
        .font(.subheadline.weight(.semibold))
        .fixedSize()
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
        .disabled(coordinator.isModeSwitchLocked)
    }
}

struct MobileTaskMenu: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let openRemote: () -> Void

    var body: some View {
        if coordinator.isModeSwitchLocked {
            title.accessibilityAddTraits(.isHeader)
        } else {
            Menu {
                // Inline keeps all four choices one tap from the title.
                Picker("Task", selection: Binding(
                    get: { coordinator.currentMode },
                    set: { coordinator.switchMode(to: $0) }
                )) {
                    ForEach(AppMode.allCases) { mode in
                        Label(mode.shortTitle, systemImage: mode.systemImage).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                RemoteTaskButton(openRemote: openRemote)
            } label: {
                HStack(spacing: 5) {
                    title
                    Image(systemName: "chevron.down.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityIdentifier("taskMenu")
            .accessibilityLabel(coordinator.currentMode.shortTitle)
            .accessibilityHint("Choose a task")
            .accessibilityAddTraits(.isHeader)
        }
    }

    private var title: some View {
        Text(coordinator.currentMode.shortTitle)
            .font(.headline)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }
}

private struct ModeRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

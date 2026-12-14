import SwiftUI

/// The same four destinations appear in every window. Remote controls a
/// different machine and never replaces the current local workflow.
private struct TaskButtons: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let openRemote: () -> Void
    var close: (() -> Void)? = nil

    var body: some View {
        ForEach(AppMode.allCases) { mode in
            let selected = coordinator.currentMode == mode
            Button {
                close?()
                coordinator.switchMode(to: mode)
            } label: {
                if close != nil {
                    HStack(spacing: 4) {
                        Label(mode.shortTitle, systemImage: mode.systemImage)
                        Spacer(minLength: 4)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.subheadline.bold())
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                    }
                } else {
                    Label(mode.shortTitle, systemImage: mode.systemImage)
                }
            }
            .foregroundStyle(selected || !coordinator.isModeSwitchLocked ? .primary : .secondary)
            .background(RoundedRectangle(cornerRadius: 9)
                .fill(selected ? Color.primary.opacity(0.12) : .clear))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        Divider()
        Button {
            close?()
            openRemote()
        } label: {
            Label("Remote", systemImage: "desktopcomputer")
        }
        .foregroundStyle(coordinator.isModeSwitchLocked ? .secondary : .primary)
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
            TaskButtons(coordinator: coordinator, openRemote: openRemote)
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
    var iconOnly = false

    var body: some View {
        Menu {
            TaskButtons(coordinator: coordinator, openRemote: openRemote)
        } label: {
            if iconOnly {
                Image(systemName: "square.grid.2x2")
            } else {
                HStack(spacing: 6) {
                    Text(coordinator.currentMode.shortTitle)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.bold))
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
        .disabled(coordinator.isModeSwitchLocked)
        .accessibilityIdentifier("taskMenu")
        .accessibilityLabel("Tasks")
        .accessibilityValue(coordinator.currentMode.shortTitle)
    }
}

struct PhoneTaskDrawer: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let openRemote: () -> Void
    let close: () -> Void
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("BitMatch")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close tasks")
            }
            .padding(.leading, 10)
            ScrollView {
                VStack(spacing: 6) {
                    TaskButtons(coordinator: coordinator, openRemote: openRemote, close: close)
                }
                .labelStyle(DrawerLabelStyle())
                .buttonStyle(ModeRowStyle(expand: true))
                .font(.body.weight(.semibold))
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(16)
        .background(.regularMaterial, ignoresSafeAreaEdges: .all)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
            let distance = value.translation.width * (layoutDirection == .leftToRight ? -1 : 1)
            if distance > 55 && distance > abs(value.translation.height) { close() }
        })
    }
}

/// Keep task names aligned. At accessibility sizes, give them the icon column too.
private struct DrawerLabelStyle: LabelStyle {
    @Environment(\.dynamicTypeSize) private var typeSize

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 10) {
            if !typeSize.isAccessibilitySize {
                configuration.icon.frame(width: 24)
            }
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ModeRowStyle: ButtonStyle {
    var expand = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: expand ? .infinity : nil, minHeight: expand ? 50 : 44, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

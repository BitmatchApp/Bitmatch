// HeaderTabsView.swift - Top navigation tabs component for iPad
import SwiftUI

/// Remote controls a different machine. It lives beside the local tasks,
/// outside the engine's AppMode, so returning preserves the local workflow.
struct AdaptiveModeNavigation: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let presentation: AdaptiveNavigationPresentation
    let openRemote: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var remoteButton: some View {
        Button(action: openRemote) {
            Label("Remote", systemImage: "desktopcomputer")
        }
        .accessibilityHint("Control BitMatch on a Mac")
    }

    var body: some View {
        switch presentation {
        case .toolbar where !typeSize.isAccessibilitySize:
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 2) {
                    ForEach(AppMode.allCases, id: \.self) { mode in
                        Button {
                            coordinator.switchMode(to: mode)
                        } label: {
                            Label(mode.shortTitle, systemImage: mode.systemImage)
                        }
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(coordinator.currentMode == mode ? Color.primary.opacity(0.12) : .clear))
                        .accessibilityAddTraits(coordinator.currentMode == mode ? .isSelected : [])
                    }
                    Divider().frame(height: 24).padding(.horizontal, 4)
                    remoteButton
                }
                .buttonStyle(ModeRowStyle())
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: true, vertical: false)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                .disabled(coordinator.isModeSwitchLocked)
                taskMenu
            }
        case .sidebar where !typeSize.isAccessibilitySize:
            sidebar
        default:
            taskMenu
        }
    }

    private var taskMenu: some View {
        // The task is the screen's title, and the title is the menu. A
        // "MODE" caption here read as the same thing as Setup's
        // One-time / Project choice below it.
        HStack(spacing: 8) {
            Menu {
                ForEach(AppMode.allCases, id: \.self) { mode in
                    Button {
                        coordinator.switchMode(to: mode)
                    } label: {
                        Label(mode.shortTitle, systemImage: mode.systemImage)
                    }
                }
                Divider()
                remoteButton
            } label: {
                HStack(spacing: 6) {
                    Text(coordinator.currentMode.shortTitle)
                        .font(.title2.weight(.bold))
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Decision C-2: no mode switch while anything runs.
            .disabled(coordinator.isModeSwitchLocked)
            .accessibilityIdentifier("taskMenu")
            .accessibilityLabel("Task")
            .accessibilityValue(coordinator.currentMode.shortTitle)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("BITMATCH")
                .font(.system(size: 11, weight: .bold))
                .tracking(1)
                .foregroundStyle(.secondary)
                .padding(.bottom, 8)
            ForEach(AppMode.allCases, id: \.self) { mode in
                Button {
                    coordinator.switchMode(to: mode)
                } label: {
                    Label(mode.shortTitle, systemImage: mode.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(coordinator.currentMode == mode ? .primary : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(RoundedRectangle(cornerRadius: 9).fill(coordinator.currentMode == mode ? Color.primary.opacity(0.12) : .clear))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(coordinator.currentMode == mode ? .isSelected : [])
            }
            Divider().padding(.vertical, 3)
            remoteButton
                .buttonStyle(ModeRowStyle(expand: true))
                .font(.subheadline.weight(.semibold))
        }
        .disabled(coordinator.isModeSwitchLocked)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("navigation.sidebar")
    }
}

private struct ModeRowStyle: ButtonStyle {
    var expand = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10)
            .frame(maxWidth: expand ? .infinity : nil, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

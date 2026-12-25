import SwiftUI
import BitMatchEngine

/// How a card's folder gets its name, shown by example, on Mac, iPad and
/// iPhone.
struct FolderNameSection: View {
    @ObservedObject var coordinator: SharedAppCoordinator

    private var naming: CameraLabelSettings { coordinator.cameraLabelSettings }
    private var lock: String? { coordinator.settingsLock(.folderName) }

    var body: some View {
        Section {
            Group {
                choices
                if naming.folderNameStyle != .ownFolder {
                    Picker(SettingsText.joinWith, selection: $coordinator.cameraLabelSettings.separator.onlyChanges) {
                        ForEach(CameraLabelSettings.Separator.allCases, id: \.self) { separator in
                            Text(separator.spokenName.capitalized).tag(separator)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            .disabled(lock != nil)
            Text(FolderNameExample.withoutLabel(naming.folderNameStyle))
                .font(.settingsHelp).foregroundStyle(.secondary)
        } header: {
            Text(SettingsText.folderName)
        } footer: {
            Text(lock ?? SettingsText.folderNameHelp).font(.settingsHelp)
        }
    }

    private func choose(_ style: FolderNameStyle) {
        // Every assignment is saved, so only a real change may happen.
        guard style != naming.folderNameStyle else { return }
        coordinator.cameraLabelSettings.folderNameStyle = style
    }

    @ViewBuilder private var choices: some View {
        #if os(macOS)
        HStack(alignment: .top, spacing: 10) {
            ForEach(FolderNameStyle.allCases, id: \.self) { style in
                Button { choose(style) } label: { tile(style) }
                    .buttonStyle(.plain)
                    .choice(style, naming)
            }
        }
        #else
        ForEach(FolderNameStyle.allCases, id: \.self) { style in
            Button { choose(style) } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(FolderNameExample.text(style, separator: naming.separator)).foregroundStyle(.primary)
                        Text(style.title).font(.settingsHelp).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if style == naming.folderNameStyle {
                        Image(systemName: "checkmark").foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .choice(style, naming)
        }
        #endif
    }

    #if os(macOS)
    private func tile(_ style: FolderNameStyle) -> some View {
        let isChosen = style == naming.folderNameStyle
        return VStack(spacing: 6) {
            Image(systemName: "folder.fill").font(.title2).foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            Text(FolderNameExample.text(style, separator: naming.separator))
                .font(.callout.weight(.medium))
            Text(style.title).font(.settingsHelp).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.quaternary.opacity(isChosen ? 0.6 : 0.25), in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Radius.control)
            .strokeBorder(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2))
        .contentShape(Rectangle())
    }
    #endif
}

private extension View {
    func choice(_ style: FolderNameStyle, _ naming: CameraLabelSettings) -> some View {
        accessibilityLabel(FolderNameExample.spoken(style, separator: naming.separator))
            // Voice Control listens for the words on screen.
            .accessibilityInputLabels([style.title, FolderNameExample.text(style, separator: naming.separator)])
            .accessibilityAddTraits(style == naming.folderNameStyle ? .isSelected : [])
    }
}

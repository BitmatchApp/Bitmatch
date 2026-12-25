import SwiftUI
import BitMatchEngine

/// How a copy is checked, with a picture of what the chosen mode reads, on
/// Mac, iPad and iPhone.
struct CheckingSection: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    /// One height for both symbols, so that the words under them line up.
    #if os(macOS)
    @ScaledMetric(relativeTo: .title) private var symbolHeight: CGFloat = 28
    #else
    @ScaledMetric(relativeTo: .title) private var symbolHeight: CGFloat = 36
    #endif

    private var mode: VerificationMode { coordinator.verificationMode }

    var body: some View {
        let picture = VerificationPicture.make(for: mode)
        Section {
            drawing(picture)
            VStack(alignment: .leading, spacing: 6) {
                Picker(SettingsText.verification, selection: $coordinator.verificationMode.onlyChanges) {
                    ForEach(VerificationMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
                .accessibilityValue(VerificationPicture.spokenChoice(mode))
                if let line = picture.line { note(line) }
            }
            DisclosureGroup(SettingsText.technicalDetails) { note(mode.description) }
            SettingsToggle(title: SettingsText.ascMHL, helper: TransferOptionsPresentation.ascMHLFootnote(for: mode),
                           isLocked: !TransferOptionsPresentation.ascMHLEnabled(for: mode),
                           isOn: $coordinator.generateASCMHL.onlyChanges)
        } header: {
            Text(SettingsText.checking)
        } footer: {
            Text(coordinator.editingSetupTransferID == nil ? SettingsText.checkingHelp : SettingsText.choicesDuringEdit)
                .font(.settingsHelp)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.settingsHelp).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func drawing(_ picture: VerificationPicture) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                side("sdcard.fill", SettingsText.card, picture.card)
                Image(systemName: "arrow.right").foregroundStyle(.secondary).frame(height: symbolHeight)
                side("externaldrive.fill", SettingsText.eachBackup, picture.backup)
            }
            if picture.isWarning {
                WarningLabel(text: picture.caption).font(.settingsHelp)
            } else {
                note(picture.caption)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(picture.spoken)
    }

    private func side(_ symbol: String, _ title: String, _ reads: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.title).foregroundStyle(.tint).frame(height: symbolHeight)
            Text(title).font(.callout.weight(.medium))
            Text(reads).font(.settingsHelp).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
    }
}

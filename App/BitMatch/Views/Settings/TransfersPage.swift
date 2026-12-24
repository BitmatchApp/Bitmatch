import SwiftUI
import BitMatchEngine

/// Everything here decides whether a card can be called safe to erase, or how
/// fast it goes.
struct TransfersPage: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject private var generalSettings: GeneralSettings
    /// The ParaShoot status looks only while somebody can see it.
    let isVisible: Bool
    let openSheet: (PreferencesWindow.Sheet) -> Void

    init(coordinator: SharedAppCoordinator, isVisible: Bool, openSheet: @escaping (PreferencesWindow.Sheet) -> Void) {
        self.coordinator = coordinator
        _generalSettings = ObservedObject(wrappedValue: coordinator.generalSettings)
        self.isVisible = isVisible
        self.openSheet = openSheet
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Mode") {
                    Picker("Mode", selection: $coordinator.verificationMode.onlyChanges) {
                        ForEach(VerificationMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                Text(coordinator.verificationMode.description)
                    .foregroundStyle(.secondary)
                if coordinator.verificationMode == .quick {
                    Label("Quick mode does not check file contents.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(ResultStatusTone.warning.color)
                }
            } header: {
                Text("Verification")
            }

            Section("Handoff") {
                ASCMHLPreferenceToggle(shared: coordinator)
            }
            HiddenFilesSection(coordinator: coordinator)
            afterSafe
            TransferWorkersSection(settings: generalSettings)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }

    private var afterSafe: some View {
        Section(SettingsText.afterSafe) {
            Picker(SettingsText.then, selection: $generalSettings.verifiedCardAction.onlyChanges) {
                Text(SettingsText.leaveConnected).tag(GeneralSettings.VerifiedCardAction.none)
                Text(SettingsText.ejectIt).tag(GeneralSettings.VerifiedCardAction.eject)
                Text(SettingsText.sendToParaShoot).tag(GeneralSettings.VerifiedCardAction.paraShoot)
            }
            .pickerStyle(.menu)
            .accessibilityLabel(SettingsText.afterSafe)
            .disabled(coordinator.settingsLock(.afterSafe) != nil)
            if let reason = coordinator.settingsLock(.afterSafe) { note(reason) }
            switch generalSettings.verifiedCardAction {
            case .none: EmptyView()
            case .eject: note(SettingsText.ejectHelp)
            case .paraShoot:
                ParaShootReceiverStatus(isVisible: isVisible)
                note(SettingsText.paraShootHelp)
            }
            Button("Set Up ParaShoot…") { openSheet(.paraShoot) }
                .buttonStyle(.link)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// The same ASC MHL setting iOS Settings shows, bound to the shared coordinator.
private struct ASCMHLPreferenceToggle: View {
    @ObservedObject var shared: SharedAppCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("ASC MHL handoff record", isOn: $shared.generateASCMHL)
                .toggleStyle(.switch)
                .disabled(!TransferOptionsPresentation.ascMHLEnabled(for: shared.verificationMode))
            Text(TransferOptionsPresentation.ascMHLFootnote(for: shared.verificationMode))
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }
}

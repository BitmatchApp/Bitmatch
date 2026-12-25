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
            CheckingSection(coordinator: coordinator)
            HiddenFilesSection(coordinator: coordinator)
            afterSafe
            SpeedSection(settings: generalSettings, mode: coordinator.speedMode)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }

    private var afterSafe: some View {
        Section(SettingsText.afterSafe) {
            VStack(alignment: .leading, spacing: 6) {
                action
                if let reason = coordinator.settingsLock(.afterSafe) { note(reason) }
                switch generalSettings.verifiedCardAction {
                case .none: EmptyView()
                case .eject: note(SettingsText.ejectHelp)
                case .paraShoot: note(SettingsText.paraShootHelp)
                }
            }
            if generalSettings.verifiedCardAction == .paraShoot { ParaShootReceiverStatus(isVisible: isVisible) }
            Button("Set Up ParaShoot…") { openSheet(.paraShoot) }
        }
    }

    private var action: some View {
        Picker(SettingsText.then, selection: $generalSettings.verifiedCardAction.onlyChanges) {
            Text(SettingsText.leaveConnected).tag(GeneralSettings.VerifiedCardAction.none)
            Text(SettingsText.ejectIt).tag(GeneralSettings.VerifiedCardAction.eject)
            Text(SettingsText.sendToParaShoot).tag(GeneralSettings.VerifiedCardAction.paraShoot)
        }
        .pickerStyle(.menu)
        .accessibilityLabel(SettingsText.afterSafe)
        .accessibilityInputLabels([SettingsText.then, SettingsText.afterSafe])
        .disabled(coordinator.settingsLock(.afterSafe) != nil)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.settingsHelp).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

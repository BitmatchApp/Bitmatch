import SwiftUI
import BitMatchEngine

/// How fast BitMatch copies and checks, on Mac, iPad and iPhone. Automatic is
/// the default; the engine decides from the storage it finds at the start of
/// each run. The guide explains the rest.
struct SpeedSection: View {
    @ObservedObject var settings: GeneralSettings
    /// `SharedAppCoordinator.speedMode`, not just the mode in Setup.
    let mode: VerificationMode
    /// Choosing Custom saves nothing until one of its values changes.
    @State private var showsCustom = false

    var body: some View {
        Section(SettingsText.speed) {
            VStack(alignment: .leading, spacing: 6) {
                Picker(SettingsText.copySpeed, selection: Binding(
                    get: { showsCustom || settings.usesCustomSpeed },
                    set: { custom in
                        showsCustom = custom
                        if !custom { settings.useAutomaticSpeed() }
                    })) {
                    Text(SettingsText.automaticSpeed).tag(false)
                    Text(SettingsText.customSpeed).tag(true)
                }
                .pickerStyle(.menu)
                Text(SettingsText.speedHelp).font(.settingsHelp).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsCustom || settings.usesCustomSpeed {
                if SpeedChoice.showsCheckWhileCopying(mode) {
                    SettingsToggle(title: SettingsText.checkWhileCopying, helper: SettingsText.checkWhileCopyingHelp,
                                   isOn: $settings.verifyWhileCopying.onlyChanges)
                }
                workers(SettingsText.filesCopied, $settings.copyWorkers, settings.copyWorkerChoices)
                if SpeedChoice.showsFilesChecked(mode, checksWhileCopying: settings.verifyWhileCopying) {
                    workers(SettingsText.filesChecked, $settings.verifyWorkers, settings.verifyWorkerChoices)
                }
            }
        }
    }

    private func workers(_ title: String, _ value: Binding<Int>, _ choices: [Int]) -> some View {
        Picker(title, selection: value.onlyChanges) {
            ForEach(choices, id: \.self) { Text(GeneralSettingsPresentation.workerChoice($0)).tag($0) }
        }
        .pickerStyle(.menu)
    }
}

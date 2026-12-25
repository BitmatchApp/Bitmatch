import SwiftUI

struct GeneralPage: View {
    let coordinator: SharedAppCoordinator
    @ObservedObject private var generalSettings: GeneralSettings
    @ObservedObject var updater: UpdaterController
    let openSheet: (PreferencesWindow.Sheet) -> Void

    init(coordinator: SharedAppCoordinator, updater: UpdaterController,
         openSheet: @escaping (PreferencesWindow.Sheet) -> Void) {
        self.coordinator = coordinator
        _generalSettings = ObservedObject(wrappedValue: coordinator.generalSettings)
        self.updater = updater
        self.openSheet = openSheet
    }

    var body: some View {
        Form {
            NotifySection(coordinator: coordinator)
            Section(SettingsText.sound) {
                SettingsToggle(title: SettingsText.playSounds, helper: SettingsText.playSoundsHelp,
                               isOn: $generalSettings.playSounds)
            }
            Section("Updates") {
                Toggle(
                    "Check for updates automatically",
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: updater.setAutomaticallyChecksForUpdates
                    )
                )
                LabeledContent(SettingsText.version(Bundle.main.infoDictionary)) {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
                if updater.transferIsRunning {
                    Text(SettingsText.checkNowLock).font(.settingsHelp).foregroundStyle(.secondary)
                }
            }
            TransferSettingsSection(coordinator: coordinator)
            Section(SettingsText.crashes) {
                LocalCrashEvidenceSettingView(settings: generalSettings)
            }
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            Section { ExperimentsRow { openSheet(.experiments) } }
            #endif
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }
}

#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
private struct ExperimentsRow: View {
    @ObservedObject private var preferences = ExperimentPreferences.shared
    let open: () -> Void

    var body: some View {
        LabeledContent("Experiments") {
            HStack(spacing: 10) {
                Text(SettingsText.experiments(count: preferences.enabled.count)).foregroundStyle(.secondary)
                Button("Open…", action: open)
            }
        }
    }
}

struct ExperimentsSettingsSheet: View {
    var preferences: ExperimentPreferences = .shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView { ExperimentSettingsPane(preferences: preferences) }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 580, height: 600)
        .background(SheetAllowsLogOut())
        .onExitCommand { dismiss() }
        .onAppear { preferences.markSeen() }
    }
}
#endif

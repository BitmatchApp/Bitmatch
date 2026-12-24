import SwiftUI
import BitMatchEngine

struct CardsPage: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject private var generalSettings: GeneralSettings
    let cameraAutoSource: MacCameraAutoSourceController
    @ObservedObject var volumeAccess: MacVolumeAccessModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(coordinator: SharedAppCoordinator, cameraAutoSource: MacCameraAutoSourceController,
         volumeAccess: MacVolumeAccessModel) {
        self.coordinator = coordinator
        _generalSettings = ObservedObject(wrappedValue: coordinator.generalSettings)
        self.cameraAutoSource = cameraAutoSource
        self.volumeAccess = volumeAccess
    }

    var body: some View {
        Form {
            Section {
                Picker("Label position", selection: $coordinator.cameraLabelSettings.position.onlyChanges) {
                    ForEach(CameraLabelSettings.LabelPosition.allCases, id: \.self) { position in
                        Text(position.rawValue).tag(position)
                    }
                }
                Picker("Separator", selection: $coordinator.cameraLabelSettings.separator.onlyChanges) {
                    ForEach(CameraLabelSettings.Separator.allCases, id: \.self) { separator in
                        Text(separator.displayName).tag(separator)
                    }
                }
                Toggle("Auto-number if folder exists", isOn: $coordinator.cameraLabelSettings.autoNumber)
                Toggle("Group files by camera type in subfolders", isOn: $coordinator.cameraLabelSettings.groupByCamera)
            } header: {
                Text("Folder naming")
            } footer: {
                Text(coordinator.settingsLock(.folderName) ?? "These settings apply to camera labels on every transfer.")
            }
            .disabled(coordinator.settingsLock(.folderName) != nil)

            Section(GeneralSettingsPresentation.queueSection) {
                Toggle(GeneralSettingsPresentation.queueCardsAutomatically, isOn: $generalSettings.queueNewCardsAutomatically)
            }

            Section {
                Toggle("Detect camera cards automatically", isOn: $coordinator.reportSettings.enableAutoCameraDetection)
                    .onChange(of: coordinator.reportSettings.enableAutoCameraDetection) { _, newValue in
                        cameraAutoSource.toggleCameraDetection(newValue)
                    }
            } header: {
                Text("Camera cards")
            } footer: {
                Text(coordinator.settingsLock(.pluggedInCard)
                     ?? "Recognizes RED, ARRI, Blackmagic, Sony, Canon, Panasonic, GoPro, DJI, and Fujifilm cards.")
            }
            .disabled(coordinator.settingsLock(.pluggedInCard) != nil)

            if coordinator.reportSettings.enableAutoCameraDetection {
                Section("When detected") {
                    Toggle("Use as source", isOn: $coordinator.reportSettings.autoPopulateSource)
                        .help("Sets a detected camera card as the source")
                }
                .disabled(coordinator.settingsLock(.pluggedInCard) != nil)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: coordinator.reportSettings.enableAutoCameraDetection)
    }
}

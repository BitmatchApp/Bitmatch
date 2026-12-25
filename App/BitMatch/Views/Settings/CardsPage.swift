import SwiftUI
import BitMatchEngine

struct CardsPage: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject private var generalSettings: GeneralSettings
    let cameraAutoSource: MacCameraAutoSourceController
    @ObservedObject var volumeAccess: MacVolumeAccessModel
    @State private var accessRefusal: String?

    init(coordinator: SharedAppCoordinator, cameraAutoSource: MacCameraAutoSourceController,
         volumeAccess: MacVolumeAccessModel) {
        self.coordinator = coordinator
        _generalSettings = ObservedObject(wrappedValue: coordinator.generalSettings)
        self.cameraAutoSource = cameraAutoSource
        self.volumeAccess = volumeAccess
    }

    var body: some View {
        Form {
            pluggedIn
            FolderNameSection(coordinator: coordinator)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }

    private var pluggedIn: some View {
        Section(SettingsText.pluggedIn) {
            let lock = coordinator.settingsLock(.pluggedInCard)
            // Never `.onChange`: an edit fills in the queued card's values, and
            // that must not stop the watching.
            SettingsToggle(title: SettingsText.chooseCard, helper: SettingsText.chooseCardHelp, isLocked: lock != nil,
                           isOn: Binding(get: { coordinator.reportSettings.choosesPluggedInCard },
                                         set: { cameraAutoSource.setChoosesPluggedInCard($0) }))
            if let lock { Text(lock).font(.settingsHelp).foregroundStyle(.secondary) }
            SettingsToggle(title: SettingsText.queueCards, helper: SettingsText.queueCardsHelp,
                           isOn: $generalSettings.queueNewCardsAutomatically.onlyChanges)
            if Self.asksForAccess(needsDriveAccess: volumeAccess.needsDriveAccess,
                                  choosesCard: coordinator.reportSettings.choosesPluggedInCard,
                                  queuesCards: generalSettings.queueNewCardsAutomatically) {
                VStack(alignment: .leading, spacing: 8) {
                    WarningLabel(text: SettingsText.cardsNeedAccess)
                    Button(SettingsText.allowAccess) {
                        accessRefusal = nil
                        volumeAccess.requestVolumeAccess(explain: { accessRefusal = $0 })
                    }
                    if let accessRefusal { Text(accessRefusal).font(.settingsHelp).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Only somebody who wants plugged-in cards noticed is asked.
    static func asksForAccess(needsDriveAccess: Bool, choosesCard: Bool, queuesCards: Bool) -> Bool {
        needsDriveAccess && (choosesCard || queuesCards)
    }
}

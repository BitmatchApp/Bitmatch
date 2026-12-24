import SwiftUI

/// Which hidden Mac files stay on the card, on Mac, iPad and iPhone.
struct HiddenFilesSection: View {
    @ObservedObject var coordinator: SharedAppCoordinator

    var body: some View {
        // During a copy both are off for the same reason, said once.
        let copying = coordinator.settingsLock(.finderFiles)
        let companion = coordinator.settingsLock(.companionFiles)
        Section {
            AppleDoubleSelectionView(review: coordinator.appleDoubleSelection, isLocked: companion != nil)
            if copying == nil, let companion {
                Text(companion).font(.footnote).foregroundStyle(.secondary)
            }
            FinderViewFilesSettingView(settings: coordinator.generalSettings, isLocked: copying != nil)
        } header: {
            Text(SettingsText.hiddenFiles)
        } footer: {
            if let copying { Text(copying) }
        }
    }
}

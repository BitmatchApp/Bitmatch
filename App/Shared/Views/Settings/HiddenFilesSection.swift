import SwiftUI

/// Which hidden Mac files stay on the card, on Mac, iPad and iPhone.
struct HiddenFilesSection: View {
    @ObservedObject var coordinator: SharedAppCoordinator

    var body: some View {
        // Both are off for the same reason, said once.
        let lock = coordinator.settingsLock(.hiddenFiles)
        Section {
            AppleDoubleSelectionView(review: coordinator.appleDoubleSelection, isLocked: lock != nil)
            FinderViewFilesSettingView(settings: coordinator.generalSettings, isLocked: lock != nil)
        } header: {
            Text(SettingsText.hiddenFiles)
        } footer: {
            if let lock { Text(lock).font(.settingsHelp) }
        }
    }
}

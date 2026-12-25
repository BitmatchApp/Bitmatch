import SwiftUI

/// Beside the switch for “._” companion files, on Mac, iPad and iPhone. The
/// engine leaves out only a `.DS_Store` it proves holds view settings; any
/// other file is copied and verified as before.
struct FinderViewFilesSettingView: View {
    @ObservedObject var settings: GeneralSettings
    var isLocked = false

    var body: some View {
        SettingsToggle(
            title: SettingsText.finderFiles, helper: SettingsText.finderFilesHelp,
            consequence: settings.skipFinderViewFiles ? nil : SettingsText.finderFilesOff,
            warns: true, isLocked: isLocked, isOn: $settings.skipFinderViewFiles
        )
    }
}

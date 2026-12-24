import SwiftUI

/// The switch for “._” companion files, on every platform. The list of the
/// files left out of the chosen card stays available here.
struct AppleDoubleSelectionView: View {
    @ObservedObject var review: AppleDoubleReviewModel
    var isLocked = false

    var body: some View {
        SettingsToggle(
            title: SettingsText.companionFiles, helper: SettingsText.companionFilesHelp,
            consequence: review.enabled ? SettingsText.companionFilesOn : SettingsText.companionFilesOff,
            warns: review.leavesOutFilesOfChosenCard, isLocked: isLocked, isOn: $review.enabled
        )
        if review.enabled, let paths = review.paths, !paths.isEmpty {
            DisclosureGroup(SettingsText.leftOut(paths.count)) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(paths, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 160)
            }
        }
    }
}

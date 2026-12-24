import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

struct FolderNameStyleTests {
    private let card = URL(fileURLWithPath: "/Volumes/A001")

    private var everySetup: [CameraLabelSettings] {
        ["", "  ", "A-Cam", "A/B"].flatMap { label in
            CameraLabelSettings.LabelPosition.allCases.flatMap { position in
                CameraLabelSettings.Separator.allCases.flatMap { separator in
                    [false, true].map {
                        CameraLabelSettings(label: label, position: position, separator: separator, groupByCamera: $0)
                    }
                }
            }
        }
    }

    private func folder(_ settings: CameraLabelSettings) -> [String] {
        SafetyValidator.destinationRootComponents(source: card, settings: settings)
    }

    /// Nobody's folder names change until they choose something else.
    /// Plant: drop the `guard newValue != folderNameStyle`, and let
    /// `.ownFolder` set the position.
    @Test func choosingWhatIsShownChangesNothing() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for before in everySetup {
            var after = before
            after.folderNameStyle = before.folderNameStyle
            #expect(try encoder.encode(after) == encoder.encode(before))
        }
    }

    /// Plant: in the setter, swap `.prefix` and `.suffix`.
    @Test func aStyleMakesTheFolderTheOldSwitchesMade() {
        for before in everySetup {
            for (style, position, groups) in [(FolderNameStyle.labelFirst, CameraLabelSettings.LabelPosition.prefix, false),
                                              (.labelLast, .suffix, false), (.ownFolder, before.position, true)] {
                var chosen = before
                chosen.folderNameStyle = style
                var byHand = before
                byHand.position = position
                byHand.groupByCamera = groups
                #expect(folder(chosen) == folder(byHand))
                #expect(chosen.folderNameStyle == style)
            }
        }
    }

    /// Plant: let `.ownFolder` also set the position.
    @Test func aFolderForEachLabelKeepsPositionAndSeparator() {
        var settings = CameraLabelSettings(position: .suffix, separator: .dot)
        settings.folderNameStyle = .ownFolder
        #expect(settings.position == .suffix && settings.separator == .dot)
    }

    /// Plant: write the example by hand instead of asking the engine; "A/B" differs.
    @Test func theExamplesAreRealFolders() {
        #expect(FolderNameExample.text(.labelFirst, separator: .underscore) == "A-Cam_A001")
        #expect(FolderNameExample.text(.labelLast, separator: .underscore) == "A001_A-Cam")
        #expect(FolderNameExample.text(.ownFolder, separator: .underscore) == "A-Cam / A001")
        #expect(FolderNameExample.text(.labelFirst, separator: .underscore, label: "A/B") == "A_B_A001")
        #expect(FolderNameExample.text(.labelFirst, separator: .underscore, label: "") == "A001")
        #expect(FolderNameExample.text(.ownFolder, separator: .underscore, label: "") == "Camera / A001")
        #expect(FolderNameExample.withoutLabel(.labelLast) == "With no label, the folder is A001.")
        #expect(FolderNameExample.withoutLabel(.ownFolder) == "With no label, the card goes in a folder called Camera.")
        #expect(FolderNameExample.spoken(.labelFirst, separator: .underscore) == "Label first. Example: A-Cam underscore A001")
        #expect(FolderNameExample.spoken(.labelLast, separator: .dash) == "Label last. Example: A001 dash A-Cam")
        #expect(FolderNameExample.spoken(.ownFolder, separator: .dot) == "A folder for each label. Example: A-Cam, then A001")
    }
}

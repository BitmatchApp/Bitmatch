import Foundation
import BitMatchEngine

/// How a card's folder on each backup gets its name. One choice over two
/// saved values, position and grouping.
enum FolderNameStyle: CaseIterable, Sendable {
    case labelFirst, labelLast, ownFolder

    init(position: CameraLabelSettings.LabelPosition, groupByCamera: Bool) {
        self = groupByCamera ? .ownFolder : (position == .prefix ? .labelFirst : .labelLast)
    }

    var title: String {
        switch self {
        case .labelFirst: "Label first"
        case .labelLast: "Label last"
        case .ownFolder: "A folder for each label"
        }
    }
}

extension CameraLabelSettings {
    var folderNameStyle: FolderNameStyle {
        get { FolderNameStyle(position: position, groupByCamera: groupByCamera) }
        set {
            guard newValue != folderNameStyle else { return }
            groupByCamera = newValue == .ownFolder
            // The position means nothing for a folder of its own, and stays.
            if newValue != .ownFolder { position = newValue == .labelFirst ? .prefix : .suffix }
        }
    }
}

extension CameraLabelSettings.Separator {
    var spokenName: String {
        switch self {
        case .underscore: "underscore"
        case .dash: "dash"
        case .dot: "dot"
        case .space: "space"
        }
    }
}

enum FolderNameExample {
    static let label = "A-Cam"
    static let card = "A001"

    /// Made by the engine from fresh settings, so it can't drift from the
    /// real folder.
    static func text(_ style: FolderNameStyle, separator: CameraLabelSettings.Separator,
                     label: String = FolderNameExample.label) -> String {
        var settings = CameraLabelSettings()
        settings.label = label
        settings.separator = separator
        settings.folderNameStyle = style
        return SafetyValidator.destinationRootComponents(source: URL(fileURLWithPath: "/Volumes/\(card)"), settings: settings)
            .joined(separator: " / ")
    }

    static func spoken(_ style: FolderNameStyle, separator: CameraLabelSettings.Separator) -> String {
        let example = switch style {
        case .labelFirst: "\(label) \(separator.spokenName) \(card)"
        case .labelLast: "\(card) \(separator.spokenName) \(label)"
        case .ownFolder: "\(label), then \(card)"
        }
        return "\(style.title). Example: \(example)"
    }

    /// What happens to a card without a label.
    static func withoutLabel(_ style: FolderNameStyle) -> String {
        style == .ownFolder
            ? "With no label, the card goes in a folder called Camera."
            : "With no label, the folder is \(card)."
    }
}

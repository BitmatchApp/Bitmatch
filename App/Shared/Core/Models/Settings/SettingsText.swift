import Foundation

/// The words of Settings on Mac, iPad and iPhone. A line about "safe to
/// erase" is a promise about the engine; `SettingsConsequenceTests` checks it.
enum SettingsText {
    // MARK: Hidden Mac files

    static let hiddenFiles = "Hidden Mac files"
    static let companionFiles = "Leave out “._” companion files"
    static let companionFilesHelp = "macOS makes these beside your files to hold tags and other extras. Camera files are always kept."
    static let companionFilesOn = "If a card has any, BitMatch checks everything else but won’t call the card safe to erase."
    static let companionFilesOff = "exFAT and FAT backups keep their own versions, so the card’s can’t be copied there and will be reported as failed."
    static func leftOut(_ count: Int) -> String { "Left out (\(count))" }
    static let finderFiles = "Leave out Finder view files"
    static let finderFilesHelp = "Only .DS_Store files that hold window layout. A card can still be safe to erase."
    static let finderFilesOff = "If Finder changes one on a backup during the copy, the card won’t be called safe to erase."

    // MARK: Setup, about the chosen card

    static func companionFilesLeftOut(_ count: Int) -> String {
        "\(count) “._” companion \(count == 1 ? "file" : "files") left out"
    }
    static let lookingForCompanionFiles = "Looking for “._” companion files…"
    static func couldNotLookForCompanionFiles(_ reason: String) -> String {
        "Couldn’t look for “._” companion files: \(reason)"
    }
}

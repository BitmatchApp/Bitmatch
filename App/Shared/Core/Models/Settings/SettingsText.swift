import Foundation

/// The words of Settings on Mac, iPad and iPhone. A line about "safe to
/// erase" is a promise about the engine; `SettingsConsequenceTests` checks it.
enum SettingsText {
    // MARK: Notices and sound

    static let notifyMe = "Notify me when"
    // Also a stopped queue and, on iPhone and iPad, background time that is
    // running out.
    static let notifyAttention = "A card or the queue needs attention"
    static let notifyFinish = "A copy or queue finishes"
    static let notifyEachCard = "Each card in a queue finishes"
    static let notifyFootnote = "Only when BitMatch isn’t the active app."
    /// For VoiceOver, which reads a switch without its heading.
    static func spokenNotify(_ title: String) -> String { "\(notifyMe) \(title.prefix(1).lowercased())\(title.dropFirst())" }
    static let notifyNeedsPermission = "BitMatch needs your permission to notify you."
    static let notifyIsOff = "Notifications are off for BitMatch."
    static let sound = "Sound"
    static let playSounds = "Play sounds in BitMatch"
    static let playSoundsHelp = "When a card is safe to erase or needs attention. Notification sounds are set in System Settings."

    static let screen = "Screen"
    static let keepAwake = "Keep screen awake while BitMatch works"
    static let screenMayLock = "If the screen locks, iOS may pause the copy."
    static let dimIt = "Dim the screen while copying"

    // MARK: Moving settings, crash details

    static let moveSettings = "Move settings to another device"
    static let exportSettings = "Export Settings…"
    static let importSettings = "Import Settings…"
    static let moveSettingsHelp = "Exports your choices for verification, ASC MHL, hidden files, reports and folder names, plus folder presets. Speed, notifications, names, job details and backups stay on this device."
    static let moveSettingsLock = "Finish current or queued work to export or import settings."
    static let exportFailed = "Couldn’t export settings"
    static let importFailed = "Couldn’t import settings"
    static let presetsUnreadable = "Your folder presets couldn’t be read. Reopen BitMatch and try again."
    static let importNote = "Changes apply to future transfers. Backups, job details and saved transfers stay as they are."
    static let folderPresets = "Folder presets"
    static func importedPreset(_ number: Int) -> String { "Imported preset \(number)" }
    static let importedPresetsNote = "New folder presets are named “\(importedPreset(1))” and so on. None is chosen for you."
    /// First in the import review: with Quick no card is called safe to erase.
    static let quickImport = "Quick checks file sizes"
    static let quickImportHelp = "Quick never calls a card safe to erase. Keep the card."
    /// An import saves step by step, so nobody can say that none of it applied.
    static let importInterrupted = "A settings import was interrupted and may be only partly applied. Check your settings, or import the file again."
    static let crashes = "If BitMatch crashes or freezes"
    static let crashDetails = "Save crash and freeze details on this device"
    static let crashDetailsHelp = "Never uploaded. Included when you choose Export diagnostics in History. Turning this off deletes them."
    static let clearCrashDetails = "Clear Saved Details"
    static let crashDetailsUnavailable = "Crash and freeze details couldn’t be turned on for this device. Nothing is being saved."
    static let crashDetailsNotDeleted = "BitMatch couldn’t delete the saved crash and freeze details. Try again."

    static func version(_ info: [String: Any]?) -> String {
        "Version \(info?["CFBundleShortVersionString"] as? String ?? "–")"
    }
    /// The build tells two TestFlight versions with the same number apart.
    static func versionAndBuild(_ info: [String: Any]?) -> String {
        guard let build = info?["CFBundleVersion"] as? String else { return version(info) }
        return "\(version(info)) (\(build))"
    }
    static let checkNowLock = "Available when BitMatch finishes its current work."
    static func experiments(count: Int) -> String { count == 0 ? "Off" : "\(count) on" }

    // MARK: After a card is safe

    static let afterSafe = "When a card is safe to erase"
    static let then = "Then"
    static let leaveConnected = "Leave it connected"
    static let ejectIt = "Eject it"
    static let sendToParaShoot = "Send it to ParaShoot"
    static let ejectHelp = "BitMatch checks the card once more, then ejects it. Nothing is erased."
    static let paraShootChoiceStep = "On the \(SettingsPane.transfers.title) page, under \(afterSafe), choose \(sendToParaShoot)."
    static let paraShootHelp = "The card stays connected. Check its name before you erase it in ParaShoot."

    // MARK: Cards

    static let pluggedIn = "When a card is plugged in"
    static let chooseCard = "Choose it as the card to copy"
    static let chooseCardHelp = "Only when no card is chosen and nothing is being copied."
    static let queueCards = "Add it to the queue while copying"
    static let queueCardsHelp = "Only cards you plug in while a copy or queue is running, except for projects."
    static let cardsNeedAccess = "BitMatch needs access to your drives to see new cards."
    static let allowAccess = "Allow Access…"
    static let folderName = "Card folder name"
    static let joinWith = "Join with"
    private static let folderNameMeaning = "A-Cam is the camera label you give a card. A001 is the card’s name. If the folder already exists, BitMatch adds a number."
    #if os(macOS)
    static let folderNameHelp = folderNameMeaning + " Projects use their own folder names."
    #else
    // Projects run on the Mac.
    static let folderNameHelp = folderNameMeaning
    #endif

    // MARK: Checking

    static let checking = "Checking"
    static let card = "Card"
    static let eachBackup = "Each backup"
    static let verification = "Verification"
    static let technicalDetails = "Technical details"
    static let checkingHelp = "Verification is the same setting as on the main screen. Check uses it too when it compares two folders."
    /// On the checking and reports pages.
    static let choicesDuringEdit = "These choices are for the queued card you are editing."
    /// A warning in Setup names this switch, so the name stays.
    static let ascMHL = "ASC MHL handoff record"
    static let ascMHLHelp = "A checksum list saved with each backup, so others can check the copies. If it can’t be saved, the card won’t be called safe to erase."
    static let ascMHLInQuick = "Quick checks sizes only, so there is nothing to record."

    // MARK: Speed

    static let speed = "Speed"
    static let copySpeed = "Copy and check speed"
    static let automaticSpeed = "Automatic"
    static let customSpeed = "Custom"
    static let checkWhileCopying = "Check while copying"
    static let checkWhileCopyingHelp = "Turn off if a hard drive slows down."
    static let filesCopied = "Files copied at once"
    static let filesChecked = "Files checked at once"
    #if os(macOS)
    static let speedHelp = "Automatic suits most drives. Changes apply to the next copy."
    #else
    // iPhone and iPad can't name the physical drive behind a backup.
    static let speedHelp = "BitMatch can’t tell a hard drive from an SSD here. If a backup is a hard drive, choose Custom and set the numbers to 1. Changes apply to the next copy."
    #endif

    // MARK: Reports

    static let afterEachCopy = "After each copy"
    static let yourName = "Your name"
    static let operatorName = "Operator"
    static let thisJob = "This job"
    static let client = "Client"
    static let production = "Production"
    static let company = "Company"
    static let project = "Project"
    static let projectHelp = "Shown in History, not in the PDF."
    static let notes = "Notes"
    static let notesHelp = "Also saved in the ASC MHL record, with your name."
    static let optional = "Optional"
    static let clearJobDetails = "Clear Job Details…"
    static let clearJobQuestion = "Clear job details?"
    static let clearJobMessage = "Clear client, production, company, project and notes? Your operator name stays. Finished reports and cards already in the queue don’t change."
    static let jobDetailsHelp = "Used for new copies and Master Reports until you clear it. Cards already in the queue keep theirs."
    static let reportsHelp = "Saved in Reports on your first backup. If a report can’t be saved, the card won’t be called safe to erase."
    static let clipPictures = "Include clip pictures in PDFs"
    static let clipPicturesHelp = "Small pictures from some of the verified clips. Anyone with the PDF can see them. They aren’t proof of a check."
    static let clipPicturesInQuick = "Quick doesn’t check clips, so there are no pictures."

    // MARK: Connections

    static let remote = "iPad and iPhone remote"
    static let letDevicesControl = "Let paired devices control this Mac"
    static let letDevicesControlHelp = "They can run copies, eject cards, change some settings and see this Mac’s history and reports."
    static let macName = "This Mac’s name"
    static let macNameLocked = "Turn remote control off to rename."
    static let remoteNeedsAccess = "BitMatch needs access to your drives. Until you allow it, paired devices can’t see them."
    static let pairDevice = "Pair a Device…"
    static let removeDeviceMessage = "It can’t control this Mac any more. To pair it again, first choose Forget this Mac on the device. Transfers on this Mac continue."
    static let remoteKeepsAwake = "Keep this Mac awake while Remote is on"
    static let remoteKeepsAwakeHelp = "The display can still turn off. A Mac that is asleep can’t be reached."
    static let sharedFolders = "Shared folders"
    static let sharedFoldersHelp = "Paired devices can choose folders inside these. They can also choose connected drives that BitMatch may open."
    static let addSharedFolder = "Add Folder…"
    static let shareFolderPrompt = "Share"
    static let sharedFolderIsDisk = "Choose a folder, not the whole startup disk or every drive."
    static let sharedFolderMissing = "Not available"
    static let pairDeviceTitle = "Pair a Device"
    static let pairDeviceHelp = "In BitMatch on your iPad or iPhone, open Remote, then scan this or type the code. Expires in two minutes."
    static func allowQuestion(_ name: String) -> String { "Allow \(name) to control this Mac?" }
    static let allowMeaning = "It can run copies, eject cards, change some settings and see this Mac’s history and reports."
    static let codeNotReady = "This code isn’t working yet. BitMatch is trying again."
    static let codeEnded = "This code no longer works."

    // MARK: Hidden Mac files

    static let hiddenFiles = "Hidden Mac files"
    static let companionFiles = "Leave out “._” companion files"
    static let companionFilesHelp = "macOS makes these beside your files to hold tags and other extras. Camera files are always kept."
    static let companionFilesOn = "Cards with these files won’t be called safe to erase. To get such a card called safe, turn this off and use APFS or Mac OS Extended backups."
    static let companionFilesOff = "APFS and Mac OS Extended backups can hold these files. On exFAT and FAT they usually fail, and the card won’t be called safe to erase."
    static func leftOut(_ count: Int) -> String { "Left out (\(count))" }
    static let finderFiles = "Leave out Finder view files"
    static let finderFilesHelp = "Only .DS_Store files that hold window layout, with the “._” file macOS keeps beside them. A card can still be safe to erase."
    static let finderFilesOff = "If Finder changes one on a backup during the copy, the card won’t be called safe to erase."

    // MARK: Setup, about the chosen card

    static func companionFilesLeftOut(_ count: Int) -> String {
        "\(count) “._” companion \(count == 1 ? "file" : "files") left out"
    }
    static let lookingForCompanionFiles = "Looking for “._” companion files…"
    static func couldNotLookForCompanionFiles(_ reason: String) -> String {
        "Couldn’t look for “._” companion files: \(reason)"
    }

    /// The Mac's settings on a paired iPad or iPhone. They stand alone there,
    /// without their page, so they keep longer names.
    enum Remote {
        static let companionFilesFullList = "Open BitMatch Settings on the Mac to see the full list."
        static let ascMHL = "ASC MHL handoff record"
        static let queueNewCards = "Add new cards to the queue while copying"
        static let whenSafe = "When a card is safe to erase"
        static let whenSafeParaShoot = "Sent to ParaShoot on the Mac"
        static let ejectWhenSafe = "Eject a card when it’s safe to erase"
        static let checkWhileCopying = "Check while copying"
        static let copyWorkers = "Files copied at once"
        static let checkWorkers = "Files checked at once"
        static let macIsBusy = "Available when the Mac finishes its current work."
        static let companionFilesAreAutomatic = "BitMatch looks for “._” companion files by itself. Change that under Mac transfer settings."
    }
}

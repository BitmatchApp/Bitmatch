import Testing
@testable import BitMatch

/// The words of Settings, one row at a time. Change one here first.
struct SettingsTextTests {
    @Test(arguments: [
        (SettingsText.notifyAttention, "A card or the queue needs attention"),
        (SettingsText.notifyFinish, "A copy or queue finishes"),
        (SettingsText.notifyEachCard, "Each card in a queue finishes"),
        (SettingsText.spokenNotify(SettingsText.notifyAttention), "Notify me when a card or the queue needs attention"),
        (SettingsText.spokenNotify(SettingsText.notifyEachCard), "Notify me when each card in a queue finishes"),
        (SettingsText.notifyFootnote, "Only when BitMatch isn’t the active app."),
        (SettingsText.notifyNeedsPermission, "BitMatch needs your permission to notify you."),
        (SettingsText.notifyIsOff, "Notifications are off for BitMatch."),
        (SettingsText.playSounds, "Play sounds in BitMatch"),
        (SettingsText.playSoundsHelp,
         "When a card is safe to erase or needs attention. Notification sounds are set in System Settings."),
        (SettingsText.moveSettingsHelp,
         "Exports your choices for verification, ASC MHL, hidden files, reports and folder names, plus folder presets. Speed, notifications, names, job details and backups stay on this device."),
        (SettingsText.moveSettingsLock, "Finish current or queued work to export or import settings."),
        (SettingsText.exportFailed, "Couldn’t export settings"),
        (SettingsText.importFailed, "Couldn’t import settings"),
        (SettingsText.importNote,
         "Changes apply to future transfers. Backups, job details and saved transfers stay as they are."),
        (SettingsText.importedPresetsNote,
         "New folder presets are named “Imported preset 1” and so on. None is chosen for you."),
        (SettingsText.keepAwake, "Keep screen awake while BitMatch works"),
        (SettingsText.screenMayLock, "If the screen locks, iOS may pause the copy."),
        (SettingsText.dimIt, "Dim the screen while copying"),
        (SettingsText.quickImport, "Quick checks file sizes"),
        (SettingsText.quickImportHelp, "Quick never calls a card safe to erase. Keep the card."),
        (SettingsText.checkNowLock, "Available when BitMatch finishes its current work."),
        (SettingsText.crashes, "If BitMatch crashes or freezes"),
        (SettingsText.crashDetails, "Save crash and freeze details on this device"),
        (SettingsText.crashDetailsHelp, "Never uploaded. Included when you choose Export diagnostics in History. Turning this off deletes them."),
        (SettingsText.crashDetailsUnavailable, "Crash and freeze details couldn’t be turned on for this device. Nothing is being saved."),
        (SettingsText.crashDetailsNotDeleted, "BitMatch couldn’t delete the saved crash and freeze details. Try again."),
        (SettingsText.paraShootChoiceStep,
         "On the Transfers page, under When a card is safe to erase, choose Send it to ParaShoot."),
        (SettingsText.checkingHelp, "Verification is the same setting as on the main screen. Check uses it too when it compares two folders."),
        (SettingsText.choicesDuringEdit, "These choices are for the queued card you are editing."),
        (SettingsText.ascMHL, "ASC MHL handoff record"),
        (SettingsText.ascMHLHelp,
         "A checksum list saved with each backup, so others can check the copies. If it can’t be saved, the card won’t be called safe to erase."),
        (SettingsText.ascMHLInQuick, "Quick checks sizes only, so there is nothing to record."),
        (SettingsText.copySpeed, "Copy and check speed"),
        (SettingsText.speedHelp, "Automatic suits most drives. Changes apply to the next copy."),
        (SettingsText.checkWhileCopyingHelp, "Turn off if a hard drive slows down."),
        (SettingsText.filesChecked, "Files checked at once"),
        (SettingsText.pluggedIn, "When a card is plugged in"),
        (SettingsText.chooseCard, "Choose it as the card to copy"),
        (SettingsText.chooseCardHelp, "Only when no card is chosen and nothing is being copied."),
        (SettingsText.queueCards, "Add it to the queue while copying"),
        (SettingsText.queueCardsHelp, "Only cards you plug in while a copy or queue is running, except for projects."),
        (SettingsText.folderNameHelp,
         "A-Cam is the camera label you give a card. A001 is the card’s name. If the folder already exists, BitMatch adds a number. Projects use their own folder names."),
        (SettingsText.cardsNeedAccess, "BitMatch needs access to your drives to see new cards."),
        (SettingsText.reportsHelp,
         "Saved in Reports on your first backup. If a report can’t be saved, the card won’t be called safe to erase."),
        (SettingsText.letDevicesControlHelp, "They can run copies, eject cards, change some settings and see this Mac’s history and reports."),
        (SettingsText.macName, "This Mac’s name"),
        (SettingsText.macNameLocked, "Turn remote control off to rename."),
        (SettingsText.remoteNeedsAccess, "BitMatch needs access to your drives. Until you allow it, paired devices can’t see them."),
        (SettingsText.remoteKeepsAwakeHelp, "The display can still turn off. A Mac that is asleep can’t be reached."),
        (SettingsText.sharedFoldersHelp, "Paired devices can choose folders inside these. They can also choose connected drives that BitMatch may open."),
        (SettingsText.sharedFolderIsDisk, "Choose a folder, not the whole startup disk or every drive."),
        (SettingsText.removeDeviceMessage,
         "It can’t control this Mac any more. To pair it again, first choose Forget this Mac on the device. Transfers on this Mac continue."),
        (SettingsText.pairDeviceHelp, "In BitMatch on your iPad or iPhone, open Remote, then scan this or type the code. Expires in two minutes."),
        (SettingsText.allowQuestion("Cart iPad"), "Allow Cart iPad to control this Mac?"),
        (SettingsText.allowMeaning, "It can run copies, eject cards, change some settings and see this Mac’s history and reports."),
        (SettingsText.codeNotReady, "This code isn’t working yet. BitMatch is trying again."),
        (SettingsText.codeEnded, "This code no longer works."),
        (SettingsText.projectHelp, "Shown in History, not in the PDF."),
        (SettingsText.notesHelp, "Also saved in the ASC MHL record, with your name."),
        (SettingsText.clearJobMessage,
         "Clear client, production, company, project and notes? Your operator name stays. Finished reports and cards already in the queue don’t change."),
        (SettingsText.jobDetailsHelp, "Used for new copies and Master Reports until you clear it. Cards already in the queue keep theirs."),
        (SettingsText.clipPictures, "Include clip pictures in PDFs"),
        (SettingsText.clipPicturesHelp,
         "Small pictures from some of the verified clips. Anyone with the PDF can see them. They aren’t proof of a check."),
        (SettingsText.clipPicturesInQuick, "Quick doesn’t check clips, so there are no pictures.")
    ])
    func settingsSays(_ shown: String, _ expected: String) {
        #expect(shown == expected)
    }

    /// Plant: let `versionAndBuild` return only `version(info)`.
    @Test func theVersionNamesItsBuild() {
        let info = ["CFBundleShortVersionString": "0.3.3", "CFBundleVersion": "42"]
        #expect(SettingsText.versionAndBuild(info) == "Version 0.3.3 (42)")
        #expect(SettingsText.versionAndBuild(["CFBundleShortVersionString": "0.3.3"]) == "Version 0.3.3")
        #expect(SettingsText.version(info) == "Version 0.3.3")
    }

    /// On the iPad these stand without their page.
    @Test(arguments: [
        (SettingsText.companionFiles, "Leave out “._” companion files"),
        (SettingsText.finderFiles, "Leave out Finder view files"),
        (SettingsText.Remote.companionFilesFullList, "Open BitMatch Settings on the Mac to see the full list."),
        (SettingsText.Remote.ascMHL, "ASC MHL handoff record"),
        (SettingsText.Remote.queueNewCards, "Add new cards to the queue while copying"),
        (SettingsText.Remote.whenSafe, "When a card is safe to erase"),
        (SettingsText.Remote.whenSafeParaShoot, "Sent to ParaShoot on the Mac"),
        (SettingsText.Remote.ejectWhenSafe, "Eject a card when it’s safe to erase"),
        (SettingsText.Remote.checkWhileCopying, "Check while copying"),
        (SettingsText.Remote.copyWorkers, "Files copied at once"),
        (SettingsText.Remote.checkWorkers, "Files checked at once"),
        (SettingsText.Remote.macIsBusy, "Available when the Mac finishes its current work."),
        (SettingsText.Remote.companionFilesAreAutomatic,
         "BitMatch looks for “._” companion files by itself. Change that under Mac transfer settings.")
    ])
    func remoteSays(_ shown: String, _ expected: String) {
        #expect(shown == expected)
    }
}

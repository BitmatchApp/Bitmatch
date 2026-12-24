import Testing
@testable import BitMatch

/// The words of Settings, one row at a time. Change one here first.
struct SettingsTextTests {
    @Test(arguments: [
        (SettingsText.notifyAttention, "A card needs attention"),
        (SettingsText.notifyFinish, "A copy or queue finishes"),
        (SettingsText.notifyEachCard, "Each card in a queue finishes"),
        (SettingsText.spokenNotify(SettingsText.notifyAttention), "Notify me when a card needs attention"),
        (SettingsText.spokenNotify(SettingsText.notifyEachCard), "Notify me when each card in a queue finishes"),
        (SettingsText.notifyFootnote, "Only when BitMatch isn’t the active app."),
        (SettingsText.playSounds, "Play sounds in BitMatch"),
        (SettingsText.playSoundsHelp,
         "When a card is safe to erase or needs attention. Notification sounds are set in System Settings."),
        (SettingsText.moveSettingsHelp,
         "Copies what you chose for checking, hidden files, reports and folder names, and your folder recipes. Backups, job details and passwords aren’t included."),
        (SettingsText.crashDetails, "Save crash details on this device"),
        (SettingsText.crashDetailsHelp, "Never uploaded. Added when you export diagnostics. Turning this off deletes them."),
        (SettingsText.crashDetailsUnavailable, "Crash details couldn’t be turned on for this device. Nothing is being saved."),
        (SettingsText.crashDetailsNotDeleted, "BitMatch couldn’t delete the saved crash details. Try again."),
        (SettingsText.ascMHLHelp,
         "A checksum list others can use to check the copies. If a card has its own list and BitMatch can’t add to it, the card won’t be called safe to erase."),
        (SettingsText.ascMHLInQuick, "Quick checks sizes only, so there is nothing to record."),
        (SettingsText.reportsHelp,
         "Saved in Reports on your first backup. If a report can’t be saved, the card won’t be called safe to erase."),
        (SettingsText.clipPictures, "Include clip pictures in PDFs"),
        (SettingsText.clipPicturesHelp,
         "Small frames from checked clips. Anyone with the PDF can see them. They aren’t proof of a check.")
    ])
    func settingsSays(_ shown: String, _ expected: String) {
        #expect(shown == expected)
    }
}

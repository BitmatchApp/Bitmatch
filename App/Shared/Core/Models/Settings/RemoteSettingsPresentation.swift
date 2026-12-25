import BitMatchEngine

/// What a paired iPad or iPhone says about the Mac's transfer settings, and
/// which of them do nothing at the moment. Those are off or hidden there, and
/// their saved choice stays as it is.
struct RemoteSettingsPresentation: Equatable, Sendable {
    /// Nil when the Mac did not send the setting.
    let companionFiles: String?
    /// The card chosen on the Mac has such files.
    let companionFilesWarn: Bool
    /// Why the ASC MHL switch is off.
    let ascMHLLock: String?
    let clipPicturesAreLocked: Bool
    /// Why Quick adds no pictures.
    let clipPicturesLock: String?
    let showsCheckWhileCopying: Bool
    let showsFilesChecked: Bool
    /// Why the whole group is off.
    let lock: String?

    init(_ snapshot: RemoteSnapshot, makesReport: Bool) {
        let controls = snapshot.controls
        companionFiles = controls?.appleDoubleEnabled.map {
            $0 ? SettingsText.companionFilesOn : SettingsText.companionFilesOff
        }
        companionFilesWarn = controls?.appleDoubleEnabled == true && controls?.appleDoublePaths?.isEmpty == false
        ascMHLLock = TransferOptionsPresentation.ascMHLEnabled(for: snapshot.verificationMode)
            ? nil : SettingsText.ascMHLInQuick
        let isQuick = snapshot.verificationMode == .quick
        clipPicturesAreLocked = !makesReport || isQuick
        clipPicturesLock = isQuick ? SettingsText.clipPicturesInQuick : nil
        showsCheckWhileCopying = SpeedChoice.showsCheckWhileCopying(snapshot.verificationMode)
        showsFilesChecked = SpeedChoice.showsFilesChecked(snapshot.verificationMode,
                                                          checksWhileCopying: snapshot.settings.verifyWhileCopying)
        lock = snapshot.operationID != nil || controls?.runningQueue == true ? SettingsText.Remote.macIsBusy : nil
    }
}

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
        // The Mac doesn't send the mode of a waiting card. It may be one that
        // is checked, so the choices stay while a card waits.
        let cardWaits = snapshot.queue.contains { $0.stateRaw == LocalTransferState.queued.rawValue }
        let speedMode = isQuick && cardWaits ? VerificationMode.standard : snapshot.verificationMode
        showsCheckWhileCopying = SpeedChoice.showsCheckWhileCopying(speedMode)
        showsFilesChecked = SpeedChoice.showsFilesChecked(speedMode,
                                                          checksWhileCopying: snapshot.settings.verifyWhileCopying)
        lock = snapshot.operationID != nil || controls?.runningQueue == true ? SettingsText.Remote.macIsBusy : nil
    }
}

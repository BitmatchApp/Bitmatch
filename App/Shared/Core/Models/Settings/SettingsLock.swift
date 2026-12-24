import Foundation

/// What BitMatch is doing, as far as Settings must know.
struct SettingsLockState: Equatable, Sendable {
    var copyIsRunning = false
    var queuedCardIsRunning = false
    var queueIsRunning = false
    var isPreparing = false
    var isEditingQueuedCard = false
    var canMoveSettings = true
    var moreCardsWait = false
}

enum SettingsControl: CaseIterable, Sendable {
    case companionFiles, finderFiles, afterSafe, folderName, clipPictures, clearJobDetails, pluggedInCard, moveSettings
}

/// One table for every control that is off for a while.
///
/// An edit fills some of these values from the queued card and then puts the
/// earlier ones back, so a change made there meanwhile would be lost. The
/// verification mode, ASC MHL, the report switch and the job details stay on,
/// because an edit may change them for the queued card.
enum SettingsLock {
    /// Why a control is off. Nil: it works.
    static func reason(for control: SettingsControl, _ state: SettingsLockState) -> String? {
        let copying = "Available when the current copy finishes."
        let editing = "Finish editing the queued card to change this."
        switch control {
        case .companionFiles:
            if state.copyIsRunning || state.queuedCardIsRunning { return copying }
            return state.isEditingQueuedCard ? editing : nil
        case .finderFiles:
            return state.copyIsRunning || state.queuedCardIsRunning ? copying : nil
        case .afterSafe:
            guard state.copyIsRunning || state.queueIsRunning || state.isPreparing else { return nil }
            return state.queueIsRunning && state.moreCardsWait ? "Available when the queue finishes." : copying
        case .folderName, .clipPictures, .clearJobDetails, .pluggedInCard:
            return state.isEditingQueuedCard ? editing : nil
        case .moveSettings:
            return state.canMoveSettings ? nil : "Finish current or queued work before importing settings."
        }
    }
}

extension SharedAppCoordinator {
    var settingsLockState: SettingsLockState {
        SettingsLockState(
            copyIsRunning: isOperationInProgress, queuedCardIsRunning: isReplayingQueuedTransfer,
            queueIsRunning: queueIsRunning, isPreparing: isPreparingTransferStart || isCommittingSelection,
            isEditingQueuedCard: editingSetupTransferID != nil, canMoveSettings: canImportTransferSettings,
            moreCardsWait: queueHasWaitingCards
        )
    }

    func settingsLock(_ control: SettingsControl) -> String? {
        SettingsLock.reason(for: control, settingsLockState)
    }
}

import Foundation
import BitMatchEngine

/// Which speed choices do something, here and on a paired device. A hidden
/// one keeps its saved value.
enum SpeedChoice {
    /// The speed is the same for every card, and each card keeps its own mode.
    /// So Quick counts only when no card that is still to come is checked.
    static func mode(for modes: [VerificationMode]) -> VerificationMode {
        modes.first { $0 != .quick } ?? .quick
    }

    /// Quick checks sizes only, so there is nothing to check while copying.
    static func showsCheckWhileCopying(_ mode: VerificationMode) -> Bool { mode != .quick }

    /// Checking after the copy takes one pass for each backup.
    static func showsFilesChecked(_ mode: VerificationMode, checksWhileCopying: Bool) -> Bool {
        mode != .quick && checksWhileCopying
    }
}

/// Automatic or Custom is not saved: it follows from the three values.
extension GeneralSettings {
    var usesCustomSpeed: Bool { copyWorkers != 0 || verifyWorkers != 0 || !verifyWhileCopying }

    /// Writes only what differs.
    func useAutomaticSpeed() {
        if copyWorkers != 0 { copyWorkers = 0 }
        if verifyWorkers != 0 { verifyWorkers = 0 }
        if !verifyWhileCopying { verifyWhileCopying = true }
    }
}

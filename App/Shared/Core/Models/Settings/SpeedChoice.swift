import Foundation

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

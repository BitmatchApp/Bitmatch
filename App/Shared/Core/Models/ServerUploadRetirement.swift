import Foundation

/// Server uploads left the app. Whoever set one up is told once on this device.
enum ServerUploadRetirement {
    static let sentence = "Off-site server uploads have been removed from BitMatch. "
        + "Earlier uploads may never have finished, so don’t count on them as a backup."
    static let dismissTitle = "OK"

    /// A saved server, a project with the switch on, or a card with a server result.
    static func hasSavedSetup(profiles: [RemoteDestinationProfile], jobs: [PhotographerJob]) -> Bool {
        !profiles.isEmpty || jobs.contains { job in
            job.remoteBackupConfiguration?.isEnabled == true
                || job.cardIngests.contains { !$0.remoteBackupSummaries.isEmpty }
        }
    }
}

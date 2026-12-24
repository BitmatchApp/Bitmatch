import Foundation

/// Server uploads left the app. Whoever set one up is told once on this device.
enum ServerUploadRetirement {
    static let sentence = "By our reading of the code, server uploads never finished in any version. "
        + "Your cards are only on your drives."
    static let dismissTitle = "OK"

    /// A saved server, a project with the switch on, or a card with a server result.
    static func hasSavedSetup(profiles: [RemoteDestinationProfile], jobs: [PhotographerJob]) -> Bool {
        !profiles.isEmpty || jobs.contains { job in
            job.remoteBackupConfiguration?.isEnabled == true
                || job.cardIngests.contains { !$0.remoteBackupSummaries.isEmpty }
        }
    }
}

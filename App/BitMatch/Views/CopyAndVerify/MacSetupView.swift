import SwiftUI

/// The Mac's slots for the shared Setup screen (UI plan step 4.8): the open
/// panel and drag and drop for the shared source and backup boxes, the
/// unreadable-card banner, project setup with presets and SFTP, the camera
/// label editor and the project dashboard.
/// Everything else, including the boxes themselves, readiness and the Start
/// button, is what iPad and iPhone show.
///
/// Environment objects: `MacVolumeAccessModel` (read by `MacSetupLocations`),
/// and `MacRemoteBackupController`, both from `macCompanions(_:)` on the
/// window root.
struct MacSetupView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @EnvironmentObject var remoteBackups: MacRemoteBackupController
    @Binding var optionsExpanded: Bool
    let transferTransitionContext: QueueTransferTransitionContext

    var body: some View {
        CoordinatorSetupScreen(
            coordinator: coordinator,
            optionsExpanded: $optionsExpanded,
            showsInlineStart: false,
            transferTransitionContext: transferTransitionContext
        ) { context, advanced in
            // The same two siblings stay in the same order for the whole
            // session. A background completion must never move the pickers.
            VStack(alignment: .leading, spacing: 12) {
                MacSetupLocations(
                    coordinator: coordinator,
                    context: context,
                    advanced: advanced,
                    transferTransitionContext: transferTransitionContext
                )
                MacQueueSection(coordinator: coordinator, transferTransitionContext: transferTransitionContext)
                    .id(QueueFlightSpace.transfers)
            }
        } problems: {
            // A card macOS cannot read is a real, actionable problem.
            UnreadableMediaBanner()
        } projectSetup: {
            // Return belongs to the action bar while its button is enabled.
            ProjectSetupCard(
                coordinator: coordinator,
                claimsDefaultAction: !SetupPresentation.make(coordinator: coordinator).start.canStart
            ) {
                // SFTP is a documented Mac-only exception (AGENTS.md).
                RemoteBackupDestinationView(coordinator: coordinator)
            }
        } labelContent: {
            MacCameraLabelSlot(coordinator: coordinator, cameraLabels: coordinator.cameraLabels)
        } projectEvidence: {
            if let job = coordinator.photographerJobViewModel.dashboardJob {
                PhotographerSessionDashboard(
                    viewModel: coordinator.photographerJobViewModel,
                    job: job,
                    queueRemoteBackup: remoteBackups.queueRemoteBackup,
                    retryRemoteBackup: remoteBackups.retryRemoteBackup,
                    cancelRemoteBackup: remoteBackups.cancelRemoteBackup
                )
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                .environmentObject(coordinator)
                #endif
            }
        }
    }
}

/// The camera label editor inside Advanced. It observes the label model
/// directly, so edits and the detected camera stay current.
private struct MacCameraLabelSlot: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject var cameraLabels: CameraLabelModel

    var body: some View {
        CameraLabelView(
            settings: $cameraLabels.settings,
            sourceURL: coordinator.sourceURL, proposedFolder: coordinator.outputFolderPreview
        )
    }
}

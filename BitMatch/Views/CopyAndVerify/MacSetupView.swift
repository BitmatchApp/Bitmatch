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
            let live = coordinator.isOperationInProgress || coordinator.queueIsRunning || coordinator.queuePausedRecordID != nil
            // Keep the receipt in the same place after the last progress
            // tick, until that card is cleared or a queued card is edited.
            let hasReceipt = coordinator.outcomeRecord.map { coordinator.queueSessionRecordIDs.contains($0.id) } ?? false
            let queueFirst = (live || hasReceipt) && coordinator.editingSetupTransferID == nil
            WorkbenchLayout(queueFirst: queueFirst) {
                VStack(alignment: .leading, spacing: 10) {
                    if queueFirst {
                        Text("Transfer setup").font(.headline).accessibilityAddTraits(.isHeader)
                    }
                    MacSetupLocations(
                        coordinator: coordinator,
                        context: context,
                        advanced: advanced,
                        transferTransitionContext: transferTransitionContext
                    )
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                MacQueueSection(coordinator: coordinator, transferTransitionContext: transferTransitionContext)
                    .accessibilitySortPriority(queueFirst ? 1 : 0)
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
            }
        }
    }
}

/// Change the reading order without rebuilding either child. In particular,
/// a transfer finishing must not dismiss the folder picker for the next one.
private struct WorkbenchLayout: Layout {
    let queueFirst: Bool

    private func stack(for width: CGFloat?) -> AnyLayout {
        if queueFirst, let width, width >= 1_060 {
            return AnyLayout(HStackLayout(alignment: .top, spacing: 24))
        }
        return AnyLayout(VStackLayout(alignment: .leading, spacing: queueFirst ? 20 : 12))
    }

    private func ordered(_ children: Subviews) -> Subviews {
        queueFirst ? children[children.indices.reversed()] : children
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let layout = stack(for: proposal.width)
        let parts = ordered(subviews)
        var state = layout.makeCache(subviews: parts)
        return layout.sizeThatFits(proposal: proposal, subviews: parts, cache: &state)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = stack(for: proposal.width)
        let parts = ordered(subviews)
        var state = layout.makeCache(subviews: parts)
        layout.placeSubviews(in: bounds, proposal: proposal, subviews: parts, cache: &state)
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

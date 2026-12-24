import SwiftUI
import BitMatchEngine

/// The Mac pickers for the shared source and backup boxes
/// (`CoordinatorSetupLocations`): the open panel, drag and drop onto the
/// boxes, and a refusal shown as the drop-rejection toast
/// (`ContentView`, `.dropRejected`). Adds and removals go through
/// `MacVolumeAccessModel`, so a removed drive stays dismissed from
/// discovery and an explicit add clears the dismissal.
///
/// Environment objects: `MacVolumeAccessModel` (from `macCompanions(_:)`).
@MainActor
struct MacSetupLocations: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @EnvironmentObject var volumeAccess: MacVolumeAccessModel
    @ObservedObject private var volumeMonitor = VolumeMonitorService.shared
    let context: SetupLocationsContext
    let advanced: AnyView
    let transferTransitionContext: QueueTransferTransitionContext

    var body: some View {
        CoordinatorSetupLocations(
            coordinator: coordinator,
            context: context,
            advanced: AnyView(Group {
                DriveConnectionDetailsSection(volumes: volumeMonitor.connectedVolumes,
                    source: coordinator.sourceURL, backups: coordinator.destinationURLs,
                    journal: coordinator.transferJournal, mode: coordinator.verificationMode,
                    workload: workload)
                advanced
            }),
            platform: platform,
            transferTransitionContext: transferTransitionContext
        )
    }

    private var workload: USBCopyHistory.Workload? {
        guard let url = coordinator.sourceURL, let info = coordinator.sourceFolderInfo,
              info.url.standardizedFileURL == url.standardizedFileURL else { return nil }
        return .init(bytes: info.totalSize, files: info.fileCount)
    }

    private var platform: SetupLocationsPlatform {
        let volumeAccess = self.volumeAccess
        return SetupLocationsPlatform(
            pickSource: { await Self.chooseFolders(multiple: false, prompt: "Choose a card").first },
            pickBackups: { await Self.chooseFolders(multiple: true, prompt: "Add a backup") },
            addBackup: { volumeAccess.addDestination($0) },
            didApproveBackup: { urls, replaced in
                urls.forEach(volumeAccess.recordPreparedDestinationAdd)
                if let replaced { volumeAccess.recordDestinationDismissal(replaced) }
            },
            removeBackup: { volumeAccess.removeDestination($0) },
            connectedSources: connectedSourceChoices,
            connectedDestinations: connectedDestinationChoices,
            showsStagedQueue: false,
            pickFolderOnDrive: { drive in
                await Self.chooseFolders(multiple: false, prompt: "Choose Folder", startingAt: drive).first
            },
            ensureDriveAccess: {
                guard volumeAccess.needsDriveAccess else { return true }
                return await withCheckedContinuation { continuation in
                    DriveAccessPolicy.resolveMenuChoice(
                        needsAccess: volumeAccess.needsDriveAccess,
                        requestAccess: { completion in
                            volumeAccess.requestVolumeAccess(
                                explain: { Self.showRefusals([$0]) }, completion: completion
                            )
                        },
                        completion: { continuation.resume(returning: $0) }
                    )
                }
            },
            capacity: SetupLocationsPresentation.capacity,
            showRefusals: { Self.showRefusals($0) },
            acceptsDrops: true
        )
    }

    private static func showRefusals(_ reasons: [String]) {
        NotificationCenter.default.post(
            name: .dropRejected,
            object: nil,
            userInfo: ["reason": reasons.joined(separator: "\n")]
        )
    }

    private var connectedRows: [ConnectedDrivesPresentation.Row] {
        ConnectedDrivesPresentation.make(
            volumes: volumeMonitor.connectedVolumes,
            sourceURL: coordinator.sourceURL,
            destinationURLs: coordinator.destinationURLs
        )
    }

    private var connectedSourceChoices: [SetupConnectedVolume] {
        return connectedRows.map { row in
            let volume = volumeMonitor.connectedVolumes.first { $0.url == row.url }
            return SetupConnectedVolume(
                url: row.url,
                title: row.displayName,
                detail: row.subtitle,
                kind: connectedKind(for: row, volume: volume),
                availableBytes: volume?.freeBytes,
                totalBytes: volume?.totalBytes
            )
        }
    }

    private func connectedKind(
        for row: ConnectedDrivesPresentation.Row,
        volume: ConnectedDrivesPresentation.Volume?
    ) -> SetupConnectedVolume.Kind {
        if case .card = row.role { return .card }
        return volume?.isInternal == true ? .internalDrive : .drive
    }

    private var connectedDestinationChoices: [SetupConnectedVolume] {
        let usableURLs = Set(volumeMonitor.connectedVolumes.filter { volume in
            volume.cameraName == nil && SetupConnectedMenuPolicy.hasPotentialCapacity(
                volume.freeBytes,
                isSelected: SetupConnectedMenuPolicy.isSelected(volume: volume.url, destinationURLs: coordinator.destinationURLs)
            )
        }.map(\.url))
        return SetupConnectedMenuPolicy.destinationRows(
            connectedRows,
            sourceURL: coordinator.sourceURL,
            selectedURLs: coordinator.destinationURLs
        ).filter { usableURLs.contains($0.url) }.map { row in
            let volume = volumeMonitor.connectedVolumes.first { $0.url == row.url }
            return SetupConnectedVolume(
                url: row.url,
                title: row.displayName,
                detail: row.subtitle,
                kind: volume?.isInternal == true ? .internalDrive : .drive,
                availableBytes: volume?.freeBytes,
                totalBytes: volume?.totalBytes
            )
        }
    }

    /// The open panel, folders only. Empty when cancelled.
    private static func chooseFolders(multiple: Bool, prompt: String, startingAt: URL? = nil) async -> [URL] {
        await ModalRunner.run {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = multiple
            panel.prompt = prompt
            panel.directoryURL = startingAt
            guard panel.runModal() == .OK else { return [] }
            return panel.urls
        }
    }
}

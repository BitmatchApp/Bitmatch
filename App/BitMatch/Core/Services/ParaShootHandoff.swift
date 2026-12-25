import AppKit
import BitMatchEngine

/// One live operation owns one opportunity to hand off its verified card.
/// There is no watcher on saved history, window lifecycle or remote sessions.
@MainActor
struct ParaShootHandoff {
    typealias Card = VolumeMonitorService.DetectedVolume
    typealias Delivery = @MainActor () throws -> Void
    typealias Prepare = @MainActor (LocalTransferResource, URL) async throws -> Delivery
    typealias Failure = ParaShootPipe.Failure

    let cards: () -> [Card]
    let prepare: Prepare
    private let timeout: Duration

    init(cards: @escaping () -> [Card], timeout: Duration = .seconds(5), prepare: @escaping Prepare) {
        self.cards = cards
        self.timeout = timeout
        self.prepare = prepare
    }

    static func live(volumes: MacVolumeAccessModel, worker: DriveAccessWorker) -> Self {
        Self(cards: { [weak volumes] in volumes?.detectedCameraCards ?? [] }) { source, root in
            let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: ParaShootPipe.bundleID)
            guard candidates.count == 1, let app = candidates.first, app.isFinishedLaunching,
                  !app.isTerminated, app.processIdentifier > 0 else { throw Failure.unavailable }
            let pid = app.processIdentifier
            let pipe = try await worker.perform(
                mountKey: DriveAccessWorker.mountKey(for: root), jobKey: "paraShoot.\(UUID())"
            ) {
                try ParaShootPipe.verifyReceiver(pid: pid)
                let pipe = try ParaShootPipe(path: ParaShootPipe.endpoint(), mount: root.path)
                // Probe the actual mount last, after any IPC setup delay.
                try validateMount(source, at: root)
                return pipe
            }
            return {
                guard !app.isTerminated else { throw Failure.unavailable }
                try pipe.send()
            }
        }
    }

    nonisolated static func validateMount(_ source: LocalTransferResource, at url: URL) throws {
        var root = url
        root.removeAllCachedResourceValues()
        let values = try root.resourceValues(forKeys: [
            .volumeURLKey, .volumeUUIDStringKey, .volumeIsLocalKey, .volumeIsInternalKey,
            .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsRootFileSystemKey,
            .isSymbolicLinkKey, .volumeIsReadOnlyKey
        ])
        guard let volume = values.volumeUUIDString, volume == source.volumeID,
              let mounted = values.volume, mounted.path.utf8.elementsEqual(root.path.utf8),
              values.volumeIsLocal == true, values.volumeIsInternal == false,
              values.volumeIsRootFileSystem == false, values.isSymbolicLink == false,
              values.volumeIsReadOnly == false,
              values.volumeIsEjectable == true || values.volumeIsRemovable == true else {
            throw Failure.invalidMount
        }
        try source.validateIdentity(at: root)
    }

    func card(at source: URL) -> Card? {
        let matches = cards().filter {
            $0.type == .cameraCard && $0.url.path.utf8.elementsEqual(source.path.utf8)
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Recheck both sides of the asynchronous preparation. The URL alone
    /// cannot distinguish two cards called A001, or even a remount.
    func finish(_ id: UUID, original: Card?, coordinator: SharedAppCoordinator) async -> String? {
        guard let record = coordinator.transferJournal.records.first(where: { $0.id == id }),
              record.state == .completed, record.verificationMode != .quick,
              TransferLibraryPresentation.safetyState(for: record, in: coordinator.transferJournal.records) == .safeToErase
        else { return nil }
        guard let original, let volumeID = original.volumeUUID, !volumeID.isEmpty,
              record.source.volumeID == volumeID, let root = record.runSourceURL,
              original.url.path.utf8.elementsEqual(root.path.utf8),
              record.source.url.path.utf8.elementsEqual(root.path.utf8) else {
            return Failure.invalidMount.message
        }
        // A backup keeps the camera's folders, so its drive can look like a
        // card. Never offer a drive that BitMatch has backed up to.
        guard !coordinator.transferJournal.records.contains(where: { earlier in
            earlier.id != id && earlier.destinations.contains { $0.volumeID == volumeID }
        }) else { return Failure.usedAsBackup.message }

        @MainActor func stillEligible() -> Bool {
            let records = coordinator.transferJournal.records
            guard !Task.isCancelled, coordinator.isCurrentParaShootAttempt(id),
                  card(at: root) == original,
                  !coordinator.isCommittingSelection,
                  !coordinator.ejectingQueueSourceIDs.contains(id),
                  !coordinator.ejectedQueueSourceIDs.contains(id),
                  !coordinator.removedQueueSourceIDs.contains(id),
                  let current = records.first(where: { $0.id == id }),
                  current.revision == record.revision,
                  TransferLibraryPresentation.safetyState(for: current, in: records) == .safeToErase else { return false }
            return coordinator.canRecheckCard(id)
        }

        guard stillEligible(), coordinator.claimParaShootAttempt(id) else { return Failure.changed.message }
        let deadline = ContinuousClock.now + timeout
        @MainActor func prepareDelivery() async throws -> Delivery {
            try Task.checkCancellation()
            let delivery = try await prepare(record.source, root)
            guard stillEligible(), await coordinator.recheckCard(id) else { throw Failure.changed }
            return delivery
        }

        do {
            // The receiver probe and final file check share one deadline.
            // Cancelling a drive job releases its caller even if the kernel
            // is still waiting on the disk. Only the parent can deliver.
            let deliver = try await withThrowingTaskGroup(of: Delivery.self) { group in
                defer { group.cancelAll() }
                group.addTask { try await prepareDelivery() }
                group.addTask {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    throw Failure.timeout
                }
                guard let ready = try await group.next() else { throw Failure.changed }
                return ready
            }
            guard stillEligible(), coordinator.hasLiveCardCheck(id) else { return Failure.changed.message }
            guard ContinuousClock.now < deadline else { return Failure.timeout.message }
            try deliver()
            return "Request sent to ParaShoot. Review it on the Mac."
        } catch let failure as Failure {
            return failure.message
        } catch {
            return Failure.changed.message
        }
    }
}

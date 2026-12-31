import Foundation
import BitMatchEngine

/// Turns what the surface shows into the snapshot remote clients mirror, and
/// a later surface into an update against an earlier snapshot. Paths never
/// leave the Mac: cards and backups appear only under the opaque IDs that
/// `RemoteHostState` registered. Verdicts are never decided here: the safety
/// claim repeats the saved record's verdict exactly as the Mac shows it.
@MainActor
struct RemoteSnapshotBuilder {
    private let surface: any RemoteSurface
    private let host: RemoteHostState
    private let hostName: String
    private let session: SessionID
    private let canBrowseFolders: Bool

    init(surface: any RemoteSurface, host: RemoteHostState, hostName: String, session: SessionID,
         canBrowseFolders: Bool = false) {
        self.canBrowseFolders = canBrowseFolders
        self.surface = surface
        self.host = host
        self.hostName = hostName
        self.session = session
    }

    func snapshot(now: Date) -> RemoteSnapshot {
        make(revisions: host.revisions, now: now)
    }

    /// Nil when nothing a client sees has changed. Otherwise each changed
    /// field is set, the revision of each resource that changed is bumped
    /// including the plans behind both Start buttons. An operation phase
    /// change alone must not invalidate a queue command. The state revision is
    /// bumped, and the new revisions are stored in `RemoteHostState`.
    /// `registrationsChanged` (a card or backup ID re-registered since
    /// `previous`) bumps selection even when no field differs: the ID may
    /// name another folder now, so a command from before must be stale.
    func patch(from previous: RemoteSnapshot, registrationsChanged: Bool = false,
               waitingPlansChanged: Bool = false, now: Date) -> RemoteStateUpdate? {
        // Built at the previous revisions so an unchanged claim compares equal.
        let current = make(revisions: previous.revisions, now: now)
        var patch = RemoteSnapshotPatch(host: current.host, session: current.session,
                                        takenAt: now, revisions: previous.revisions)
        // Start also runs the waiting cards. Both Start commands must
        // agree with the last plan the requesting controller could see.
        var selection = registrationsChanged || waitingPlansChanged
        var queue = waitingPlansChanged, operation = false, settings = false, other = false

        if current.cards != previous.cards { patch.cards = current.cards; selection = true }
        if current.backups != previous.backups { patch.backups = current.backups; selection = true }
        if current.selectedCardID != previous.selectedCardID {
            patch.selectedCardID = .set(current.selectedCardID); selection = true
        }
        if current.selectedBackupIDs != previous.selectedBackupIDs {
            patch.selectedBackupIDs = current.selectedBackupIDs; selection = true
        }
        if current.readinessWording != previous.readinessWording {
            patch.readinessWording = current.readinessWording; selection = true
        }
        if current.readinessStatus != previous.readinessStatus {
            patch.readinessStatus = current.readinessStatus; selection = true
        }
        if current.unmanagedDestinationCount != previous.unmanagedDestinationCount {
            patch.unmanagedDestinationCount = current.unmanagedDestinationCount; selection = true
        }

        if current.controls != previous.controls {
            patch.controls = current.controls
            if current.controls?.project != previous.controls?.project { selection = true }
            if current.controls?.folderListRevision != previous.controls?.folderListRevision { other = true }
            if current.controls?.cameraLabel != previous.controls?.cameraLabel ||
                current.controls?.appleDoubleEnabled != previous.controls?.appleDoubleEnabled ||
                current.controls?.appleDoubleSummary != previous.controls?.appleDoubleSummary ||
                current.controls?.appleDoublePaths != previous.controls?.appleDoublePaths { selection = true; settings = true }
            if current.controls?.paused != previous.controls?.paused ||
                current.controls?.stopping != previous.controls?.stopping { operation = true }
            if current.controls?.selectedSourceName != previous.controls?.selectedSourceName { selection = true }
            if current.controls?.pausedCard != previous.controls?.pausedCard ||
                current.controls?.runningQueue != previous.controls?.runningQueue ||
                current.controls?.message != previous.controls?.message { queue = true }
        }
        if current.queue != previous.queue {
            patch.queue = current.queue
            queue = true
            if current.queue.filter({ $0.stateRaw == "queued" }) != previous.queue.filter({ $0.stateRaw == "queued" }) {
                selection = true
            }
        }

        if current.operationID != previous.operationID {
            patch.operationID = .set(current.operationID); operation = true
        }
        if current.cancellationTargetID != previous.cancellationTargetID {
            patch.cancellationTargetID = .set(current.cancellationTargetID); operation = true
        }

        if current.settings != previous.settings {
            let old = previous.settings, new = current.settings
            patch.settings = new
            settings = true
            // Start and Enqueue carry the selection revision. Refuse an
            // earlier tap if the Mac changed what the transfer will prove.
            if old.generateASCMHL != new.generateASCMHL || old.reportSettingsJSON != new.reportSettingsJSON ||
                old.skipFinderViewFiles != new.skipFinderViewFiles {
                selection = true
            }
            // Queued transfers keep their saved settings but consult the
            // Mac's current verification schedule and verified-card action.
            if old.verifyWhileCopying != new.verifyWhileCopying || old.autoEjectWhenSafe != new.autoEjectWhenSafe ||
                old.paraShootEnabled != new.paraShootEnabled {
                selection = true
                queue = true
            }
        }
        if current.verificationMode != previous.verificationMode {
            patch.verificationMode = current.verificationMode
            selection = true
            settings = true
        }

        if current.hostName != previous.hostName { patch.hostName = current.hostName; other = true }
        if current.mode != previous.mode { patch.mode = current.mode; other = true }
        if current.outcome != previous.outcome { patch.outcome = .set(current.outcome); other = true }
        if current.appleDoubleReview != previous.appleDoubleReview {
            patch.appleDoubleReview = .set(current.appleDoubleReview); other = true
        }
        let claimChanged = current.safetyClaim != previous.safetyClaim

        guard selection || queue || operation || settings || other || claimChanged else { return nil }

        var revisions = previous.revisions
        if selection { revisions.selection += 1 }
        if queue { revisions.queue += 1 }
        if operation { revisions.operation += 1 }
        if settings { revisions.settings += 1 }
        revisions.state += 1
        patch.revisions = revisions
        // A claim is current only at the latest state revision, so a claim
        // the host still stands behind is restamped with every update.
        if let claim = current.safetyClaim {
            patch.safetyClaim = .set(Self.claim(claim, at: revisions.state))
        } else if previous.safetyClaim != nil {
            patch.safetyClaim = .set(nil)
        }
        host.revisions = revisions
        return RemoteStateUpdate(baseRevision: previous.revisions.state, newRevision: revisions.state,
                                 snapshotPatch: patch)
    }

    // MARK: - Fields

    private func make(revisions: ResourceRevisions, now: Date) -> RemoteSnapshot {
        let cards = host.cards.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let registered = host.backups.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        // Selection display uses the registered lexical path. Avoid resolving a slow mount on the UI thread.
        let selectedCardID = surface.sourceURL.flatMap { source in
            cards.first { host.url(forCard: $0.id).map { source.standardizedFileURL.pathComponents.starts(with: $0.standardizedFileURL.pathComponents) } ?? false }?.id
        }
        let selectedBackupIDs = surface.destinationURLs.compactMap { destination in
            registered.first { host.url(forBackup: $0.id).map { Self.same($0, destination) } ?? false }?.id
        }
        let readiness = surface.transferReadiness
        let assessment = OperationReadinessAssessment(readiness, hasDestinations: !surface.destinationURLs.isEmpty)
        var snapshot = RemoteSnapshot(
            host: host.id, hostName: hostName, session: session, takenAt: now,
            revisions: revisions, mode: surface.currentMode.rawValue,
            verificationMode: surface.verificationMode,
            cards: cards, backups: backupLabels(registered, selected: selectedBackupIDs),
            selectedCardID: selectedCardID, selectedBackupIDs: selectedBackupIDs,
            readinessWording: surface.projectStation?.outputFolderPreview.map { assessment.statusMessage + " · New backup folder " + $0 } ?? assessment.statusMessage,
            readinessStatus: String(describing: readiness.status),
            queue: queueRows(), outcome: outcome(),
            safetyClaim: safetyClaim(selectedCardID: selectedCardID, revision: revisions.state),
            appleDoubleReview: nil, // The current Mac workflow inventories exclusions automatically.
            settings: settings(),
            operationID: surface.stateService.currentOperationId,
            cancellationTargetID: surface.cancellationTargetID,
            unmanagedDestinationCount: surface.destinationURLs.count - selectedBackupIDs.count)
        snapshot.controls = RemoteTransferControlsState(paused: surface.stateService.currentState.isPaused,
            runningQueue: surface.queueIsRunning, pausedCard: surface.queuePausedRecordID,
            message: surface.queueMessage ?? surface.projectStation?.activeOutputFolderMessage,
            selectedSourceName: selectedSourceName(cardID: selectedCardID))
        snapshot.controls?.canBrowseFolders = canBrowseFolders ? true : nil
        snapshot.controls?.folderListRevision = canBrowseFolders ? host.folderListRevision : nil
        if let coordinator = surface.projectStation {
            snapshot.controls?.project = coordinator.remoteProjectState
            snapshot.controls?.appleDoubleEnabled = coordinator.appleDoubleSelection.enabled
            snapshot.controls?.appleDoubleSummary = coordinator.appleDoubleSelection.summaryLine
            if coordinator.appleDoubleSelection.enabled, let paths = coordinator.appleDoubleSelection.paths {
                snapshot.controls?.appleDoublePaths = Array(paths.prefix(25))
            }
            snapshot.controls?.cameraLabel = coordinator.cameraLabels.settings.label
            snapshot.controls?.stopping = coordinator.isStopping ? true : nil
        }
        return snapshot
    }

    /// The mobile view hides a selected name that matches the card.
    /// Preserve the distinction even for a folder called A001 on card A001.
    private func selectedSourceName(cardID: String?) -> String? {
        guard let source = surface.sourceURL else { return nil }
        guard let cardID, let root = host.url(forCard: cardID) else { return source.lastPathComponent }
        if Self.same(source, root) { return host.cards[cardID]?.name }
        return source.lastPathComponent + " (folder only)"
    }

    private func volume(_ item: RemoteBackupSummary) -> String? {
        guard let url = host.url(forBackup: item.id) else { return nil }
        return DestinationVolumeLabel.mountedVolumeName(for: url)
    }

    /// A folder goes with its drive's name: "Backups" alone could be on any
    /// of them. Never read a volume here or send private parent directories.
    private func backupLabels(_ backups: [RemoteBackupSummary], selected: [String]) -> [RemoteBackupSummary] {
        func isDrive(_ backup: RemoteBackupSummary) -> Bool {
            host.url(forBackup: backup.id)?.standardizedFileURL.path == volume(backup).map { "/Volumes/" + $0 }
        }
        func withDrive(_ backup: RemoteBackupSummary) -> String {
            volume(backup).map { backup.name + " · " + $0 } ?? backup.name
        }
        let drives = backups.filter(isDrive).map(\.name)
        let labels = backups.map { backup in
            isDrive(backup) && drives.filter { $0 == backup.name }.count == 1 ? backup.name : withDrive(backup)
        }
        return zip(backups, labels).map { backup, label in
            var label = label
            if labels.filter({ $0 == label }).count > 1, !isDrive(backup), let index = selected.firstIndex(of: backup.id) {
                label += " · Backup \(index + 1)"
            }
            return RemoteBackupSummary(id: backup.id, name: label, freeBytes: backup.freeBytes,
                                       policyVerdict: backup.policyVerdict)
        }
    }

    /// The queue session's records in the Mac's run order
    /// (`queueSessionRecordOrder`); session records missing from it follow
    /// in journal order. Labelled as the Mac's History labels them.
    private func queueRows() -> [RemoteQueueRow] {
        let records = surface.transferJournal.records
        let order = surface.queueSessionRecordOrder
        let session = records.filter { surface.queueSessionRecordIDs.contains($0.id) }
        let byID = Dictionary(session.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = order.compactMap { byID[$0] }
        let ranked = Set(order)
        return (ordered + session.filter { !ranked.contains($0.id) }).map {
            Self.row($0, history: records, changed: surface.transferJournal.changedIDs.contains($0.id))
        }
    }

    /// A saved success sentence can outlive its evidence or be superseded
    /// by an earlier source fault. Never relay it after a downgrade.
    private static func historicalSummary(_ record: LocalTransferRecord, verified: Bool, history: [LocalTransferRecord]) -> String {
        // The paired screen needs the hold, not the recording filenames.
        if SourceFaultLineage.mediaConcern(for: record, in: history) != nil {
            // A saved summary may name a recording or repeat a stale success.
            // Use only classified reasons to explain a new failure remotely.
            let advice = "Keep the card. Review the source recordings and transfer details in Mac History."
            guard record.state != .completed, !record.state.showsInQueue else { return advice }
            let reason = record.failureReason.flatMap(ResultFailureReason.init(rawValue:))
                ?? record.results.lazy.filter { !$0.isSuccessStatus }.compactMap {
                    $0.failureReason.flatMap(ResultFailureReason.init(rawValue:))
                }.first
            if let reason { return reason.backupLead("A backup") + ". " + advice }
            if record.results.contains(where: { ResultOutcome(statusText: $0.status) == .checksumMismatch }) {
                return "Checksum mismatch. " + advice
            }
            switch record.state {
            case .issues where record.results.contains(where: { !$0.isSuccessStatus && !$0.isOmittedBySelection }):
                return "Some files failed to copy or verify. " + advice
            case .failed: return "Transfer failed. " + advice
            case .interrupted: return "Transfer interrupted. " + advice
            case .cancelled: return "Transfer cancelled. " + advice
            default: return advice
            }
        }
        if verified { return "Verified at transfer" }
        if TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: history) {
            return "Selected files verified. Keep the card."
        }
        if record.state == .completed {
            return "Verification cannot be confirmed. Keep the source and review History on the Mac."
        }
        return record.summary
    }

    static let changedCardSummary = "Keep the card. Verify again before erasing."

    static func row(_ record: LocalTransferRecord, history: [LocalTransferRecord], changed: Bool) -> RemoteQueueRow {
        // The queue can outlive a live claim or its connection lease.
        let verified = TransferLibraryPresentation.safetyState(for: record, in: history) == .safeToErase
        let changedSince = verified && changed
        var label = changedSince ? "Keep the card" : verified ? "Verified at transfer" : TransferLibraryPresentation.stateLabel(for: record, in: history).title
        if record.state == .queued {
            let mode = record.verificationMode == .quick ? "Quick (sizes only)" : record.verificationMode.rawValue
            let count = record.destinations.count
            label += " · " + mode + " · " + (count == 1 ? "1 backup folder" : "\(count) backup folders")
        }
        let actions = TransferLibraryPresentation.actions(for: record, history: history)
        let summary: String
        if TransferLibraryPresentation.isBlockedByPartialFile(record) {
            summary = TransferLibraryPresentation.adding(TransferLibraryPresentation.remotePartialFileNotice,
                                                         to: historicalSummary(record, verified: verified, history: history))
        } else {
            summary = actions.folderConflict ?? historicalSummary(record, verified: verified, history: history)
        }
        var row = RemoteQueueRow(recordID: record.id, title: record.title,
            stateLabel: label,
            summary: changedSince ? changedCardSummary : summary, stateRaw: record.state.rawValue)
        row.canRetry = actions.retry
        row.canExport = actions.export
        return row
    }

    /// Projects run outside the queue. Their historical result belongs here,
    /// without granting a live claim or admitting them to queue actions.
    static func lastFinished(in records: [LocalTransferRecord], session: Set<UUID>,
                             stationRecordID: UUID?) -> LocalTransferRecord? {
        records.filter { ($0.id == stationRecordID || session.contains($0.id)) && $0.endedAt != nil }
            .max { lhs, rhs in
                if lhs.endedAt == rhs.endedAt { return lhs.id != stationRecordID && rhs.id == stationRecordID }
                return lhs.endedAt! < rhs.endedAt!
            }
    }

    private func outcome() -> RemoteOutcome? {
        let station = surface.projectStation?.outcomeRecord
        guard let record = Self.lastFinished(in: surface.transferJournal.records, session: surface.queueSessionRecordIDs,
            stationRecordID: station?.projectID == nil ? nil : station?.id) else { return nil }
        let verified = TransferLibraryPresentation.safetyState(for: record, in: surface.transferJournal.records) == .safeToErase
        let changed = verified && surface.transferJournal.changedIDs.contains(record.id)
        var message = changed ? Self.changedCardSummary
            : Self.historicalSummary(record, verified: verified, history: surface.transferJournal.records)
        #if os(macOS)
        if let notice = surface.projectStation?.paraShootNotices[record.id] { message += "\n" + notice }
        #endif
        if let end = record.endedAt {
            message += " · " + end.formatted(date: .abbreviated, time: .shortened)
        }
        return RemoteOutcome(recordID: record.id, title: record.title, message: message,
                             isSuccess: verified && !changed)
    }

    /// A finished copy clears the selection. With no source chosen, the card
    /// whose copy ended last speaks for itself, under the same rules. A
    /// chosen source is the only one that may, as the device ejects it there.
    private func safetyClaim(selectedCardID: String?, revision: Int) -> RemoteSafetyClaim? {
        if surface.sourceURL != nil { return safetyClaim(cardID: selectedCardID, revision: revision) }
        let ended = Dictionary(surface.transferJournal.records.map { ($0.id, $0.endedAt ?? .distantPast) },
                               uniquingKeysWith: { first, _ in first })
        return host.cards.keys.sorted().compactMap { safetyClaim(cardID: $0, revision: revision) }
            .max { ended[$0.recordID]! < ended[$1.recordID]! }
    }

    /// Look up the newest attempt on this mount across the whole journal,
    /// then require that attempt to be visible and still backed by live checks.
    /// Match the volume identity (never just its path: another
    /// card can mount at the same path), created at or after this mount was
    /// registered (volume identity survives eject and re-insert, so an older
    /// record says nothing about what is on the card now). While any attempt
    /// uses this volume as source or backup, even outside the displayed
    /// session, withhold the live claim. A subfolder cannot clear a card.
    private func safetyClaim(cardID: String?, revision: Int) -> RemoteSafetyClaim? {
        guard let cardID, let media = host.media(forCard: cardID),
              let registeredAt = host.registeredAt(card: cardID) else { return nil }
        let records = surface.transferJournal.records
        let current = records.filter {
            $0.source.volumeID == media.volumeIdentity && $0.endedAt != nil && $0.createdAt >= registeredAt
        }
        guard let record = current.max(by: { $0.endedAt! < $1.endedAt! }),
              !current.contains(where: { $0.id != record.id && $0.endedAt == record.endedAt }),
              surface.queueSessionRecordIDs.contains(record.id),
              !surface.transferJournal.busySourceIDs.contains(record.id),
              let cardRoot = host.url(forCard: cardID),
              Self.same(record.source.url, cardRoot), surface.sourceURL.map({ Self.same($0, cardRoot) }) ?? true else { return nil }
        let verdict = TransferLibraryPresentation.safetyState(for: record, in: records)
        if verdict == .safeToErase && !surface.hasLiveCardCheck(record.id) {
            return RemoteSafetyClaim(recordID: record.id, media: media, isSafeToErase: false,
                                     wording: surface.transferJournal.notConnectedIDs.contains(record.id)
                                        ? "Verified at transfer. Run it again before erasing."
                                        : "Keep the card. Verify again before erasing.", revision: revision)
        }
        return RemoteSafetyClaim(recordID: record.id, media: media, isSafeToErase: verdict == .safeToErase,
                                 wording: verdict.title, revision: revision)
    }

    /// Notification, sound, update and crash settings stay on the Mac.
    private func settings() -> RemoteSettings {
        let general = surface.generalSettings
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var settings = RemoteSettings(
            generateASCMHL: surface.generateASCMHL,
            copyWorkers: general.copyWorkers,
            verifyWorkers: general.verifyWorkers,
            verifyWhileCopying: general.verifyWhileCopying,
            queueNewCardsAutomatically: general.queueNewCardsAutomatically,
            autoEjectWhenSafe: general.autoEjectWhenSafe,
            reportSettingsJSON: (try? encoder.encode(surface.reportSettings)) ?? Data(),
            skipFinderViewFiles: general.skipFinderViewFiles)
        if general.verifiedCardAction == .paraShoot { settings.paraShootEnabled = true }
        return settings
    }

    private static func same(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    private static func claim(_ claim: RemoteSafetyClaim, at revision: Int) -> RemoteSafetyClaim {
        RemoteSafetyClaim(recordID: claim.recordID, media: claim.media, isSafeToErase: claim.isSafeToErase,
                          wording: claim.wording, revision: revision)
    }
}

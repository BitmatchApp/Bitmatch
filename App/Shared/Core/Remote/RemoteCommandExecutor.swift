import Foundation
import BitMatchEngine

/// Runs remote commands against the coordinator's intents. Every command is
/// admitted first, so a duplicate never runs twice. Its revision and identity
/// checks happen in the same main-actor turn as the intent call. The outcome
/// is what the intent itself reports (its return value, its error, or, for
/// intents that return nothing, a postcondition read right after it), and it
/// is recorded in the admission store before it is returned. `.done` carries
/// the revisions read after the intent, so a client reconciles any concurrent
/// change from the next snapshot.
///
/// `refreshRevisions` brings `host.revisions` up to the surface as it is now
/// (the host core diffs any change still waiting for its deferred flush). It
/// runs before every revision check and before `.done` reads the revisions,
/// so a check never compares against a surface one turn old and `.done`
/// carries the revisions after the intent's own effect.
@MainActor
final class RemoteCommandExecutor {
    static let notSafeToEraseWording = "This card is not safe to erase yet."
    static let editingWording = "Finish editing the queued card on the Mac first."
    static let unrecordedOutcome = "the outcome could not be recorded; check the Mac"

    private let surface: any RemoteSurface
    private let host: RemoteHostState
    private let admission: RemoteAdmissionStore
    private let safeToErase: @MainActor (UUID, MediaIncarnation) -> Bool
    private let refreshRevisions: @MainActor () -> Void
    private let folders: RemoteFolderBrowser?
    private var starting = false

    init(surface: any RemoteSurface, host: RemoteHostState, admission: RemoteAdmissionStore, folders: RemoteFolderBrowser? = nil,
         safeToErase: @escaping @MainActor (UUID, MediaIncarnation) -> Bool,
         refreshRevisions: @escaping @MainActor () -> Void = {}) {
        self.surface = surface
        self.host = host
        self.admission = admission
        self.safeToErase = safeToErase
        self.refreshRevisions = refreshRevisions
        self.folders = folders
    }

    /// The host's revisions as of the surface now.
    private var revisions: ResourceRevisions {
        refreshRevisions()
        return host.revisions
    }

    func execute(_ command: RemoteCommand) async -> RemoteCommandOutcome {
        // A report, history or folder page has no side effect. Keep report bytes out
        // of the durable command journal, which otherwise rewrites every entry.
        switch command.body {
        case .pageHistory(let cursor): return history(after: cursor, request: command.request)
        case .requestExport(let id, let format): return await export(id, format: format, request: command.request)
        case .browseFolders(let id, let cursor):
            return await browse(id, cursor: cursor, session: command.session, request: command.request)
        default: break
        }
        let admitted: RemoteAdmissionStore.Admission
        do {
            admitted = try admission.admit(client: command.client, request: command.request,
                                           contentHash: command.contentHash)
        } catch {
            SharedLogger.error("Remote command \(command.request.rawValue) was not admitted: \(error)")
            let outcome = RemoteCommandOutcome.rejected(.hostRefused(wording: "The Mac could not record this command."))
            // A write that failed after publishing leaves the entry pending;
            // record the refusal so a retry hears the same answer.
            try? admission.complete(client: command.client, request: command.request, outcome: outcome)
            return outcome
        }
        switch admitted {
        case .duplicatePending: return .pending
        case .duplicateDone(let outcome): return outcome
        case .contentMismatch: return .rejected(.contentMismatch)
        case .admitted: break
        }
        let outcome = await run(command.body, session: command.session, request: command.request)
        do {
            try admission.complete(client: command.client, request: command.request, outcome: outcome)
        } catch is FlushAfterPublishFailure {
            // The outcome reached the file; only the folder flush is unconfirmed.
            SharedLogger.error("Remote command \(command.request.rawValue) outcome was written but not confirmed flushed")
        } catch {
            SharedLogger.error("Remote command \(command.request.rawValue) outcome was not recorded: \(error)")
            return .unknown(reason: Self.unrecordedOutcome)
        }
        return outcome
    }

    // MARK: - Bodies

    private func run(_ body: RemoteCommandBody, session: SessionID, request: RequestID) async -> RemoteCommandOutcome {
        // The only command that changes the mode, and only when asked to.
        if case .switchToCopyAndVerify = body {
            if surface.currentMode != .copyAndVerify { surface.switchMode(to: .copyAndVerify) }
            return surface.currentMode == .copyAndVerify ? done(request) : refused(Self.modeLockedWording)
        }
        guard surface.currentMode == .copyAndVerify else { return refused("Choose Copy & Verify on the Mac.") }
        if body.usesSetupValues, surface.editingSetupTransferID != nil { return refused(Self.editingWording) }
        // One executor serves every paired controller. Admission has already
        // answered retries of the same request. A different request cannot
        // take credit for a queue another operator started during an await.
        if body.startsTransfer {
            guard surface.projectStation?.inspectingBackup != true else {
                return refused("Finish checking the backup on the Mac first.")
            }
            guard !starting, !surface.queueIsRunning, !surface.isOperationInProgress,
                  surface.projectStation?.isPreparingTransferStart != true else {
                return refused("A transfer is already starting or running.")
            }
            starting = true
        }
        defer { if body.startsTransfer { starting = false } }
        switch body {
        case .project(let action, let revision):
            guard revision == revisions.selection else { return stale() }
            guard let coordinator = surface.projectStation else { return refused("Project setup is unavailable.") }
            do { try coordinator.configureRemoteProject(action); return done(request) }
            catch { return refused(error.localizedDescription) }

        case .selectSource(let cardID, let revision):
            guard revision == revisions.selection else { return stale() }
            guard let url = host.url(forCard: cardID) else { return refused("unknown card/backup") }
            return await selectSource(url, request: request)

        case .setDestinations(let backupIDs, let revision):
            guard revision == revisions.selection else { return stale() }
            return await setDestinations(backupIDs, request: request)

        case .setVerificationMode(let mode, let revision):
            guard revision == revisions.settings else { return stale() }
            guard !surface.isOperationInProgress, !surface.queueIsRunning else { return refused("A transfer is running.") }
            surface.verificationMode = mode
            surface.saveVerificationMode()
            return done(request)

        case .start(let revision):
            guard revision == revisions.selection else { return stale() }
            if let coordinator = surface.projectStation, coordinator.usesProjectWorkflow {
                guard await coordinator.startRemoteProject() else { return refused(coordinator.remoteStartProblem ?? "Review the project setup on the Mac.") }
                return done(request)
            }
            // The Mac's own Start is off here. Going on would add the card
            // without copying it.
            guard !surface.hasUnresolvedQueueRecords else { return refused(StartButtonPresentation.pausedCardBlocker) }
            let enqueued: UUID?
            do {
                enqueued = try await surface.startSetupTransfersPrepared()
            } catch {
                return refused(error.localizedDescription)
            }
            // The intent returns normally even when `startQueue()` refused to run.
            guard surface.queueIsRunning else {
                let reason = surface.queueMessage ?? "no reason given"
                return enqueued == nil ? refused("the queue did not start: \(reason)")
                                       : .unknown(reason: "enqueued; the queue did not start: \(reason)")
            }
            return done(request)

        case .enqueue(let revision):
            guard revision == revisions.selection else { return stale() }
            do {
                _ = try await surface.enqueueSelectionPrepared()
            } catch {
                return refused(error.localizedDescription)
            }
            return done(request)

        case .startQueue(let revision):
            guard revision == revisions.queue else { return stale() }
            surface.startQueue()
            guard surface.queueIsRunning else { return refused(surface.queueMessage ?? "the queue did not start") }
            return done(request)

        case .pause(let operationID):
            guard surface.stateService.currentOperationId == operationID else { return refused("no such operation") }
            await surface.pauseOperation(reason: .userRequested)
            guard surface.stateService.currentOperationId == operationID,
                  surface.stateService.currentState.isPaused else { return refused("the operation did not pause") }
            return done(request)

        case .resume(let operationID):
            guard surface.stateService.currentOperationId == operationID else { return refused("no such operation") }
            guard surface.stateService.currentState.isPaused else { return refused("operation is not paused") }
            await surface.resumeOperation()
            guard surface.stateService.currentOperationId == operationID,
                  !surface.stateService.currentState.isPaused else { return refused("the operation did not resume") }
            return done(request)

        case .cancel(let operationID):
            guard surface.cancelOperation(ifCurrentTargetID: operationID, origin: .remote) else {
                return refused("no such operation")
            }
            return done(request)

        case .retry(let recordID, let revision):
            guard revision == revisions.queue else { return stale() }
            guard let record = surface.transferJournal.records.first(where: { $0.id == recordID }) else {
                return refused("no such record")
            }
            let actions = TransferLibraryPresentation.actions(for: record, history: surface.transferJournal.records)
            if let conflict = actions.folderConflict {
                return refused(TransferLibraryPresentation.isBlockedByPartialFile(record)
                    ? TransferLibraryPresentation.remotePartialFileNotice : conflict)
            }
            guard actions.retry else {
                return refused(record.projectID == nil ? "This transfer cannot be retried." : "Review this card in its project on the Mac.")
            }
            guard let retryID = await surface.retryTransferPrepared(recordID, generateASCMHL: nil),
                  surface.transferJournal.records.contains(where: { $0.id == retryID && $0.retryOf == recordID }) else {
                return refused(surface.takeRetryRefusal() ?? "This request did not queue a retry. Check History on the Mac.")
            }
            return done(request)

        case .removeQueued(let recordID, let revision):
            guard revision == revisions.queue, surface.queueSessionRecordIDs.contains(recordID),
                  surface.transferJournal.records.contains(where: { $0.id == recordID && $0.state == .queued })
            else { return stale() }
            do {
                try surface.removeQueuedTransfer(recordID)
            } catch {
                return refused(error.localizedDescription)
            }
            return done(request)

        case .reorderQueue(let recordIDs, let revision):
            guard revision == revisions.queue else { return stale() }
            // Current clients send just the waiting IDs. Older clients can
            // include the whole session, including active and finished rows.
            let members = surface.queueSessionRecordIDs
            let waiting = Set(surface.transferJournal.records.lazy.filter {
                members.contains($0.id) && $0.state == .queued
            }.map(\.id))
            let supplied = Set(recordIDs)
            guard !waiting.isEmpty, supplied.count == recordIDs.count,
                  supplied == waiting || supplied == members else { return stale() }
            do {
                try surface.reorderWaitingTransfers(recordIDs.filter(waiting.contains))
            } catch {
                return refused(error.localizedDescription)
            }
            return done(request)

        case .eject(let cardID, let media, let recordID):
            return await eject(cardID: cardID, media: media, recordID: recordID, request: request)

        case .setSettings(let patch):
            guard patch.settingsRevision == revisions.settings else { return stale() }
            guard !surface.isOperationInProgress, !surface.queueIsRunning else { return refused("A transfer is running.") }
            if patch.autoEjectWhenSafe != nil, surface.generalSettings.verifiedCardAction == .paraShoot {
                return refused("ParaShoot handles verified cards. Change this setting on the Mac.")
            }
            guard [patch.copyWorkers, patch.verifyWorkers].compactMap({ $0 }).allSatisfy({
                (0...TransferConcurrencyPlan.maximumWorkers).contains($0)
            }) else { return refused("Unsupported worker count.") }
            if patch.generateASCMHL == true, !TransferOptionsPresentation.ascMHLEnabled(for: surface.verificationMode) {
                return refused("Choose a checksum verification mode for ASC MHL.")
            }
            var reports = surface.reportSettings
            if let data = patch.reportSettingsJSON {
                guard let incoming = try? JSONDecoder().decode(ReportPrefs.self, from: data) else { return refused("Invalid report settings.") }
                reports.makeReport = incoming.makeReport
                reports.includeThumbnails = incoming.includeThumbnails
                surface.reportSettings = reports
            }
            if let value = patch.appleDoubleEnabled { surface.projectStation?.appleDoubleSelection.enabled = value }
            if let value = patch.cameraLabel { surface.projectStation?.cameraLabels.settings.label = String(value.prefix(200)) }
            let general = surface.generalSettings
            if let value = patch.generateASCMHL { surface.generateASCMHL = value }
            if let value = patch.copyWorkers { general.copyWorkers = value }
            if let value = patch.verifyWorkers { general.verifyWorkers = value }
            if let value = patch.verifyWhileCopying { general.verifyWhileCopying = value }
            if let value = patch.autoEjectWhenSafe { general.autoEjectWhenSafe = value }
            if let value = patch.queueNewCardsAutomatically { general.queueNewCardsAutomatically = value }
            if let value = patch.skipFinderViewFiles { general.skipFinderViewFiles = value }
            return done(request)
        case .reviewPaused(let id, let revision), .skipPaused(let id, let revision):
            guard revision == revisions.queue, surface.queuePausedRecordID == id else { return stale() }
            if case .skipPaused = body {
                surface.skipPausedCardAndContinue(id)
                guard surface.queuePausedRecordID != id else { return refused("The card still needs review.") }
            } else { surface.markQueueTransferReviewed(id) }
            return done(request)
        case .answerAppleDoubleReview:
            return refused(SettingsText.Remote.companionFilesAreAutomatic)
        case .chooseFolder(let folderID, let use, let revision):
            guard revision == revisions.selection else { return stale() }
            guard let folders else { return .rejected(.unsupported(wording: "This action is unavailable.")) }
            let url: URL
            let started = ContinuousClock.now
            let check: RemoteChoiceCheck
            do {
                url = try await folders.resolve(folderID, session: session)
                check = RemoteChoiceCheck(onDisk: try folders.diskCheck(folderID, session: session)) { [surface, host] in
                    guard folders.stillOffers(folderID, session: session) else {
                        throw RemoteFolderBrowser.Refusal(wording: RemoteFolderBrowser.goneWording)
                    }
                    guard surface.currentMode == .copyAndVerify, surface.editingSetupTransferID == nil,
                          revision == host.revisions.selection else { throw CancellationError() }
                    // The device has stopped waiting, so do not surprise it.
                    guard started.duration(to: .now) < Self.choiceDeadline else {
                        throw RemoteFolderBrowser.Refusal(wording: RemoteFolderBrowser.slowWording)
                    }
                }
            } catch { return refused(error.localizedDescription) }
            // The Mac or another device can act while the folder is checked.
            guard surface.currentMode == .copyAndVerify else { return refused("Choose Copy & Verify on the Mac.") }
            if surface.editingSetupTransferID != nil { return refused(Self.editingWording) }
            switch use {
            case .source:
                guard revision == revisions.selection else { return stale() }
                return await selectSource(url, request: request, check: check)
            case .backup:
                if surface.destinationURLs.contains(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path }) {
                    return done(request)
                }
                guard revision == revisions.selection else { return stale() }
                return await addBackup(url, request: request, check: check)
            }

        case .requestExport, .pageHistory, .browseFolders, .switchToCopyAndVerify:
            return .rejected(.unsupported(wording: "This action is unavailable."))
        }
    }

    private func history(after cursor: String?, request: RequestID) -> RemoteCommandOutcome {
        let records = surface.transferJournal.records.sorted {
            ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString)
        }
        var start = 0
        if let cursor {
            guard let id = UUID(uuidString: cursor), let index = records.firstIndex(where: { $0.id == id }) else {
                return refused("History changed. Reload the first page.")
            }
            start = index + 1
        }
        let journal = surface.transferJournal
        let rows = records.dropFirst(start).prefix(25).map {
            RemoteSnapshotBuilder.row($0, history: records, changed: journal.laterCheckFailed($0.id))
        }
        do { return payload(try JSONEncoder().encode(rows), request: request) }
        catch { return refused(error.localizedDescription) }
    }

    private func browse(_ id: String?, cursor: String?, session: SessionID, request: RequestID) async -> RemoteCommandOutcome {
        guard let folders else { return .rejected(.unsupported(wording: "This action is unavailable.")) }
        do {
            return payload(try JSONEncoder().encode(await folders.page(folderID: id, cursor: cursor, session: session)),
                           request: request)
        } catch { return refused((error as? RemoteFolderBrowser.Refusal)?.wording ?? error.localizedDescription) }
    }

    private func export(_ id: UUID, format: String, request: RequestID) async -> RemoteCommandOutcome {
        let history = surface.transferJournal.records
        guard let record = history.first(where: { $0.id == id }) else { return refused("Transfer no longer in History.") }
        guard TransferLibraryPresentation.actions(for: record).export else { return refused("The transfer is still in progress.") }
        let changed = surface.transferJournal.laterCheckFailed(id)
        do {
            let data = try await Task.detached {
                switch format {
                case "pdf": return try await ReportExporter.historyPDF(record: record, history: history, includeThumbnails: false, cardChanged: changed)
                case "csv", "json": return try TransferHistoryDocument(record: record, history: history, asCSV: format == "csv", cardChanged: changed).data
                default: throw CocoaError(.fileReadUnsupportedScheme)
                }
            }.value
            return payload(data, request: request)
        } catch { return refused(error.localizedDescription) }
    }

    private func payload(_ data: Data, request: RequestID) -> RemoteCommandOutcome {
        guard data.count <= RemoteWire.maximumFrame / 2 else { return refused("This report is too large for Remote. Export it on the Mac.") }
        return .done(RemoteCommandResult(request: request, revisions: revisions, payload: data))
    }

    static let selectionChangedWording = "the selection changed on the Mac"
    static let selectionLockedWording = "selection is locked"
    static let modeLockedWording = "The Mac is busy. Try again when it finishes."

    /// Through the intent the Mac's own Setup screen uses: the staged-card
    /// check, `DestinationSelectionPolicy.evaluateSource` on the drive
    /// worker, the project lock, and a compare-and-swap against the
    /// selection captured in this turn. Its refusal is the outcome; a
    /// selection that changed meanwhile, or a lock it skipped silently, is
    /// refused too.
    /// Below the 10 seconds a device waits for its reply.
    private static let choiceDeadline: Duration = .seconds(9)

    private func selectSource(_ url: URL, request: RequestID, check: RemoteChoiceCheck? = nil) async -> RemoteCommandOutcome {
        let refusals: [String]
        do {
            refusals = try await surface.chooseSourcePrepared(
                url, worker: surface.selectionWorker, jobKey: Self.jobKey(request, "source"), check: check)
        } catch is CancellationError {
            return refused(Self.selectionChangedWording)
        } catch {
            return refused(error.localizedDescription)
        }
        if let refusal = refusals.first { return refused(refusal) }
        guard surface.sourceURL == url else { return refused(Self.selectionLockedWording) }
        return done(request)
    }

    /// Backup order is not part of the contract: the result is compared as a
    /// set. A current backup with no registered ID is one the client never
    /// saw, so it is kept rather than removed. Backups are removed as on the
    /// Mac, then added through the Setup screen's prepared intent
    /// (`DestinationSelectionPolicy.evaluateBackup` on the drive worker, the
    /// project lock, a compare-and-swap); its first refusal is reported.
    private func setDestinations(_ backupIDs: [String], request: RequestID) async -> RemoteCommandOutcome {
        var target: [URL] = []
        for id in backupIDs {
            guard let url = host.url(forBackup: id) else { return refused("unknown card/backup") }
            target.append(url)
        }
        let original = surface.destinationURLs
        let registered = Set(host.backups.keys.compactMap { host.url(forBackup: $0)?.standardizedFileURL.path })
        target += original.filter { !registered.contains($0.standardizedFileURL.path) && !target.contains($0) }
        var refusal: String?
        for url in original where !target.contains(url) {
            surface.removeDestinationFolder(url)
        }
        let added = target.filter { !original.contains($0) }
        if !added.isEmpty {
            do {
                refusal = try await surface.addBackupsPrepared(
                    added, worker: surface.selectionWorker, jobKey: Self.jobKey(request, "backup")).first
            } catch is CancellationError {
                refusal = Self.selectionChangedWording
            } catch {
                refusal = error.localizedDescription
            }
        }
        let final = Set(surface.destinationURLs)
        if final == Set(target) { return done(request) }
        if final == Set(original) { return refused(refusal ?? Self.selectionLockedWording) }
        return .unknown(reason: "backups partly changed: \(refusal ?? Self.selectionLockedWording)")
    }

    /// Adds one backup and leaves the others alone.
    private func addBackup(_ url: URL, request: RequestID, check: RemoteChoiceCheck) async -> RemoteCommandOutcome {
        do {
            if let refusal = try await surface.addBackupsPrepared(
                [url], worker: surface.selectionWorker, jobKey: Self.jobKey(request, "backup"), check: check).first {
                return refused(refusal)
            }
        } catch is CancellationError {
            return refused(Self.selectionChangedWording)
        } catch {
            return refused(error.localizedDescription)
        }
        guard surface.destinationURLs.contains(url) else { return refused(Self.selectionLockedWording) }
        return done(request)
    }

    private static func jobKey(_ request: RequestID, _ kind: String) -> String {
        "remote.\(request.rawValue.uuidString).\(kind)"
    }

    private func eject(cardID: String, media: MediaIncarnation, recordID: UUID,
                       request: RequestID) async -> RemoteCommandOutcome {
        #if os(macOS)
        guard let cardURL = host.url(forCard: cardID), host.media(forCard: cardID) == media else {
            return .rejected(.mediaChanged)
        }
        guard let record = surface.transferJournal.records.first(where: { $0.id == recordID }),
              Self.isInside(record.source.url, cardURL) else {
            return refused("record does not belong to that card")
        }
        guard safeToErase(recordID, media) else {
            return .rejected(.notSafeToErase(wording: Self.notSafeToEraseWording))
        }
        // `ejectQueueSource` answers nil for a card already unmounting, the
        // same as success. Checked in the same turn as the call, so nil below
        // means this call did the eject.
        guard !surface.ejectingQueueSourceIDs.contains(recordID) else { return refused("eject already in progress") }
        if let failure = await surface.ejectQueueSource(recordID, using: { [weak self] url in
            let stillEligible = await MainActor.run {
                guard let self else { return false }
                return self.host.media(forCard: cardID) == media && self.safeToErase(recordID, media)
            }
            guard stillEligible else { return "The card changed before ejection." }
            return await CardEjectService.eject(url)
        }) {
            return refused(failure)
        }
        return done(request)
        #else
        return .rejected(.unsupported(wording: "eject is Mac-only"))
        #endif
    }

    /// True when `source` is `card` or a folder inside it, compared by whole
    /// path components so "/Volumes/A0010" is not inside "/Volumes/A001".
    static func isInside(_ source: URL, _ card: URL) -> Bool {
        let sourceParts = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let cardParts = card.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return sourceParts.starts(with: cardParts)
    }

    // MARK: - Outcomes

    /// The revisions after the intent's own effect.
    private func done(_ request: RequestID) -> RemoteCommandOutcome {
        .done(RemoteCommandResult(request: request, revisions: revisions, payload: nil))
    }

    private func stale() -> RemoteCommandOutcome {
        .rejected(.staleRevision(current: revisions))
    }

    private func refused(_ wording: String) -> RemoteCommandOutcome {
        .rejected(.hostRefused(wording: wording))
    }
}

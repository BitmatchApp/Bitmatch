import Foundation
import BitMatchEngine

/// A live result lives only as long as the verification that produced it.
/// History, a bookmark, and a later folder scan cannot mint a new one.
struct LiveCardCheck: Sendable {
    let unchanged: @Sendable (LocalTransferRecord, @Sendable () throws -> Void) throws -> Bool

    init(_ evidence: LiveTransferEvidence) {
        unchanged = { record, check in
            try evidence.unchanged(source: record.source, destinations: record.destinations, checkCancellation: check)
        }
    }

    @MainActor
    func validate(_ record: LocalTransferRecord, using worker: DriveAccessWorker, jobKey: String,
                  stillCurrent: @MainActor () -> Bool = { true }) async throws -> Bool {
        let keys = Set(([record.source] + record.destinations).map { DriveAccessWorker.mountKey(for: $0.url) })
        // Queue pressure says nothing about file identity. Wait outside
        // the bounded worker queue, respecting replacement and cancellation.
        var delay = 50
        while stillCurrent() {
            try Task.checkCancellation()
            do {
                return try await worker.performCancellable(mountKeys: keys, jobKey: jobKey) { check in
                    try unchanged(record, check)
                }
            } catch DriveAccessWorker.WorkerError.busy {
                try await Task.sleep(for: .milliseconds(delay))
                delay = min(500, delay * 2)
            }
        }
        throw CancellationError()
    }

    init(unchanged: @escaping @Sendable (LocalTransferRecord, @Sendable () throws -> Void) throws -> Bool) {
        self.unchanged = unchanged
    }
}

extension LocalTransferJournal {
    /// A waiting transfer temporarily reserves its volume. Starting a new
    /// read or writing onto the card permanently retires the old check, even
    /// if the new job fails or the operator later hides or deletes its row.
    func retireChecksUsed(by job: LocalTransferRecord) {
        guard !liveChecks.isEmpty else { return }
        let locations = [job.source] + job.destinations
        let volumes = Set(locations.compactMap(\.volumeID))
        let mounts = Set((locations.map(\.url) + [job.runSourceURL].compactMap { $0 }
            + (job.runDestinationURLs ?? [])).map { DriveAccessWorker.mountKey(for: $0) })
        for record in records where liveChecks[record.id] != nil && record.id != job.id {
            let path = DriveAccessWorker.mountKey(for: record.source.url)
            let isVolume = path.hasPrefix("/Volumes/") && path == record.source.url.path
            if mounts.contains(path) || (isVolume && record.source.volumeID.map(volumes.contains) == true) {
                retireCheck(record.id)
            }
        }
    }

    func retireCheck(_ id: UUID) {
        guard liveChecks.removeValue(forKey: id) != nil else { return }
        observations[id] = nil
        pendingChecks[id] = nil
        objectWillChange.send()
    }

    func canRecheck(_ id: UUID) -> Bool {
        liveChecks[id] != nil && historyAvailable && persistenceError == nil
    }

    func hasLiveCheck(_ id: UUID) -> Bool {
        canRecheck(id) && pendingChecks[id] == nil
    }

    /// Run a new check immediately before acting. Never trust an earlier UI
    /// probe. Earlier results arriving after a newer check cannot revive it.
    func recheck(_ id: UUID, using worker: DriveAccessWorker, background: Bool = false) async -> Bool {
        guard let validation = liveChecks[id],
              let record = records.first(where: { $0.id == id }), record.state == .completed else { return false }
        // Coalesce mount and file notifications on a slow volume. They
        // cannot substitute for the separate last check before an action.
        let key = background ? "live-card.refresh.\(id)" : "live-card.action.\(id)"
        let ticket = pendingChecks[id]
        do {
            let unchanged = try await validation.validate(record, using: worker, jobKey: key) {
                self.canRecheck(id) && self.pendingChecks[id] == ticket
            }
            guard unchanged else { retireCheck(id); return false }
            return !Task.isCancelled && liveChecks[id] != nil
                && records.first(where: { $0.id == id })?.revision == record.revision
        } catch is CancellationError {
            return false
        } catch {
            retireCheck(id)
            return false
        }
    }

    func observeVerifiedFiles(_ id: UUID, using worker: DriveAccessWorker) {
        guard liveChecks[id] != nil, let record = records.first(where: { $0.id == id }),
              TransferLibraryPresentation.safetyState(for: record, in: records) == .safeToErase else { return }
        let source = record.source.url
        observations[id] = LiveCardObservation(record: record) { [weak self, weak worker] event in
            guard let self, let worker, self.liveChecks[id] != nil else { return }
            if event {
                self.refreshLiveChecks(for: source, using: worker)
            } else if self.pendingChecks[id] == nil {
                Task { [weak self] in _ = await self?.recheck(id, using: worker, background: true) }
            }
        }
    }

    /// A fresh selection, mount change or foreground transition withdraws
    /// the claim synchronously, before any work is queued on slow media.
    func refreshLiveChecks(for source: URL? = nil, using worker: DriveAccessWorker) {
        guard !liveChecks.isEmpty else { return }
        for record in records where liveChecks[record.id] != nil {
            if let source, record.source.url.standardizedFileURL != source.standardizedFileURL { continue }
            let id = record.id
            let ticket = UUID()
            pendingChecks[id] = ticket
            objectWillChange.send()
            Task { [weak self] in
                guard let self, self.pendingChecks[id] == ticket else { return }
                let valid = await self.recheck(id, using: worker, background: true)
                guard self.pendingChecks[id] == ticket else { return }
                if !valid { self.retireCheck(id) }
                self.pendingChecks[id] = nil
                self.objectWillChange.send()
            }
        }
    }
}

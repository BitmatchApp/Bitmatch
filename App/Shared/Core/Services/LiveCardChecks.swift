import Foundation
import BitMatchEngine
#if os(macOS)
import Darwin
#endif

/// A live result lives only as long as the verification that produced it.
/// History, a bookmark, and a later folder scan cannot mint a new one.
struct LiveCardCheck: Sendable {
    typealias Finding = LiveTransferEvidence.Finding
    private let find: @Sendable (LocalTransferRecord, @Sendable () throws -> Void) throws -> Finding

    init(_ evidence: LiveTransferEvidence) {
        find = { record, check in
            try evidence.check(source: record.source, destinations: record.destinations, checkCancellation: check)
        }
    }

    @MainActor
    func validate(_ record: LocalTransferRecord, using worker: DriveAccessWorker, jobKey: String,
                  stillCurrent: @MainActor () -> Bool = { true }) async throws -> Finding {
        let keys = Set(([record.source] + record.destinations).map { DriveAccessWorker.mountKey(for: $0.url) })
        // Queue pressure says nothing about file identity. Wait outside
        // the bounded worker queue, respecting replacement and cancellation.
        var delay = 50
        while stillCurrent() {
            try Task.checkCancellation()
            do {
                return try await worker.performCancellable(mountKeys: keys, jobKey: jobKey) { check in
                    try find(record, check)
                }
            } catch DriveAccessWorker.WorkerError.busy {
                try await Task.sleep(for: .milliseconds(delay))
                delay = min(500, delay * 2)
            }
        }
        throw CancellationError()
    }

    init(unchanged: @escaping @Sendable (LocalTransferRecord, @Sendable () throws -> Void) throws -> Bool) {
        find = { record, check in try unchanged(record, check) ? .unchanged : .changed }
    }
}

/// A folder as Check read it, to notice another card at the same path.
struct CheckedFolder: Sendable {
    let url: URL
    /// Nil where the system cannot name the folder, as on some shares.
    private let identity: LocalTransferResource?

    init(url: URL, readsIdentity: Bool = true) {
        self.url = url
        if readsIdentity, let resource = try? LocalTransferResource(url: url), Self.matches(resource, url) {
            identity = resource
        } else {
            identity = nil
        }
    }

    var isStillThere: Bool {
        if let identity { return Self.matches(identity, url) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func matches(_ resource: LocalTransferResource, _ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (try? resource.validateIdentity(at: url)) != nil
    }
}

/// Asks the system's mount table, which does not touch a local drive.
enum VolumePresence {
    static func isUnmounted(_ url: URL, resource: LocalTransferResource? = nil, mountPoints: Set<String>? = nil) -> Bool {
        let path = url.standardizedFileURL.path
        #if os(macOS)
        // Only a selection under /Volumes has a mount point to lose. A folder
        // missing from a drive that is still mounted is a change.
        let parts = path.split(separator: "/")
        guard parts.count > 1, parts[0] == "Volumes" else { return false }
        let key = "/Volumes/\(parts[1])"
        guard let mounted = mountPoints ?? currentMountPoints() else { return false }
        return !mounted.contains(key)
        #else
        // iPhone and iPad hide the mount table. A missing whole card or drive
        // was unplugged; a missing folder could have been deleted, so it is
        // not assumed. Without access a connected card also looks missing.
        let parts = path.split(separator: "/")
        guard let live = parts.firstIndex(of: "LiveFiles"), parts.count == live + 3 else { return false }
        if let access = try? resource?.beginReadAccess() {
            access.release()
            return false
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return !FileManager.default.fileExists(atPath: path)
        #endif
    }

    /// Asks the mount table only. Unknown counts as a local drive.
    static func isOnShare(_ url: URL, mounts: [String: Bool]? = nil) -> Bool {
        shareMount(for: url, mounts: mounts) != nil
    }

    /// For the locations of a run that had a share among them. Either no share
    /// is mounted there now, or one stays in the table after its server has gone.
    static func isShareGone(_ urls: [URL]) -> Bool {
        #if os(macOS)
        let shares = Set(urls.compactMap { shareMount(for: $0) })
        return shares.isEmpty || shares.contains { shareStoppedAnswering(at: $0) }
        #else
        return false
        #endif
    }

    private static func shareMount(for url: URL, mounts: [String: Bool]? = nil) -> String? {
        #if os(macOS)
        guard let localMounts = mounts ?? mountTable() else { return nil }
        let path = url.standardizedFileURL.path
        let mount = localMounts.keys
            .filter { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") }
            .max { $0.utf8.count < $1.utf8.count }
        return mount.flatMap { localMounts[$0] == false ? $0 : nil }
        #else
        return nil
        #endif
    }

    #if os(macOS)
    /// Reads the share. Only asked after a check there has failed.
    private static func shareStoppedAnswering(at mount: String) -> Bool {
        guard let folder = opendir(mount) else { return isConnectionLoss(errno) }
        defer { closedir(folder) }
        errno = 0
        return readdir(folder) == nil && isConnectionLoss(errno)
    }

    static func isConnectionLoss(_ code: Int32) -> Bool {
        [ENOTCONN, ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH,
         ECONNRESET, ECONNABORTED, EPIPE, ESTALE, ENXIO, EIO].contains(code)
    }

    private static func currentMountPoints() -> Set<String>? {
        mountTable().map { Set($0.keys) }
    }

    /// Every mount point, and whether its volume is local.
    private static func mountTable() -> [String: Bool]? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return nil }
        // Room for a drive that mounts between the two calls.
        var stats = Array(repeating: Darwin.statfs(), count: Int(count) + 8)
        let filled = getfsstat(&stats, Int32(stats.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        guard filled > 0 else { return nil }
        return Dictionary(stats.prefix(Int(filled)).map { stat in
            (withUnsafeBytes(of: stat.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) },
             stat.f_flags & UInt32(MNT_LOCAL) != 0)
        }, uniquingKeysWith: { _, last in last })
    }
    #endif
}

extension LocalTransferJournal {
    /// A waiting transfer temporarily reserves its volume. Starting a new
    /// read or writing onto the card permanently retires the old check, even
    /// if the new job fails or the operator later hides or deletes its row.
    func retireChecksUsed(by job: LocalTransferRecord) {
        guard !liveChecks.isEmpty || !notConnectedIDs.isEmpty else { return }
        let locations = [job.source] + job.destinations
        let volumes = Set(locations.compactMap(\.volumeID))
        let mounts = Set((locations.map(\.url) + [job.runSourceURL].compactMap { $0 }
            + (job.runDestinationURLs ?? [])).map { DriveAccessWorker.mountKey(for: $0) })
        for record in records where (liveChecks[record.id] != nil || notConnectedIDs.contains(record.id)) && record.id != job.id {
            let path = DriveAccessWorker.mountKey(for: record.source.url)
            let isVolume = path.hasPrefix("/Volumes/") && path == record.source.url.path
            guard mounts.contains(path) || (isVolume && record.source.volumeID.map(volumes.contains) == true) else { continue }
            if job.destinations.contains(where: { Self.isSameVolume($0, as: record.source) }) {
                // New files went onto the card. It is no longer what was verified.
                markChanged(record.id)
            } else {
                // The card is being read again, or another card took its name.
                // Neither is a problem with what was verified.
                retireCheck(record.id, notConnected: true)
            }
        }
    }

    /// Cards share names, so two known identities outrank a matching path.
    /// A folder on the Mac's own disk shares its volume with everything else
    /// there, so only its path can say it was written to.
    private static func isSameVolume(_ lhs: LocalTransferResource, as rhs: LocalTransferResource) -> Bool {
        if rhs.url.path.hasPrefix("/Volumes/"), let left = lhs.volumeID, let right = rhs.volumeID { return left == right }
        return DriveAccessWorker.mountKey(for: lhs.url) == DriveAccessWorker.mountKey(for: rhs.url)
    }

    /// `notConnected` only when the card or a backup is known to be gone.
    /// Any other reason keeps, or brings back, the warning.
    func retireCheck(_ id: UUID, notConnected: Bool = false) {
        let hadCheck = liveChecks.removeValue(forKey: id) != nil
        if notConnected {
            guard hadCheck else { return }
            notConnectedIDs.insert(id)
        } else {
            guard notConnectedIDs.remove(id) != nil || hadCheck else { return }
        }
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
    /// `attempt` counts the checks that already failed on a network share.
    func recheck(_ id: UUID, using worker: DriveAccessWorker, background: Bool = false, attempt: Int = 0) async -> Bool {
        guard let validation = liveChecks[id],
              let record = records.first(where: { $0.id == id }), record.state == .completed else { return false }
        // Coalesce mount and file notifications on a slow volume. They
        // cannot substitute for the separate last check before an action.
        let key = background ? "live-card.refresh.\(id)" : "live-card.action.\(id)"
        let ticket = pendingChecks[id]
        do {
            let finding = try await validation.validate(record, using: worker, jobKey: key) {
                self.canRecheck(id) && self.pendingChecks[id] == ticket
            }
            guard finding == .unchanged else {
                markChanged(id, forGood: finding != .cardFilesRemoved && finding != .backupTouched)
                return false
            }
            return !Task.isCancelled && liveChecks[id] != nil
                && records.first(where: { $0.id == id })?.revision == record.revision
        } catch is CancellationError {
            return false
        } catch let error where ResultFailureReason.sawChangedCard(error) {
            // A backup that is gone as well must not hide it.
            markChanged(id, forGood: true)
            return false
        } catch {
            // Withdraw the claim before asking why the check failed.
            let hold = ticket ?? UUID()
            pendingChecks[id] = hold
            objectWillChange.send()
            let gone = await wasUnplugged(record)
            // A newer check owns the answer now.
            guard liveChecks[id] != nil, pendingChecks[id] == hold else { return false }
            let watchesShare = observations[id]?.watchesShare == true
            if !gone, watchesShare, attempt < sharePauses.count {
                checkAgain(id, after: sharePauses[attempt], attempt: attempt + 1, using: worker)
                return false
            }
            var lostShare = false
            if !gone, watchesShare {
                let urls = ([record.runSourceURL ?? record.source.url]
                    + (record.runDestinationURLs ?? record.destinations.map(\.url)))
                let isShareGone = isShareGone
                lostShare = await Task.detached(operation: { isShareGone(urls) }).value
                guard liveChecks[id] != nil, pendingChecks[id] == hold else { return false }
            }
            if gone || lostShare {
                retireCheck(id, notConnected: true)
            } else {
                #if os(iOS)
                // The cause is unknown here, so warn without recording a change.
                withdrawWithoutAnswer(id)
                #else
                markChanged(id)
                #endif
            }
            return false
        }
    }

    /// A share needs a moment after sleep or a network drop. The row shows
    /// that it is being checked, not "Safe to erase", until there is an answer.
    private func checkAgain(_ id: UUID, after pause: Duration, attempt: Int, using worker: DriveAccessWorker) {
        // A new ticket, so that whoever asked for the failed check leaves the
        // row to this one.
        let ticket = UUID()
        pendingChecks[id] = ticket
        objectWillChange.send()
        Task { [weak self] in
            // Time asleep does not count. The network is not back yet then.
            try? await Task.sleep(for: pause, clock: .suspending)
            await self?.finishPendingCheck(id, ticket: ticket, attempt: attempt, using: worker)
        }
    }

    private func finishPendingCheck(_ id: UUID, ticket: UUID, attempt: Int = 0, using worker: DriveAccessWorker) async {
        guard pendingChecks[id] == ticket else { return }
        let valid = await recheck(id, using: worker, background: true, attempt: attempt)
        guard pendingChecks[id] == ticket else { return }
        // `recheck` already recorded a change. Anything left is unknown.
        if !valid { withdrawWithoutAnswer(id) }
        pendingChecks[id] = nil
        objectWillChange.send()
    }

    /// `forGood` marks every later report too, even after the row was cleared.
    /// Only a difference that a check saw may do that. A read error, a later
    /// transfer onto the same drive, a file that was only touched, or clips deleted from a card that was
    /// safe to erase say nothing against the transfer.
    private func markChanged(_ id: UUID, forGood: Bool = false) {
        guard liveChecks[id] != nil || notConnectedIDs.contains(id) else { return }
        changedIDs.insert(id)
        if forGood { changedForGoodIDs.insert(id) }
        retireCheck(id)
        onChangedCard?()
    }

    /// "Check a backup" failed. If it found a recorded file that differs, is
    /// gone or cannot be read, every screen and later report must know it.
    func noteFailedBackupCheck(_ id: UUID, backup index: Int, error: any Error) async {
        // A read error may pass, so only a difference is kept for good.
        let forGood: Bool
        switch error {
        case BackupRecoveryError.changed(let path):
            // The check names one of these only when every other file matched.
            guard let record = records.first(where: { $0.id == id }), !Self.isFinderMetadata(path, in: record) else { return }
            forGood = true
        case is BackupRecoveryError, is LocalTransferJournalError, is CancellationError:
            // These say nothing against a file.
            return
        default:
            forGood = false
        }
        guard let record = records.first(where: { $0.id == id }),
              record.destinations.indices.contains(index) else { return }
        // A drive that left during the check says nothing about its files.
        let backup = record.destinations[index]
        func isReachable() async -> Bool {
            await Task.detached(operation: { (try? backup.beginReadAccess()) != nil }).value
        }
        guard await isReachable() else { return }
        if !forGood {
            // A share can fail for a moment. Say only that there is no answer.
            if VolumePresence.isOnShare(backup.url) {
                withdrawWithoutAnswer(id)
                return
            }
            // A drive can look connected for a moment after it has gone.
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(500))
                guard await isReachable() else { return }
            }
        }
        changedIDs.insert(id)
        if forGood { changedForGoodIDs.insert(id) } else { unreadableBackupIDs.insert(id) }
        retireCheck(id)
        objectWillChange.send()
        onChangedCard?()
    }

    /// Finder's "._" files are small. A recording can have such a name too.
    static func isFinderMetadata(_ path: String, in record: LocalTransferRecord) -> Bool {
        BackupRecoveryPlan.isFinderFile(path)
            && !((path as NSString).lastPathComponent.hasPrefix("._") && record.results.contains { $0.size >= 65_536 && ($0.path == path || $0.path.hasSuffix("/" + path)) })
    }

    private func withdrawWithoutAnswer(_ id: UUID) {
        guard liveChecks[id] != nil else { return }
        unansweredIDs.insert(id)
        retireCheck(id)
        // An old notice may not go on calling the card safe.
        onChangedCard?()
    }

    /// The project's cards that were found changed after their copy.
    func changedCards(projectID: UUID) -> Set<UUID> {
        Set(records.filter { $0.projectID == projectID && laterCheckFailed($0.id) }.compactMap(\.projectCardID))
    }

    /// The saved verdict was good, but the row asks to keep the card now.
    func claimWasWithdrawn(_ id: UUID) -> Bool {
        changedIDs.contains(id) || unansweredIDs.contains(id)
    }

    /// Reads can fail a moment before the system lists the drive as gone, so
    /// look again briefly before calling the failure a real problem.
    private func wasUnplugged(_ record: LocalTransferRecord) async -> Bool {
        let volumes = [(record.runSourceURL ?? record.source.url, record.source)]
            + Array(zip(record.runDestinationURLs ?? record.destinations.map(\.url), record.destinations))
        let isUnmounted = isUnmounted
        for attempt in 0..<4 {
            // A drive that stopped answering must not hold up the window.
            if await Task.detached(operation: { volumes.contains { isUnmounted($0.0, $0.1) } }).value { return true }
            guard attempt < 3 else { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    /// Call once the verdict is saved, before the first suspension.
    func observeVerifiedFiles(_ id: UUID, using worker: DriveAccessWorker) {
        guard liveChecks[id] != nil, let record = records.first(where: { $0.id == id }),
              TransferLibraryPresentation.safetyState(for: record, in: records) == .safeToErase else {
            stopWatchingFiles(id)
            return
        }
        if observations[id] == nil { watchFiles(of: record, using: worker) }
        if changedBeforeVerdictIDs.remove(id) != nil {
            refreshLiveChecks(for: record.source.url, using: worker)
        }
    }

    func stopWatchingFiles(_ id: UUID) {
        observations[id] = nil
        changedBeforeVerdictIDs.remove(id)
    }

    /// Call before the last check of a run. A change during that check, or
    /// before the verdict is saved, then still asks for another one.
    func watchFiles(of record: LocalTransferRecord, using worker: DriveAccessWorker) {
        let id = record.id
        let source = record.source.url
        changedBeforeVerdictIDs.remove(id)
        observations[id] = LiveCardObservation(record: record) { [weak self, weak worker] event in
            guard let self, let worker, self.observations[id] != nil else { return }
            guard self.liveChecks[id] != nil else {
                if event { self.changedBeforeVerdictIDs.insert(id) }
                return
            }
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
            Task { [weak self] in await self?.finishPendingCheck(id, ticket: ticket, using: worker) }
        }
    }
}

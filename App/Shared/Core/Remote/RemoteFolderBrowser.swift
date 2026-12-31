import Foundation
import BitMatchEngine

/// A drive or shared folder the Mac offers for browsing.
struct RemoteFolderRoot: Hashable, Sendable {
    let kind: RemoteFolderEntry.Kind
    let name: String
    let url: URL
    var freeBytes: Int64?
    var totalBytes: Int64?
    var isCard = false
    var volumeID: String?

    /// Free space moves all the time and does not make it another drive.
    func isSamePlace(as other: RemoteFolderRoot) -> Bool {
        kind == other.kind && url == other.url && volumeID == other.volumeID
    }
}

/// Lets a paired device look through the Mac's drives and shared folders.
/// Paths stay here: a device gets opaque IDs that belong to its session and
/// end with it, with the drive, or when a folder stops being shared.
/// Read-only. Every disk call runs on a small worker of its own, so a stuck
/// drive holds up neither transfers nor the other drives.
@MainActor
final class RemoteFolderBrowser {
    struct Refusal: LocalizedError, Equatable {
        let wording: String
        var errorDescription: String? { wording }
    }

    nonisolated static let goneWording = "That folder is no longer available. Go back and choose it again."
    nonisolated static let replacedWording = "The drive changed. Go back and choose it again."
    nonisolated static let slowWording = "That drive isn’t responding."
    nonisolated static let busyWording = "The Mac is still reading its drives. Try again."
    nonisolated static let changedWording = "This folder changed. Go back and open it again."
    nonisolated static let deniedWording = "BitMatch can’t open that folder. Allow access on the Mac."
    nonisolated static let tooManyWording = "This folder has too many folders to show here. Choose it on the Mac."
    static let pageSize = 200
    /// Above the most folders one listing can hold.
    static let idLimit = 25_000

    private struct Folder {
        let root: RemoteFolderRoot
        let components: [String]
        /// The mounted volume when the device first opened this root.
        var identity: String?
        var url: URL { components.reduce(root.url) { $0.appendingPathComponent($1, isDirectory: true) } }
    }

    private struct Session {
        var folders: [String: Folder] = [:]
        var order: [String] = []
        /// The folder being paged, so later pages match the first one. Read
        /// again when the device has been in another folder since.
        var listing: (folderID: String, folders: [String], fileCount: Int)?
    }

    private let worker: DriveAccessWorker
    private let deadline: Duration
    private let identity: @Sendable (URL) -> String?
    private let namespace = UUID().uuidString
    private var roots: [RemoteFolderRoot] = []
    private var needsDriveAccess = false
    private var sessions: [SessionID: Session] = [:]
    private var jobs: [SessionID: Set<String>] = [:]

    /// `deadline` stays below the controller's 10-second wait for a reply.
    init(worker: DriveAccessWorker = DriveAccessWorker(maxConcurrent: 3, maxQueued: 12, useBlockingThreads: true),
         deadline: Duration = .seconds(7), identity: @escaping @Sendable (URL) -> String?) {
        self.worker = worker
        self.deadline = deadline
        self.identity = identity
    }

    /// True when a device would see another list. Free space alone is not that.
    @discardableResult
    func setRoots(_ new: [RemoteFolderRoot], needsDriveAccess: Bool) -> Bool {
        let changed = needsDriveAccess != self.needsDriveAccess || new.count != roots.count
            || !zip(new, roots).allSatisfy { $0.isSamePlace(as: $1) && $0.name == $1.name && $0.isCard == $1.isCard }
        self.needsDriveAccess = needsDriveAccess
        let removed = roots.filter { old in !new.contains { $0.isSamePlace(as: old) } }
        roots = new
        guard !removed.isEmpty else { return changed }
        for id in sessions.keys {
            let ended = sessions[id]!.folders.filter { entry in
                removed.contains { $0.isSamePlace(as: entry.value.root) }
            }.keys
            for folder in ended { sessions[id]?.folders[folder] = nil }
            sessions[id]?.order.removeAll { ended.contains($0) }
            if let listing = sessions[id]?.listing, ended.contains(listing.folderID) { sessions[id]?.listing = nil }
        }
        return changed
    }

    func forget(session: SessionID) {
        sessions[session] = nil
        for job in jobs.removeValue(forKey: session) ?? [] { worker.cancel(jobKey: job) }
    }

    /// Nil lists the drives and shared folders, without touching a disk.
    func page(folderID: String?, cursor: String?, session: SessionID) async throws -> RemoteFolderPage {
        guard let folderID else {
            let entries = roots.map { root in
                RemoteFolderEntry(id: issue(Folder(root: root, components: []), to: session), name: root.name,
                                  kind: root.kind, freeBytes: root.freeBytes, totalBytes: root.totalBytes,
                                  isCard: root.isCard)
            }
            return RemoteFolderPage(entries: entries, nextCursor: nil, fileCount: nil,
                                    isWholeDrive: false, needsDriveAccess: needsDriveAccess)
        }
        let folder = try known(folderID, in: session)
        let listing: (folders: [String], fileCount: Int)
        if cursor != nil, let paged = sessions[session]?.listing, paged.folderID == folderID {
            listing = (paged.folders, paged.fileCount)
        } else {
            let read = try await list(folder, folderID: folderID, session: session)
            listing = (read.folders, read.fileCount)
        }
        // The cursor is the last name shown, so a folder read again goes on
        // from the same place. By bytes: "é" can be spelled two ways, and
        // some drives hold both.
        var start = 0
        if let cursor {
            guard let last = listing.folders.firstIndex(where: { $0.utf8.elementsEqual(cursor.utf8) }) else { throw Refusal(wording: Self.changedWording) }
            start = last + 1
        }
        let opened = try known(folderID, in: session)
        let end = min(start + Self.pageSize, listing.folders.count)
        let entries = listing.folders[start..<end].map { name in
            let child = Folder(root: opened.root, components: opened.components + [name], identity: opened.identity)
            return RemoteFolderEntry(id: issue(child, to: session, keeping: folderID), name: name, kind: .folder)
        }
        return RemoteFolderPage(entries: entries, nextCursor: end < listing.folders.count ? listing.folders[end - 1] : nil,
                                fileCount: listing.fileCount,
                                isWholeDrive: opened.root.kind == .drive && opened.components.isEmpty,
                                needsDriveAccess: false)
    }

    private func list(_ folder: Folder, folderID: String, session: SessionID) async throws -> RemoteFolderReader.Listing {
        let (root, components, identity) = (folder.root.url, folder.components, identity)
        let (mounted, listing) = try await run(folder, session: session, key: "list.\(folderID)") { check in
            let before = identity(root)
            let listing = try RemoteFolderReader.list(root: root, components: components, check: check)
            // The drive can be swapped while a long folder is read.
            guard identity(root) == before else { throw Refusal(wording: Self.replacedWording) }
            return (before, listing)
        }
        let current = try known(folderID, in: session)
        guard let mounted, current.identity == nil || current.identity == mounted,
              // Nor may the first look find another drive than the one listed.
              current.root.volumeID.map({ mounted.hasSuffix($0) }) ?? true else {
            throw Refusal(wording: Self.replacedWording)
        }
        sessions[session]?.folders[folderID]?.identity = mounted
        sessions[session]?.listing = (folderID, listing.folders, listing.fileCount)
        return listing
    }

    /// The folder behind an ID, checked on disk again: same mounted volume,
    /// still a folder, no link on the way. Only a folder the device opened,
    /// or one listed inside it, can be chosen.
    func resolve(_ folderID: String, session: SessionID) async throws -> URL {
        let folder = try known(folderID, in: session)
        let check = try diskCheck(folderID, session: session)
        try await run(folder, session: session, key: "choose") { _ in try check() }
        return try known(folderID, in: session).url
    }

    /// The same check as a blocking call, for the worker that makes the
    /// choice to run again just before it.
    func diskCheck(_ folderID: String, session: SessionID) throws -> @Sendable () throws -> Void {
        let folder = try known(folderID, in: session)
        guard let expected = folder.identity else { throw Refusal(wording: Self.goneWording) }
        let (root, components, identity) = (folder.root.url, folder.components, identity)
        return {
            guard identity(root) == expected else { throw Refusal(wording: Self.replacedWording) }
            do { try RemoteFolderReader.validate(root: root, components: components) } catch { throw Self.refusal(for: error) }
            guard identity(root) == expected else { throw Refusal(wording: Self.replacedWording) }
        }
    }

    /// Whether the ID still stands: its session is connected and its drive
    /// or shared folder is still offered.
    func stillOffers(_ folderID: String, session: SessionID) -> Bool { sessions[session]?.folders[folderID] != nil }

    // MARK: - IDs

    private func known(_ id: String, in session: SessionID) throws -> Folder {
        guard let folder = sessions[session]?.folders[id] else { throw Refusal(wording: Self.goneWording) }
        return folder
    }

    private func issue(_ folder: Folder, to session: SessionID, keeping open: String? = nil) -> String {
        let id = UUID().uuidString
        var state = sessions[session] ?? Session()
        state.folders[id] = folder
        state.order.append(id)
        if state.order.count > Self.idLimit, let oldest = state.order.firstIndex(where: { $0 != open }) {
            state.folders[state.order.remove(at: oldest)] = nil
        }
        sessions[session] = state
        return id
    }

    // MARK: - Disk

    /// A blocked call cannot be stopped, so past the deadline only the wait
    /// ends; the call keeps its own drive's slot until it returns.
    private func run<Value: Sendable>(
        _ folder: Folder, session: SessionID, key: String,
        _ body: @escaping @Sendable (@Sendable () throws -> Void) throws -> Value
    ) async throws -> Value {
        let mount = DriveAccessWorker.mountKey(for: folder.root.url)
        let key = "\(namespace).\(session.rawValue.uuidString).\(key)"
        jobs[session, default: []].insert(key)
        defer { jobs[session]?.remove(key) }
        let started = ContinuousClock.now
        let work = Task { try await worker.performCancellable(mountKeys: [mount], jobKey: key, operation: body) }
        let deadline = deadline
        let timer = Task {
            try await Task.sleep(for: deadline)
            work.cancel()
            return
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch where error is CancellationError || error is DriveAccessWorker.WorkerError {
            // Stopped by the deadline, or by a full queue or a newer request.
            throw Refusal(wording: started.duration(to: .now) >= deadline ? Self.slowWording : Self.busyWording)
        } catch {
            throw Self.refusal(for: error)
        }
    }

    private nonisolated static func refusal(for error: Error) -> Refusal {
        switch error {
        case let refusal as Refusal: refusal
        case RemoteFolderReader.Failure.notPermitted: Refusal(wording: deniedWording)
        case RemoteFolderReader.Failure.tooManyFolders: Refusal(wording: tooManyWording)
        default: Refusal(wording: goneWording)
        }
    }
}

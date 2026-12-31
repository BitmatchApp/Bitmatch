import AppKit
import BitMatchEngine
import Foundation

/// The Mac's own folders that paired devices may look through. Each is chosen
/// once in the open panel; its bookmark is saved, and access is held while the
/// folder is shared, so copies from or to it work after a relaunch.
@MainActor
final class MacRemoteFolders: ObservableObject {
    struct Shared: Identifiable, Equatable {
        let id: UUID
        let name: String
        /// Nil while the folder cannot be opened, such as on a missing drive.
        let url: URL?
        var isAvailable: Bool { url != nil }
    }

    private struct Saved: Codable, Sendable {
        let id: UUID
        let name: String
        var bookmark: Data
    }

    private struct Opened: Sendable {
        let saved: Saved
        let lease: MacSecurityScopeLease?
        let url: URL?
    }

    static let key = "BitMatchRemoteSharedFolders"

    @Published private(set) var folders: [Shared] = []
    private var saved: [Saved] = []
    /// Dropping a lease can end its access.
    private var leases: [UUID: MacSecurityScopeLease] = [:]
    private let defaults: UserDefaults
    private let worker: DriveAccessWorker
    private let patience: Duration
    private var loading: Task<Void, Never>?
    /// A drive came or went while the folders were being opened.
    private var changedMeanwhile = false
    /// Access to folders no longer shared. A copy from or to one can be
    /// chosen or running, so it is kept until BitMatch quits.
    private var retired: [MacSecurityScopeLease] = []
    private var stopped: [URL] = []

    init(defaults: UserDefaults, worker: DriveAccessWorker, patience: Duration = .seconds(5)) {
        self.patience = patience
        self.defaults = defaults
        self.worker = worker
    }

    /// Opens the saved folders away from the main actor. One that cannot be
    /// opened stays listed, so an absent drive never loses the choice.
    func load() async {
        if let loading {
            changedMeanwhile = true
            return await loading.value
        }
        let task = Task {
            repeat {
                changedMeanwhile = false
                await reopen()
            } while changedMeanwhile
        }
        loading = task
        await task.value
        loading = nil
    }

    private func reopen() async {
        let stored = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Saved].self, from: $0) } ?? []
        // All of them before the first wait: a change saved meanwhile must
        // not lose the ones still to be opened.
        for item in stored where !saved.contains(where: { $0.id == item.id }) {
            keep(Opened(saved: item, lease: nil, url: nil))
        }
        var renewed = false
        for item in saved {
            // An open folder leaves the list with its drive.
            if let url = folders.first(where: { $0.id == item.id })?.url {
                let isThere = try? await answer(for: item.id) {
                    FileManager.default.isReadableFile(atPath: url.path)
                }
                // Gone from there: the bookmark follows a renamed folder.
                if isThere != false { continue }
            }
            let opened = try? await answer(for: item.id) {
                Self.open(item)
            }
            // Removed while its bookmark was being opened.
            guard saved.contains(where: { $0.id == item.id }) else { continue }
            let result = opened ?? Opened(saved: item, lease: nil, url: nil)
            renewed = renewed || result.saved.bookmark != item.bookmark
            keep(result)
        }
        if renewed { save() }
    }

    /// A server that stopped answering must not hold up the other folders.
    /// Only the wait ends; the folder is looked at again on the next load.
    private func answer<Value: Sendable>(for id: UUID, _ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        let key = "remote-shared.\(id)"
        let work = Task { try await worker.perform(mountKey: key, jobKey: key, operation: body) }
        let timer = Task { [patience] in
            try await Task.sleep(for: patience)
            work.cancel()
        }
        defer { timer.cancel() }
        return try await work.value
    }

    private nonisolated static func open(_ item: Saved) -> Opened {
        // Never bring back a server or disk image that was ejected.
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: item.bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            return Opened(saved: item, lease: nil, url: nil)
        }
        let lease = MacSecurityScopeLease(startingAccessTo: url)
        guard FileManager.default.isReadableFile(atPath: url.path) else { return Opened(saved: item, lease: nil, url: nil) }
        var item = item
        if isStale, let fresh = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            item.bookmark = fresh
        }
        return Opened(saved: item, lease: lease, url: url.resolvingSymlinksInPath())
    }

    /// Returns why the folder was not added, or nil.
    func add(_ url: URL) async -> String? {
        await load()
        let id = UUID()
        do {
            let opened = try await worker.perform(mountKey: DriveAccessWorker.mountKey(for: url), jobKey: "remote-shared.\(id)") { () -> Opened? in
                let lease = MacSecurityScopeLease(startingAccessTo: url)
                let folder = url.resolvingSymlinksInPath()
                // Everything on the startup disk, or every drive at once.
                guard folder.path != "/", !lease.isVolumesDirectory else { return nil }
                let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                let name = FileManager.default.displayName(atPath: folder.path)
                return Opened(saved: Saved(id: id, name: name, bookmark: bookmark), lease: lease, url: folder)
            }
            guard let opened else { return SettingsText.sharedFolderIsDisk }
            guard !folders.contains(where: { $0.url?.path == opened.url?.path }) else { return nil }
            keep(opened)
            save()
            return nil
        } catch { return error.localizedDescription }
    }

    func remove(id: UUID) {
        saved.removeAll { $0.id == id }
        if let lease = leases.removeValue(forKey: id) { retired.append(lease) }
        if let url = folders.first(where: { $0.id == id })?.url { stopped.append(url) }
        folders.removeAll { $0.id == id }
        save()
    }

    /// Whether a folder was reachable only through one that is no longer shared.
    func stoppedSharing(_ folder: URL, shared: [Shared]) -> Bool {
        func isInside(_ root: URL) -> Bool {
            folder.standardizedFileURL.pathComponents.starts(with: root.standardizedFileURL.pathComponents)
        }
        return stopped.contains(where: isInside) && !shared.compactMap(\.url).contains(where: isInside)
    }

    private func keep(_ opened: Opened) {
        let folder = Shared(id: opened.saved.id, name: opened.saved.name, url: opened.url)
        leases[folder.id] = opened.lease
        if let index = saved.firstIndex(where: { $0.id == folder.id }) {
            saved[index] = opened.saved
            if folders[index] != folder { folders[index] = folder }
        } else {
            saved.append(opened.saved)
            folders.append(folder)
        }
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(saved), forKey: Self.key)
    }

    /// The open panel, for one or more folders.
    static func choose() -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = SettingsText.shareFolderPrompt
        return panel.runModal() == .OK ? panel.urls : []
    }
}

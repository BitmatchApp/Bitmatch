// DestinationWriter.swift - Writes into a pinned backup folder: atomic
// no-replace links where supported, durable direct final files on FAT-family
// drives and measured network shares, reuse checks, and verified reads.
import Foundation
import Synchronization

/// The filesystems that publish by writing the final name directly under a
/// visible status marker, because they cannot hard link. Only measured
/// types are listed: anything else keeps the link path and fails closed if
/// the link is refused. The ASC MHL generator claims histories the same
/// way on the same types.
enum DirectPublicationFilesystems {
    static let fatFamily: Set<String> = ["exfat", "msdos", "msdosfs", "fat", "fat32"]
    /// Measured 2026-11-26 against the macOS SMB server: `linkat` returns
    /// ENOTSUP and RENAME_EXCL is unsupported (docs/TRANSFER_MATRIX.md).
    ///
    /// `lifs` is what iOS and iPadOS report for an external exFAT or FAT
    /// drive: the real filesystem runs in a user-space driver behind it.
    /// Measured 2026-12-08 on iPadOS 26 with an exFAT drive: `linkat`
    /// returns ENOTSUP.
    static let measuredWithoutHardLinks: Set<String> = ["smbfs", "lifs"]
    /// Volumes where a refused exclusive rename may fall back to an
    /// exclusive copy: the FAT family, the user-space mount iOS puts in
    /// front of it, and SMB (measured above).
    static let exclusiveRenameMayBeRefused: Set<String> = fatFamily.union(["lifs", "smbfs"])
}
import CryptoKit
#if canImport(Darwin)
import Darwin

/// Owns an already-open destination directory.  All writes below this point use
/// descriptor-relative calls so renaming a pathname after setup cannot redirect
/// a copy outside the selected destination.
public final class PinnedDestinationDirectory: @unchecked Sendable {
    public let logicalRootURL: URL
    private let directoryFD: Int32
    private let durableDirectDirectories: Bool
    private let beforeDirectorySync: (@Sendable () throws -> Void)?
    private let directorySyncFailed = Mutex(false)
    private let statusMarker = Mutex<TransferStatusMarker?>(nil)

    private init(
        logicalRootURL: URL,
        directoryFD: Int32,
        durableDirectDirectories: Bool,
        beforeDirectorySync: (@Sendable () throws -> Void)?
    ) {
        self.logicalRootURL = logicalRootURL
        self.directoryFD = directoryFD
        self.durableDirectDirectories = durableDirectDirectories
        self.beforeDirectorySync = beforeDirectorySync
    }

    deinit { _ = Darwin.close(directoryFD) }

    public static func open(
        destination: URL,
        rootComponents: [String],
        createMissing: Bool = true,
        forceDirectFinalPublication: Bool = false,
        beforeDirectorySync: (@Sendable () throws -> Void)? = nil
    ) throws -> PinnedDestinationDirectory {
        let destinationFD = try openDirectory(at: destination, description: "selected destination")
        var currentFD = destinationFD
        var logicalRoot = destination
        do {
            // FAT cannot hard link and neither can SMB; both publish by writing
            // the final name directly under a visible status marker instead of
            // linking a finished temp file. Only measured filesystems take this
            // path, and the volume's own capabilities must agree; anything else
            // keeps the link path and fails closed if the link is refused.
            let fileSystem = try fileSystemType(directoryFD: destinationFD)
            // Only a measured filesystem needs its capability words read.
            let hardLinks = DirectPublicationFilesystems.measuredWithoutHardLinks.contains(fileSystem)
                ? hardLinkSupport(directoryFD: destinationFD) : nil
            let direct = publishesDirectly(
                fileSystem: fileSystem, hardLinkSupport: hardLinks, forced: forceDirectFinalPublication)
            SharedLogger.destinationFileSystem(fileSystem, publishesDirectly: direct,
                                               hardLinks: hardLinks.map { $0 ? "yes" : "no" } ?? "unknown")
            if direct, !forceDirectFinalPublication {
                SharedLogger.destinationPublishesDirectly(fileSystem, path: destination.path)
            }
            for component in rootComponents {
                try validate(component: component)
                let childFD: Int32
                if createMissing {
                    childFD = try openOrCreateDirectory(
                        named: component, relativeTo: currentFD,
                        syncCreatedParent: direct, beforeDirectorySync: beforeDirectorySync
                    )
                } else {
                    childFD = openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard childFD >= 0 else { throw FileOperationError.unsafeOperation("The reserved backup folder is unavailable.") }
                }
                _ = Darwin.close(currentFD)
                currentFD = childFD
                logicalRoot.appendPathComponent(component, isDirectory: true)
            }
            return PinnedDestinationDirectory(
                logicalRootURL: logicalRoot, directoryFD: currentFD,
                durableDirectDirectories: direct, beforeDirectorySync: beforeDirectorySync
            )
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    /// Whether a destination publishes each file under its final name
    /// directly (behind a visible status marker) instead of linking a
    /// finished temp file. FAT always does. A measured filesystem (SMB) does
    /// only when the volume itself says it cannot hard link; an unknown or a
    /// "yes" answer keeps the link path, which fails closed if refused.
    static func publishesDirectly(fileSystem: String, hardLinkSupport: Bool?, forced: Bool) -> Bool {
        forced
            || DirectPublicationFilesystems.fatFamily.contains(fileSystem)
            || (DirectPublicationFilesystems.measuredWithoutHardLinks.contains(fileSystem) && hardLinkSupport == false)
    }

    public func openOrCreateDirectory(at relativeComponents: [String]) throws -> Int32 {
        guard !directorySyncFailed.withLock({ $0 }) else {
            throw FileOperationError.unsafeOperation(
                "A new destination folder could not be saved on this drive; keep the source"
            )
        }
        var currentFD = Darwin.dup(directoryFD)
        guard currentFD >= 0 else { throw Self.posixError("Unable to duplicate pinned destination directory") }
        do {
            for component in relativeComponents {
                try Self.validate(component: component)
                let childFD = try Self.openOrCreateDirectory(
                    named: component, relativeTo: currentFD,
                    syncCreatedParent: durableDirectDirectories,
                    beforeDirectorySync: beforeDirectorySync,
                    onSyncFailure: { self.directorySyncFailed.withLock { $0 = true } }
                )
                _ = Darwin.close(currentFD)
                currentFD = childFD
            }
            return currentFD
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    func containsEntry(named name: String) throws -> Bool {
        try Self.validate(component: name)
        var info = stat()
        if fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw Self.posixError("Could not inspect the destination folder")
    }

    func reserveChild(named name: String) throws -> OffloadFolderReservation.DirectoryIdentity? {
        try Self.validate(component: name)
        guard mkdirat(directoryFD, name, 0o755) == 0 else {
            if errno == EEXIST { return nil }
            throw Self.posixError("Could not reserve the destination folder")
        }
        let fd = openat(directoryFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError("Could not open the reserved folder") }
        defer { _ = Darwin.close(fd) }
        if durableDirectDirectories { try Self.synchronizeDirectory(directoryFD) }
        return try OffloadFolderReservation.DirectoryIdentity(fd: fd)
    }

    func reservationIdentity() throws -> OffloadFolderReservation.DirectoryIdentity {
        try OffloadFolderReservation.DirectoryIdentity(fd: directoryFD)
    }

    public func destinationURL(for relativePath: String) -> URL {
        logicalRootURL.appendingPathComponent(relativePath)
    }

    /// FAT-family volumes and measured network shares have no hard links. A
    /// marker is saved before the first direct final name can be created.
    /// Unknown filesystems still try the atomic link path and fail closed if
    /// the capability is unavailable.
    func preparePublication(
        attemptID: UUID,
        sourcePaths: [String],
        markerHooks: TransferStatusMarker.CreationHooks? = nil
    ) throws {
        guard durableDirectDirectories else { return }
        let marker = try TransferStatusMarker.create(rootFD: directoryFD, attemptID: attemptID,
                                                      sourcePaths: sourcePaths, hooks: markerHooks)
        statusMarker.withLock { $0 = marker }
    }

    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    var incompleteMarkerName: String? { statusMarker.withLock { $0?.name } }

    // APFS and HFS+ use atomic publication. Direct writers must have a
    // measured local filesystem and a visible incomplete marker. An SMB
    // volume never becomes a donor just because it supports direct writes.
    static func permitsRelay(type: String, direct: Bool) -> Bool {
        if !direct { return type == "apfs" || type == "hfs" }
        #if os(iOS)
        if type == "lifs" { return true }
        #endif
        return DirectPublicationFilesystems.fatFamily.contains(type)
    }

    var supportsLocalRelay: Bool {
        guard let type = try? Self.fileSystemType(directoryFD: directoryFD) else { return false }
        return Self.permitsRelay(type: type, direct: durableDirectDirectories)
    }

    var supportsPrefixCapture: Bool {
        guard durableDirectDirectories else { return false }
        #if DEBUG
        // A synthetic marker on APFS is used only by the direct-writer tests.
        if (try? Self.fileSystemType(directoryFD: directoryFD)) == "apfs" { return true }
        #endif
        return supportsLocalRelay
    }

    func requireRelayPrimary() throws {
        guard usesDirectFinalPublication else { return }
        guard supportsLocalRelay else {
            throw FileOperationError.unsafeOperation("Relay requires atomic publication or a local FAT-family primary.")
        }
        try requireIncompletePublicationStatus()
    }
    #endif

    var usesDirectFinalPublication: Bool { statusMarker.withLock { $0 != nil } }

    /// A removed or changed visible warning blocks the next direct final
    /// create or write. The final completion gate validates it again.
    func requireIncompletePublicationStatus() throws {
        guard let marker = statusMarker.withLock({ $0 }),
              try marker.currentStatus() == .incomplete else {
            throw FileOperationError.unsafeOperation(
                "The visible transfer status changed; keep the source and inspect this backup"
            )
        }
    }

    func finishPublicationStatus(_ status: TransferStatusMarker.Status) throws {
        guard let marker = statusMarker.withLock({ $0 }) else { return }
        try marker.append(status)
    }

    func checkPublicationStatus(_ status: TransferStatusMarker.Status) throws {
        guard let marker = statusMarker.withLock({ $0 }) else { return }
        guard try marker.currentStatus() == status else {
            throw FileOperationError.unsafeOperation("Transfer status is incomplete; keep the source")
        }
    }

    /// A linked file's bytes are fully flushed before it gets its final name;
    /// the name itself only reaches the drive's cache. The next file's flush
    /// takes it along, but nothing follows the last one. A full flush covers
    /// the volume, so one is enough. Direct publication flushes its status
    /// file last instead.
    func flushPublishedNames() throws {
        guard !usesDirectFinalPublication, fcntl(directoryFD, F_FULLFSYNC) == -1 else { return }
        // Some filesystems offer the full flush for files only.
        guard [ENOTSUP, EOPNOTSUPP, EINVAL, ENOTTY].contains(errno), fsync(directoryFD) == 0 else {
            throw Self.posixError("Unable to flush the file names to the drive")
        }
    }

    /// Confirms that the folder path shown to the user still names this pinned
    /// directory. Verification may still succeed through the descriptor after
    /// a rename, but that orphaned location is not a safe completed backup.
    public func logicalRootStillMatchesPinnedDirectory() -> Bool {
        var pinned = stat()
        var current = stat()
        guard fstat(directoryFD, &pinned) == 0,
              lstat(logicalRootURL.path, &current) == 0 else { return false }
        return (current.st_mode & S_IFMT) == S_IFDIR
            && current.st_dev == pinned.st_dev
            && current.st_ino == pinned.st_ino
    }

    /// Lists the pinned directory itself, independent of whether its pathname
    /// was renamed. This is the final destination-coverage check.
    public func regularFileMetadata() throws -> [FileEntry] {
        // fdopendir on a dup advances the original descriptor's directory
        // offset. Repeated coverage checks each need a fresh open description.
        let scan = openat(directoryFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard scan >= 0 else { throw Self.posixError("Could not scan the pinned backup") }
        defer { _ = Darwin.close(scan) }
        return try CardSource.enumerateTree(directoryFD: scan, root: logicalRootURL).compactMap { entry in
            guard entry.kind == .regularFile else { return nil }
            return FileEntry(
                url: entry.url,
                relativePath: entry.relativePath,
                size: entry.size,
                modificationDate: entry.modificationDate
            )
        }
    }

    /// Inspect the final public name without creating any missing parent
    /// directory or following a substituted symlink. Coverage uses this to
    /// compare the current file with the inode that supplied readback bytes.
    func currentRegularFileIdentity(at relativePath: String) throws -> VerifiedFileIdentity? {
        try currentRegularFileInfo(at: relativePath).map { VerifiedFileIdentity($0) }
    }

    func currentRegularFileInfo(at relativePath: String) throws -> stat? {
        let components = PathContainment.splitComponents(relativePath)
        guard !components.isEmpty else { return nil }
        for component in components { try Self.validate(component: component) }

        var currentFD = Darwin.dup(directoryFD)
        guard currentFD >= 0 else { throw Self.posixError("Unable to inspect pinned destination directory") }
        defer { _ = Darwin.close(currentFD) }
        for component in components.dropLast() {
            let childFD = component.withCString {
                openat(currentFD, $0, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if childFD < 0 {
                if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { return nil }
                throw Self.posixError("Unable to inspect destination folder")
            }
            _ = Darwin.close(currentFD)
            currentFD = childFD
        }

        var info = stat()
        let status = components[components.count - 1].withCString {
            fstatat(currentFD, $0, &info, AT_SYMLINK_NOFOLLOW)
        }
        if status < 0 {
            if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { return nil }
            throw Self.posixError("Unable to inspect destination file")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return info
    }

    /// Outcome of trying to make a failed-readback file unmistakable on disk.
    public enum FailedReadbackMarkOutcome: Equatable, Sendable {
        /// The exact file that failed readback now lives at this relative path.
        case marked(toRelativePath: String)
        /// No regular file exists at the final name; nothing was touched.
        case missing
        /// The named file is not the file that failed readback (identity
        /// differs); nothing was touched.
        case identityChanged
        /// The marked name already exists; the failed file was left in place.
        case markedNameOccupied
        /// The drive cannot promise a no-replace move. Never emulate one with a preflight.
        case exclusiveRenameUnavailable
        /// The file moved, but the parent directory could not be flushed.
        case markedButNotSynced(toRelativePath: String)
        /// The marked name would exceed the filesystem name limit.
        case markedNameTooLong
        /// A different file was moved (identity changed across the rename);
        /// `restored` reports whether it was put back under its original name.
        case swappedDuringMark(restored: Bool)
    }

    /// Rename a file that failed readback to `<name>.bitmatch-failed`, but
    /// only while the final name still identifies the exact file captured in
    /// `expectedIdentity` (device, inode, size, mtime, ctime). Any other
    /// outcome leaves every byte untouched. The rename is verified after the
    /// fact: if a concurrent writer swapped the name across the rename, the
    /// moved file is put back when the original name is free and the swap is
    /// reported instead of success. The parent directory is synced after a
    /// successful mark. Callers must only invoke this for a checksum
    /// mismatch on a file this attempt wrote — never for a read error and
    /// never for a reused pre-existing file.
    public func markFailedReadbackOutput(at relativePath: String, expectedIdentity: VerifiedFileIdentity) throws -> FailedReadbackMarkOutcome {
        let components = PathContainment.splitComponents(relativePath)
        guard let leaf = components.last, !leaf.isEmpty else { return .missing }
        for component in components { try Self.validate(component: component) }
        let markedLeaf = leaf + ".bitmatch-failed"
        guard markedLeaf.utf8.count <= 255 else { return .markedNameTooLong }

        var parentFD = Darwin.dup(directoryFD)
        guard parentFD >= 0 else { throw Self.posixError("Unable to inspect pinned destination directory") }
        defer { _ = Darwin.close(parentFD) }
        for component in components.dropLast() {
            let childFD = component.withCString {
                openat(parentFD, $0, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard childFD >= 0 else {
                if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { return .missing }
                throw Self.posixError("Unable to inspect destination folder")
            }
            _ = Darwin.close(parentFD)
            parentFD = childFD
        }

        func identity(named name: String) -> VerifiedFileIdentity? {
            var info = stat()
            let status = name.withCString { fstatat(parentFD, $0, &info, AT_SYMLINK_NOFOLLOW) }
            guard status == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return VerifiedFileIdentity(
                device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino), size: Int64(info.st_size),
                modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                changeSeconds: Int64(info.st_ctimespec.tv_sec),
                changeNanoseconds: Int64(info.st_ctimespec.tv_nsec)
            )
        }

        guard let current = identity(named: leaf) else { return .missing }
        guard current == expectedIdentity else { return .identityChanged }
        // A lookup followed by renameat can replace a link, a special file,
        // or another writer's new entry. Require exclusion in the move itself,
        // including when restoring a file swapped during marking.
        func moveExclusively(_ from: String, _ to: String) -> Int32 {
            from.withCString { old in
                to.withCString { new in
                    renameatx_np(parentFD, old, parentFD, new, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
                }
            }
        }
        switch moveExclusively(leaf, markedLeaf) {
        case 0: break
        case EEXIST, ENOTEMPTY, EISDIR: return .markedNameOccupied
        case ENOENT: return .missing
        case ENOTSUP, EINVAL, ENOSYS: return .exclusiveRenameUnavailable
        case let code: throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        // A rename updates ctime, so the moved file is matched on the fields
        // a rename cannot change: device, inode, size and mtime.
        func sameFileAfterRename(_ identity: VerifiedFileIdentity?) -> Bool {
            guard let identity else { return false }
            return identity.device == expectedIdentity.device
                && identity.inode == expectedIdentity.inode
                && identity.size == expectedIdentity.size
                && identity.modificationSeconds == expectedIdentity.modificationSeconds
                && identity.modificationNanoseconds == expectedIdentity.modificationNanoseconds
        }
        guard sameFileAfterRename(identity(named: markedLeaf)) else {
            return .swappedDuringMark(restored: moveExclusively(markedLeaf, leaf) == 0)
        }
        let markedPath = (components.dropLast() + [markedLeaf]).joined(separator: "/")
        do { try Self.synchronizeDirectory(parentFD) }
        catch { return .markedButNotSynced(toRelativePath: markedPath) }
        return .marked(toRelativePath: markedPath)
    }

    /// Identify the mounted filesystem before considering a fresh empty-file proof.
    func fileSystemType() throws -> String { try Self.fileSystemType(directoryFD: directoryFD) }

    /// Read-only traversal: a recheck must never recreate a missing ancestor.
    func openExistingRegularFile(at relativePath: String) throws -> PinnedDestinationFile {
        let components = PathContainment.splitComponents(relativePath)
        guard let name = components.last else { throw Self.posixError("Missing destination name") }
        for component in components { try Self.validate(component: component) }
        var currentFD = Darwin.dup(directoryFD)
        guard currentFD >= 0 else { throw Self.posixError("Unable to retain destination directory") }
        defer { _ = Darwin.close(currentFD) }
        for component in components.dropLast() {
            let child = component.withCString { openat(currentFD, $0, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard child >= 0 else { throw Self.posixError("Unable to reopen destination ancestor") }
            _ = Darwin.close(currentFD)
            currentFD = child
        }
        return try PinnedDestinationFile.open(named: name, relativeTo: currentFD)
    }

    /// Opens a destination file below the pinned directory. The returned
    /// descriptor, not `logicalRootURL`, is the authority for subsequent
    /// reads. This is deliberately separate from the display URL above.
    public func openRegularFile(at relativeComponents: [String]) throws -> PinnedDestinationFile {
        guard let name = relativeComponents.last else {
            throw FileOperationError.unsafeOperation("Invalid destination file path")
        }
        let parentFD = try openOrCreateDirectory(at: Array(relativeComponents.dropLast()))
        defer { _ = Darwin.close(parentFD) }
        return try PinnedDestinationFile.open(named: name, relativeTo: parentFD)
    }

    public static func isExistingRegularFile(named name: String, relativeTo parentFD: Int32) throws -> Bool {
        var info = stat()
        let status = name.withCString { fstatat(parentFD, $0, &info, AT_SYMLINK_NOFOLLOW) }
        if status == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                throw DestinationWriter.existingDestinationConflictError("Existing destination item is not a regular file")
            }
            return true
        }
        guard errno == ENOENT else { throw posixError("Unable to inspect destination item") }
        return false
    }

    /// Other accounts may read a copied clip, as with a copy made in Finder.
    /// The system takes the process's umask off this when it makes the file.
    private static let clipPermissions: mode_t = 0o644

    /// The copy is written with the system cache off, so the pages are not
    /// left in memory: the verify pass then has to read the backup drive, not
    /// RAM (measured: with the cache on, a just-written file is 100% resident
    /// and "verifying" it never touches the drive). A drive that refuses this
    /// fails the file rather than verifying from memory.
    public static func createTemporaryFile(named name: String, relativeTo parentFD: Int32) throws -> Int32 {
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let fd = name.withCString { openat(parentFD, $0, flags, clipPermissions) }
        guard fd >= 0 else { throw posixError("Unable to create temporary destination file") }
        guard fcntl(fd, F_NOCACHE, 1) != -1 else {
            let error = posixError("This drive would not let BitMatch bypass the system cache, so the copy could not be checked on the drive itself")
            _ = Darwin.close(fd)
            removeItem(named: name, relativeTo: parentFD)
            throw error
        }
        return fd
    }

    /// Called only after the visible status marker and its root directory are
    /// durable. An error never unlinks the created file: `setAsideDirectFinalFile`
    /// keeps its bytes under another name.
    static func createDirectFinalFile(named name: String, relativeTo parentFD: Int32) throws -> Int32 {
        let fd = name.withCString {
            openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, clipPermissions)
        }
        guard fd >= 0 else {
            if errno == EEXIST {
                throw posixError("Destination file already exists; choose a new folder or recheck the existing copy")
            }
            throw posixError("Unable to create destination file on this drive")
        }
        guard fcntl(fd, F_NOCACHE, 1) != -1 else {
            let error = posixError("This drive would not let BitMatch bypass the system cache")
            _ = Darwin.close(fd)
            throw error
        }
        return fd
    }

    /// Moves a half copy away from the clip's name, so that a retry can copy
    /// the clip there and nobody takes the half copy for the clip. FAT and
    /// exFAT refuse an exclusive rename, so the new name is a fresh UUID that
    /// no other file has. The caller checks first that the name still is its
    /// own file; a file swapped in after that check is moved, never lost.
    @discardableResult
    static func setAsideDirectFinalFile(named name: String, relativeTo parentFD: Int32) -> String? {
        let mark = UUID().uuidString + ".bitmatch-failed"
        let aside = name.utf8.count + 1 + mark.utf8.count <= 255 ? name + "." + mark : mark
        let moved = name.withCString { old in aside.withCString { renameat(parentFD, old, parentFD, $0) } }
        guard moved == 0 else { return nil }
        try? synchronizeDirectory(parentFD)
        return aside
    }

    static func namedFileMatchesOpenFile(_ fd: Int32, named name: String, relativeTo parentFD: Int32) throws {
        var opened = stat()
        guard fstat(fd, &opened) == 0 else {
            throw posixError("Unable to inspect open destination file")
        }
        try namedFileMatchesIdentity(opened, named: name, relativeTo: parentFD)
    }

    static func namedFileMatchesIdentity(_ opened: stat, named name: String, relativeTo parentFD: Int32) throws {
        var named = stat()
        guard name.withCString({ fstatat(parentFD, $0, &named, AT_SYMLINK_NOFOLLOW) }) == 0,
              (named.st_mode & S_IFMT) == S_IFREG,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              opened.st_size == named.st_size else {
            throw DestinationWriter.existingDestinationConflictError("Destination file name changed during copy; keep the source and inspect this backup")
        }
    }

    /// Pushes the file's data and metadata to the medium, not only to the
    /// drive's volatile cache (`F_FULLFSYNC`; plain `fsync` does not on
    /// macOS). A file system that does not implement the full flush at all
    /// (ENOTSUP) keeps the `fsync`; any other failure fails the file.
    public static func flushToMedium(_ fd: Int32) throws {
        // F_FULLFSYNC includes everything fsync does.
        guard fcntl(fd, F_FULLFSYNC) == -1 else { return }
        guard errno == ENOTSUP || errno == EOPNOTSUPP else {
            throw posixError("Unable to flush the copy to the drive")
        }
        guard fsync(fd) == 0 else { throw posixError("Unable to flush the copy to the drive") }
    }

    /// Requests durability for a just-created name by flushing its parent
    /// directory. Power-loss behavior still depends on the OS and drive.
    public static func synchronizeDirectory(_ parentFD: Int32) throws {
        guard fsync(parentFD) == 0 else { throw posixError("Unable to save the destination folder on the drive") }
    }

    public static func removeItem(named name: String, relativeTo parentFD: Int32) {
        _ = name.withCString { unlinkat(parentFD, $0, 0) }
    }

    /// `linkat` plus removal is an atomic no-replace publication in the same
    /// pinned directory. Unlike `renameat`, it cannot overwrite a destination
    /// file that appeared while the copy was in progress.
    public static func publishTemporaryFile(named temporaryName: String, as name: String, relativeTo parentFD: Int32) throws {
        // errno is read inside the closure, before anything can overwrite it.
        let (status, linkError) = temporaryName.withCString { temporaryNamePointer in
            name.withCString { namePointer in
                let result = linkat(parentFD, temporaryNamePointer, parentFD, namePointer, 0)
                return (result, errno)
            }
        }
        if status == 0 {
            removeItem(named: temporaryName, relativeTo: parentFD)
            return
        }
        errno = linkError
        if linkError == ENOTSUP || linkError == EOPNOTSUPP {
            throw posixError("This destination filesystem cannot safely publish files; choose a different backup folder")
        }
        if linkError == EEXIST {
            throw posixError("Destination file appeared during copy; refusing to overwrite it")
        }
        throw posixError("Could not safely publish on this destination filesystem; choose a different backup folder")
    }

    /// Descends from `/` one descriptor at a time so `O_NOFOLLOW` protects
    /// every selected-destination component, not merely the final one.
    private static func openDirectory(at url: URL, description: String) throws -> Int32 {
        // Ancestors only need lookup/search access. O_RDONLY also asks to list
        // their contents, which a scoped folder grant (or search-only mode)
        // need not allow. The selected folder still opens for actual reads.
        let searchFlags = O_SEARCH | O_NOFOLLOW | O_CLOEXEC
        let selectedFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let components = descriptorSafePathComponents(for: url)
        guard components.first == "/" else {
            throw FileOperationError.unsafeOperation("\(description) must be an absolute folder")
        }

        let rootFlags = components.count == 1 ? selectedFlags : searchFlags
        var currentFD = "/".withCString { Darwin.open($0, rootFlags) }
        guard currentFD >= 0 else { throw posixError("Unable to open filesystem root") }
        do {
            for (index, component) in components.dropFirst().enumerated() {
                try validate(component: component)
                let flags = index == components.count - 2 ? selectedFlags : searchFlags
                let childFD = component.withCString { openat(currentFD, $0, flags) }
                guard childFD >= 0 else {
                    if errno == ELOOP || (errno == ENOTDIR && isSymbolicLink(named: component, relativeTo: currentFD)) {
                        throw FileOperationError.unsafeOperation("\(description) contains a symbolic link")
                    }
                    throw posixError("Unable to open \(description) component \(component)")
                }
                _ = Darwin.close(currentFD)
                currentFD = childFD
            }
            return currentFD
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    /// macOS exposes /var, /tmp, and /etc as system-owned aliases beneath
    /// /private. Resolve only those fixed aliases before descriptor traversal;
    /// every user-selected component still uses O_NOFOLLOW and is rejected if
    /// it is a symlink.
    private static func descriptorSafePathComponents(for url: URL) -> [String] {
        let components = url.standardizedFileURL.pathComponents
        guard components.count > 1,
              ["var", "tmp", "etc"].contains(components[1]) else {
            return components
        }
        return ["/", "private"] + Array(components.dropFirst())
    }

    private static func isSymbolicLink(named name: String, relativeTo directoryFD: Int32) -> Bool {
        var info = stat()
        let status = name.withCString { fstatat(directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW) }
        return status == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    private static func openOrCreateDirectory(
        named name: String,
        relativeTo parentFD: Int32,
        syncCreatedParent: Bool,
        beforeDirectorySync: (@Sendable () throws -> Void)?,
        onSyncFailure: (() -> Void)? = nil
    ) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let openExisting = { name.withCString { openat(parentFD, $0, flags) } }
        var fd = openExisting()
        if fd < 0 && errno == ENOENT {
            let created = name.withCString { mkdirat(parentFD, $0, 0o755) }
            if created != 0 && errno != EEXIST { throw posixError("Unable to create destination directory") }
            // ENOENT followed by EEXIST means another writer just created
            // the name. Flush that observed parent entry as well before a
            // direct final file may be opened beneath it.
            if syncCreatedParent {
                do {
                    try beforeDirectorySync?()
                    try synchronizeDirectory(parentFD)
                } catch {
                    onSyncFailure?()
                    throw error
                }
            }
            fd = openExisting()
        }
        guard fd >= 0 else {
            if errno == ELOOP || (errno == ENOTDIR && isSymbolicLink(named: name, relativeTo: parentFD)) {
                throw FileOperationError.unsafeOperation("Destination component \(name) is a symbolic link")
            }
            throw posixError("Unable to open destination directory \(name)")
        }

        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(fd)
            throw FileOperationError.unsafeOperation("Destination component \(name) is not a folder")
        }
        return fd
    }

    /// Whether the volume holding the directory can hard link, read from its
    /// capabilities; nil when the volume does not say. A volume that does not
    /// answer keeps the link path, whose `linkat` then fails loudly rather
    /// than silently changing mode.
    static func hardLinkSupport(directoryFD: Int32) -> Bool? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var reply = VolumeCapabilitiesReply()
        let status = withUnsafeMutablePointer(to: &reply) { pointer in
            fgetattrlist(directoryFD, &request, pointer, MemoryLayout<VolumeCapabilitiesReply>.size, 0)
        }
        guard status == 0, Int(reply.length) >= MemoryLayout<VolumeCapabilitiesReply>.size else { return nil }
        let format = Int(VOL_CAPABILITIES_FORMAT)
        let valid = withUnsafeBytes(of: reply.capabilities.valid) { $0.load(fromByteOffset: format * 4, as: UInt32.self) }
        let capabilities = withUnsafeBytes(of: reply.capabilities.capabilities) { $0.load(fromByteOffset: format * 4, as: UInt32.self) }
        return hardLinkSupport(validFormatBits: valid, formatCapabilities: capabilities)
    }

    /// The pure reading of the format capability words: nil unless the volume
    /// marks the hard-link bit valid.
    static func hardLinkSupport(validFormatBits valid: UInt32, formatCapabilities capabilities: UInt32) -> Bool? {
        guard valid & UInt32(VOL_CAP_FMT_HARDLINKS) != 0 else { return nil }
        return capabilities & UInt32(VOL_CAP_FMT_HARDLINKS) != 0
    }

    private struct VolumeCapabilitiesReply {
        var length: UInt32 = 0
        var capabilities = vol_capabilities_attr_t()
    }

    static func fileSystemType(directoryFD: Int32) throws -> String {
        var info = statfs()
        guard fstatfs(directoryFD, &info) == 0 else {
            throw posixError("Unable to identify destination filesystem")
        }
        return withUnsafeBytes(of: info.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self).lowercased()
        }
    }

    private static func validate(component: String) throws {
        guard !component.isEmpty,
              component != ".",
              component != "..",
              !component.utf8.contains(0x2F), !component.utf8.contains(0) else {
            throw FileOperationError.unsafeOperation("Invalid destination path component")
        }
    }

    private static func posixError(_ message: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: message + ": " + String(cString: strerror(errno))])
    }
}

/// A regular file opened relative to a pinned directory. It owns a descriptor
/// so symlink swaps of presentation paths cannot redirect checksum or byte
/// verification reads.
public final class PinnedDestinationFile: @unchecked Sendable {
    private let fileFD: Int32
    private let parentFD: Int32
    private let name: String

    private init(fileFD: Int32, parentFD: Int32, name: String) {
        self.fileFD = fileFD
        self.parentFD = parentFD
        self.name = name
    }

    deinit {
        _ = Darwin.close(fileFD)
        _ = Darwin.close(parentFD)
    }

    public static func open(named name: String, relativeTo parentFD: Int32) throws -> PinnedDestinationFile {
        let fileFD = try openRegularFile(named: name, relativeTo: parentFD)
        let retainedParentFD = Darwin.dup(parentFD)
        guard retainedParentFD >= 0 else {
            _ = Darwin.close(fileFD)
            throw posixError("Unable to retain pinned destination parent directory")
        }
        return PinnedDestinationFile(fileFD: fileFD, parentFD: retainedParentFD, name: name)
    }

    public func snapshot() throws -> stat {
        var info = stat()
        guard fstat(fileFD, &info) == 0 else {
            throw Self.posixError("Unable to inspect pinned destination file")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw DestinationWriter.existingDestinationConflictError("Existing destination item is not a regular file")
        }
        return info
    }

    /// A pinned descriptor may remain readable after its final name has been
    /// replaced. Verify that the name still identifies this exact file.
    func nameStillMatchesPinnedFile(_ pinned: stat) -> Bool {
        var current = stat()
        let status = name.withCString { fstatat(parentFD, $0, &current, AT_SYMLINK_NOFOLLOW) }
        return status == 0
            && (current.st_mode & S_IFMT) == S_IFREG
            && current.st_dev == pinned.st_dev
            && current.st_ino == pinned.st_ino
            && current.st_size == pinned.st_size
            && current.st_mtimespec.tv_sec == pinned.st_mtimespec.tv_sec
            && current.st_mtimespec.tv_nsec == pinned.st_mtimespec.tv_nsec
            && current.st_ctimespec.tv_sec == pinned.st_ctimespec.tv_sec
            && current.st_ctimespec.tv_nsec == pinned.st_ctimespec.tv_nsec
    }

    public func inspectClipIntegrity() throws -> ClipIntegrityFinding {
        let info = try snapshot()
        return try ClipIntegrityCheck.inspect(fileDescriptor: fileFD, fileSize: info.st_size)
    }

    /// A fresh `openat` is required for every reader. `dup` would retain the
    /// same open-file description and its current offset, so a second Thorough
    /// checksum could otherwise start at EOF.
    public func readingHandle() throws -> FileHandle {
        let expected = try snapshot()
        let readerFD = try Self.openRegularFile(named: name, relativeTo: parentFD)
        var actual = stat()
        guard fstat(readerFD, &actual) == 0,
              actual.st_dev == expected.st_dev,
              actual.st_ino == expected.st_ino else {
            _ = Darwin.close(readerFD)
            throw DestinationWriter.existingDestinationConflictError("Pinned destination file changed before reading")
        }
        // Verification reads the drive, not pages another reader cached.
        guard UncachedReads.begin(readerFD) else {
            let failure = errno
            _ = Darwin.close(readerFD)
            let message = "This drive would not let BitMatch bypass the system cache, so the copy could not be checked on the drive itself: " + String(cString: strerror(failure))
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure), userInfo: [NSLocalizedDescriptionKey: message])
        }
        return FileHandle(fileDescriptor: readerFD, closeOnDealloc: true)
    }

    private static func openRegularFile(named name: String, relativeTo parentFD: Int32) throws -> Int32 {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let fd = name.withCString { openat(parentFD, $0, flags) }
        guard fd >= 0 else {
            if errno == ELOOP {
                throw FileOperationError.unsafeOperation("Destination file \(name) is a symbolic link")
            }
            throw posixError("Unable to open destination file \(name)")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fd)
            throw DestinationWriter.existingDestinationConflictError("Existing destination item is not a regular file")
        }
        return fd
    }

    private static func posixError(_ message: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: message + ": " + String(cString: strerror(errno))])
    }
}
#endif

public final class DestinationWriter {
    typealias IOByteCallback = @Sendable (Int, String, TransferIOPhase, Int, TimeInterval, TimeInterval) -> Void
    struct SourceReadEvidence: Sendable {
        let digests: VerifiedDigests
        let identity: VerifiedFileIdentity
        /// Set for a clip that has no size until it is read.
        var streamedSize: Int64? = nil
        /// Set only when a test damages bytes between the card and the copy:
        /// what the card itself gave.
        var rawSHA256: String? = nil
        var cardSHA256: String? { rawSHA256 ?? digests.sha256 }
    }

    /// The file object a copy created. A replacement at the same name is a
    /// different object, however alike its bytes, size and dates are.
    struct PublishedFile: Hashable, Sendable {
        let device: UInt64
        let inode: UInt64
        let createdSeconds: Int64
        let createdNanoseconds: Int64
        init(_ info: stat) {
            device = UInt64(bitPattern: Int64(info.st_dev))
            inode = UInt64(info.st_ino)
            createdSeconds = Int64(info.st_birthtimespec.tv_sec)
            createdNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        }
        /// Some filesystems reuse a deleted file's number, so the creation
        /// date must agree too. It survives closing, damage and a remount
        /// unchanged on APFS, HFS+, exFAT and FAT32 (measured 2026-12-22);
        /// FAT32 keeps whole seconds, so a swap within one second there is
        /// not told apart. Never compare size or modification date: damage
        /// changes both, and a damaged file must still be recognized as ours.
        func isStill(_ info: stat) -> Bool { Self(info) == self }
    }

    struct FanOutDestination: Sendable {
        let index: Int
        let root: PinnedDestinationDirectory
        var clock: BackupWriteClock? = nil

        func measure(bytes: Int, _ body: () throws -> Void) rethrows {
            if let clock { try clock.measure(bytes: bytes, body) }
            else { try body() }
        }
    }

    /// Test seam for copy and verification timing. Like
    /// `TransferPipeline.destinationSetupHook`, every member defaults to nil
    /// and production passes none; tests use these to hold a verifier in
    /// flight deterministically.
    public struct FanOutHooks: Sendable {
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        var buffering: OffloadBuffering = .ordinary
        var useVerifiedRelay = false
        var useIndependentWriters = false
        var saveCheckpoint: (@Sendable (Int, PartialCheckpoint) throws -> Void)?
        var retireCheckpoint: (@Sendable (String) throws -> Void)?
        var checkpointStride: Int64 = 256 * 1024 * 1024
        var readCheckpoint: (@Sendable (String) throws -> (PartialCheckpoint, PinnedDestinationDirectory)?)?
        var primaryReadback: (@Sendable (String) async throws -> RelayTicket?)?
        var donor: (RelayTicket, PinnedDestinationFile, PinnedDestinationDirectory)?
        /// By the card's file list, which also decides who verifies the first backup's copy.
        var isEmptyFile: (@Sendable (String) -> Bool)?
        /// The first backup verified, then could not give the same bytes back.
        var primaryRejected: (@Sendable (String) async -> Void)?
        /// An earlier whole read of the same card file, which this one must match.
        var firstCardRead: SourceReadEvidence?
        #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
        var experimentalWindow: AdaptiveWriteWindow.Observer?
        var omitRelayEvidence: (@Sendable (String) -> Bool)?
        var slotLab: (@Sendable (String, Int) -> Void)?
        var readAheadLab = false
        #endif
        #endif
        // Tests must use ordinary errors for destination faults. A
        // CancellationError always means the whole operation was cancelled.
        public var beforeSourceOpen: (@Sendable (URL) throws -> Void)?
        public var sourceDidOpen: (@Sendable (URL) -> Void)?
        /// Test hook: whether the card's volume is gone.
        var sourceIsGone: (@Sendable () -> Bool)?
        /// Stands in for a CODEX HDE clip: file, offset, most bytes to return.
        var readStream: (@Sendable (URL, Int64, Int) throws -> Data)?
        /// Test hook for a card that misreads during the copy itself.
        var transformCopySourceRead: (@Sendable (Data) -> Data)?
        /// Test hook. Returning different bytes simulates corruption between
        /// the card read and every destination write.
        public var sourceDidRead: (@Sendable (URL, Data) async throws -> Data)?
        public var temporaryFileDidDisableCache: (@Sendable (Int, Int32) -> Void)?
        public var beforeWrite: (@Sendable (Int, URL, Int) async throws -> Void)?
        public var beforeFlush: (@Sendable (Int, URL) throws -> Void)?
        public var beforeClose: (@Sendable (Int, URL) throws -> Void)?
        public var beforePublish: (@Sendable (Int, URL) throws -> Void)?
        /// Forces the FAT-style direct-final path on a test filesystem.
        public var forceDirectFinalPublication: (@Sendable (Int) -> Bool)?
        public var beforeDirectFinalCreate: (@Sendable (Int, URL) throws -> Void)?
        public var beforeDirectorySync: (@Sendable (Int) throws -> Void)?
        public var beforeMarkerFileFlush: (@Sendable (Int) throws -> Void)?
        public var beforeMarkerRootSync: (@Sendable (Int) throws -> Void)?
        public var afterPublish: (@Sendable (Int, URL) throws -> Void)?
        public var beforeDestinationRead: (@Sendable (Int, String) async throws -> Void)?
        public var destinationDidOpenForRead: (@Sendable (Int, String) -> Void)?
        public var destinationDidRead: (@Sendable (Int, String, Int) -> Void)?
        public var verificationSourceDidOpen: (@Sendable (String) -> Void)?
        public var verificationSourceDidRead: (@Sendable (String, Int) -> Void)?
        /// Test hook for a repeatably wrong source read on later verification
        /// passes. Production never supplies this; it does not write the card.
        public var transformVerificationSourceRead: (@Sendable (String, Data) throws -> Data)?
        /// Internal test seam: only the prior recorded identity is transformed
        /// at final coverage. Production leaves it nil; media/current stat and
        /// all source/destination digests are untouched. This permits a real
        /// mounted-filesystem retry to exercise otherwise nondeterministic drift.
        var recordedIdentityBeforeFinalCoverage: (@Sendable (Int, String, VerifiedFileIdentity) -> VerifiedFileIdentity)? = nil
        /// Test hook: the card file's identity as the copy recorded it, as if
        /// the drive gave out another file number since.
        var recordedCardIdentityBeforeVerify: (@Sendable (String, VerifiedFileIdentity) -> VerifiedFileIdentity)? = nil
        /// Runs just before a link-publishing backup's last full flush.
        var beforeFinalNameFlush: (@Sendable (Int) throws -> Void)? = nil

        public init(
            beforeSourceOpen: (@Sendable (URL) throws -> Void)? = nil,
            sourceDidOpen: (@Sendable (URL) -> Void)? = nil,
            sourceDidRead: (@Sendable (URL, Data) async throws -> Data)? = nil,
            temporaryFileDidDisableCache: (@Sendable (Int, Int32) -> Void)? = nil,
            beforeWrite: (@Sendable (Int, URL, Int) async throws -> Void)? = nil,
            beforeFlush: (@Sendable (Int, URL) throws -> Void)? = nil,
            beforeClose: (@Sendable (Int, URL) throws -> Void)? = nil,
            beforePublish: (@Sendable (Int, URL) throws -> Void)? = nil,
            forceDirectFinalPublication: (@Sendable (Int) -> Bool)? = nil,
            beforeDirectFinalCreate: (@Sendable (Int, URL) throws -> Void)? = nil,
            beforeDirectorySync: (@Sendable (Int) throws -> Void)? = nil,
            beforeMarkerFileFlush: (@Sendable (Int) throws -> Void)? = nil,
            beforeMarkerRootSync: (@Sendable (Int) throws -> Void)? = nil,
            afterPublish: (@Sendable (Int, URL) throws -> Void)? = nil,
            beforeDestinationRead: (@Sendable (Int, String) async throws -> Void)? = nil,
            destinationDidOpenForRead: (@Sendable (Int, String) -> Void)? = nil,
            destinationDidRead: (@Sendable (Int, String, Int) -> Void)? = nil,
            verificationSourceDidOpen: (@Sendable (String) -> Void)? = nil,
            verificationSourceDidRead: (@Sendable (String, Int) -> Void)? = nil,
            transformVerificationSourceRead: (@Sendable (String, Data) throws -> Data)? = nil
        ) {
            self.beforeSourceOpen = beforeSourceOpen
            self.sourceDidOpen = sourceDidOpen
            self.sourceDidRead = sourceDidRead
            self.temporaryFileDidDisableCache = temporaryFileDidDisableCache
            self.beforeWrite = beforeWrite
            self.beforeFlush = beforeFlush
            self.beforeClose = beforeClose
            self.beforePublish = beforePublish
            self.forceDirectFinalPublication = forceDirectFinalPublication
            self.beforeDirectFinalCreate = beforeDirectFinalCreate
            self.beforeDirectorySync = beforeDirectorySync
            self.beforeMarkerFileFlush = beforeMarkerFileFlush
            self.beforeMarkerRootSync = beforeMarkerRootSync
            self.afterPublish = afterPublish
            self.beforeDestinationRead = beforeDestinationRead
            self.destinationDidOpenForRead = destinationDidOpenForRead
            self.destinationDidRead = destinationDidRead
            self.verificationSourceDidOpen = verificationSourceDidOpen
            self.verificationSourceDidRead = verificationSourceDidRead
            self.transformVerificationSourceRead = transformVerificationSourceRead
        }
    }

    // Perf 1: actor wrapping pre-enumerated file list for concurrent worker access
    /// Hands each copy worker the next manifest entry: one atomic index,
    /// so every file is taken exactly once.
    private final class ManifestCursor: Sendable {
        private let files: [URL]
        private let index = Atomic<Int>(0)

        init(_ files: [URL]) { self.files = files }

        func next() -> URL? {
            let position = index.wrappingAdd(1, ordering: .relaxed).oldValue
            return position < files.count ? files[position] : nil
        }
    }

    #if canImport(Darwin)
    /// Descriptor-pinned variant for local destinations. The pathname is used
    /// only for display/reporting; directory creation and publication stay on
    /// the directory descriptor owned by `pinnedRoot`.
    public static func copyAllSafely(
        from src: URL,
        toPinnedRoot pinnedRoot: PinnedDestinationDirectory,
        verificationMode: VerificationMode,
        workers: Int,
        checksumService: any ChecksumService,
        preEnumeratedFiles: [URL],
        pauseCheck: (@Sendable () async throws -> Void)? = nil,
        onProgress: @escaping @Sendable (String, Int64, Bool) async -> Void,
        onError: @escaping @Sendable (String, Error) async -> Void
    ) async throws {
        try await copyAllSafelyFanOut(
            from: src,
            toPinnedRoots: [FanOutDestination(index: 0, root: pinnedRoot)],
            verificationMode: verificationMode,
            workers: workers,
            checksumService: checksumService,
            preEnumeratedFiles: preEnumeratedFiles,
            pauseCheck: pauseCheck,
            onProgress: { _, path, size, wasReused in
                await onProgress(path, size, wasReused)
            },
            onError: { _, path, error in await onError(path, error) }
        )
    }


    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    // A ticket is valid for this call and the
    // pinned root that received the copy. It never carries the payload itself.
    struct RelayTicket: Sendable {
        let path: String
        let identity: VerifiedFileIdentity
        let sha: String
        /// The card's date. The first backup may only hold a rounded one.
        let cardModificationSeconds: Int

        func validateStream(_ digest: VerifiedDigests, size: Int64, opened: stat, relativePath: String,
                            pinned: PinnedDestinationFile, root: PinnedDestinationDirectory) throws {
            // Tagged like any changed source; the relay knows it is a backup.
            // A lookup that throws proves no more than one that differs.
            do {
                try root.requireRelayPrimary()
                if path.utf8.elementsEqual(relativePath.utf8), digest.sha256?.lowercased() == sha, size == identity.size,
                   VerifiedFileIdentity(opened) == identity,
                   try VerifiedFileIdentity(pinned.snapshot()) == identity,
                   root.logicalRootStillMatchesPinnedDirectory(),
                   try root.currentRegularFileIdentity(at: path) == identity { return }
            } catch {}
            throw sourceChangedError()
        }
    }

    private static func relayFiles(
        source: URL, files: [URL], paths: [String], prepared: [FanOutDestination],
        workers: Int, checksumService: any ChecksumService,
        pause: (@Sendable () async throws -> Void)?, hooks: FanOutHooks,
        meter: IOByteCallback?,
        evidence: @escaping @Sendable (String, SourceReadEvidence) async -> Void,
        published: @escaping @Sendable (Int, String, PublishedFile) async -> Void,
        progress: @escaping @Sendable (Int, String, Int64, Bool) async -> Void,
        failure: @escaping @Sendable (Int, String, Error) async -> Void,
        full: SpacePauseTracker
    ) async throws {
        guard let primary = prepared.first, primary.index == 0, let readback = hooks.primaryReadback else {
            throw FileOperationError.unsafeOperation("Relay requires a primary backup.")
        }
        // A missing warning file fails this primary file by file, below.
        guard !primary.root.usesDirectFinalPublication || primary.root.supportsLocalRelay else {
            throw FileOperationError.unsafeOperation("Relay requires atomic publication or a local FAT-family primary.")
        }
        guard !paths.isEmpty, paths.count == files.count, Set(paths).count == paths.count else {
            throw FileOperationError.unsafeOperation("Relay requires a nonempty manifest with unique paths.")
        }
        guard !files.contains(where: { $0.lastPathComponent.hasPrefix("._") }) else {
            throw FileOperationError.unsafeOperation("Relay does not accept AppleDouble companions.")
        }
        let others = Array(prepared.dropFirst())
        let (queue, send) = AsyncStream<RelayTicket>.makeStream(bufferingPolicy: .bufferingOldest(files.count))
        let limit = max(1, workers)
        // There can be at most "limit" card copies plus donor copies in flight
        // in total, not per stage. The primary releases its copy permit before
        // joining the verifier, so a freed slot can start a verified donor.
        let slots = VerifyConcurrencyLimiter(limit: limit)
        // Leave one slot available to finish reading the card
        // while there are still producers. All workers still share one cap.
        // The producers take this extra permit before publishing any ticket.
        // Releasing it wakes the next donor even if all other donors are stalled.
        // With one worker the global pool already serializes everything.
        let donorGate = VerifyConcurrencyLimiter(limit: max(2, limit))
        let cursor = ManifestCursor(files)
        let resolver = RelativePathResolver(base: source)
        let failed = FileOperationError.unsafeOperation("Primary proof unavailable. Keep the card.")
        // A backup, not the card, let the others down.
        let lostDonor = NSError(domain: "DestinationWriter", code: -3, userInfo: [
            NSLocalizedDescriptionKey: "The first backup could not be read to make this copy. Keep the card.",
            ResultFailureReason.userInfoKey: ResultFailureReason.destinationUnavailable.rawValue])
        let cardFiles = Dictionary(zip(paths, files), uniquingKeysWith: { first, _ in first })
        let cardPaths = Dictionary(zip(files, paths), uniquingKeysWith: { first, _ in first })
        // Checked before every read: a card folder can be swapped for a link.
        let stillOnCard: @Sendable (URL, String) -> Bool = { file, path in
            (try? resolver.resolve(file))?.utf8.elementsEqual(path.utf8) == true
                && PathContainment.isWithin(file.resolvingSymlinksKeepingCase().path,
                                            root: source.resolvingSymlinksKeepingCase().path)
        }
        let cardReads = Mutex<[String: SourceReadEvidence]>([:])
        // Files the card already gave two answers for. A third read that agrees
        // with itself must not verify a backup.
        let cardChanged = Mutex<[String: any Error]>([:])

        // When the first backup cannot vouch for a file, the others read the
        // card themselves. Two card reads that differ are a card fault: the
        // first read's evidence stands and the second never gets its last block.
        let fromCard: @Sendable (String, [FanOutDestination]) async throws -> Void = { path, targets in
            guard !targets.isEmpty else { return }
            guard let file = cardFiles[path], let parts = safeRelativeComponents(path) else {
                for target in targets { await failure(target.index, path, failed) }
                return
            }
            try Task.checkCancellation()
            try await pause?()
            try await slots.withPermit {
                guard stillOnCard(file, path) else {
                    for target in targets { await failure(target.index, path, sourceChangedError()) }
                    return
                }
                var again = hooks
                again.firstCardRead = cardReads.withLock { $0[path] }
                let cardHooks = again
                #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
                hooks.slotLab?("card", 1)
                defer { hooks.slotLab?("card", -1) }
                #endif
                do {
                    try await copyFileFanOut(from: file, relativePath: path, components: parts,
                        destinations: targets, allowReuse: false,
                        verificationMode: .standard, checksumService: checksumService, pauseCheck: pause,
                        hooks: cardHooks, onIOBytes: meter, onSourceReadEvidence: { path, read in
                            // A first read is the evidence. This one matched it.
                            guard cardHooks.firstCardRead == nil else { return }
                            await evidence(path, read)
                        }, onPublished: published, onProgress: progress, onError: failure, spaceExhausted: full)
                } catch is CancellationError { throw CancellationError() }
                catch { for target in targets { await failure(target.index, path, error) } }
            }
        }

        let secondary: @Sendable (RelayTicket) async throws -> Void = { ticket in
            try Task.checkCancellation()
            try await pause?()
            // Backups the first one let down before it finished feeding them.
            let stranded = Mutex<Set<Int>>([]), settled = Mutex<Set<Int>>([])
            do {
                let root = primary.root
                try root.requireRelayPrimary()
                guard let parts = safeRelativeComponents(ticket.path), root.logicalRootStillMatchesPinnedDirectory(),
                      try root.currentRegularFileIdentity(at: ticket.path) == ticket.identity else { throw failed }
                let donor = try root.openRegularFile(at: parts)
                guard try VerifiedFileIdentity(donor.snapshot()) == ticket.identity else { throw failed }
                var relayHooks = hooks
                relayHooks.donor = (ticket, donor, root)
                let ticketHooks = relayHooks
                try await slots.withPermit {
                    #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
                    hooks.slotLab?("donor", 1)
                    defer { hooks.slotLab?("donor", -1) }
                    #endif
                    try await copyFileFanOut(from: root.logicalRootURL.appendingPathComponent(ticket.path),
                        relativePath: ticket.path, components: parts, destinations: others, allowReuse: false,
                        verificationMode: .standard, checksumService: checksumService, pauseCheck: pause,
                        hooks: ticketHooks, onIOBytes: { index, name, phase, count, time, end in
                            // The donor is a second read, not more card progress.
                            if index >= 0 { meter?(index, name, phase, count, time, end) }
                        }, onSourceReadEvidence: { _, _ in }, onPublished: published,
                        onProgress: { index, path, size, reused in
                            _ = settled.withLock { $0.insert(index) }
                            await progress(index, path, size, reused)
                        },
                        onError: { index, path, error in
                            // The donor stands in for the source here, so a
                            // source fault is its fault. The rest is the
                            // receiving backup's own.
                            if ResultFailureReason.isCardFault(error) {
                                _ = stranded.withLock { $0.insert(index) }
                            } else {
                                _ = settled.withLock { $0.insert(index) }
                                await failure(index, path, error)
                            }
                        }, spaceExhausted: full)
                }
            } catch is CancellationError {
                if !stranded.withLock({ $0.isEmpty }) { await hooks.primaryRejected?(ticket.path) }
                throw CancellationError()
            } catch { stranded.withLock { $0.formUnion(others.map(\.index)) } }
            let done = settled.withLock { $0 }
            let letDown = stranded.withLock { $0 }
            let waiting = letDown.subtracting(done)
            // It verified, but cannot give those bytes back now. A backup that
            // answers two ways is not one to erase the card on.
            if !letDown.isEmpty { await hooks.primaryRejected?(ticket.path) }
            var retry: [FanOutDestination] = []
            for target in others where waiting.contains(target.index) {
                // A direct-final backup's half copy was moved aside, which frees
                // the name for a whole copy from the card. If it could not be
                // moved, never write over it, even though it is ours.
                let free: Bool
                do { free = try target.root.currentRegularFileIdentity(at: ticket.path) == nil } catch { free = false }
                if free { retry.append(target) } else { await failure(target.index, ticket.path, lostDonor) }
            }
            try await fromCard(ticket.path, retry)
        }
        try await withThrowingTaskGroup(of: Void.self) { stages in
            stages.addTask {
                defer { send.finish() }
                try await donorGate.withPermit {
                    try await withThrowingTaskGroup(of: Void.self) { producers in
                        for _ in 0..<limit {
                            producers.addTask {
                                while let file = cursor.next() {
                                    try Task.checkCancellation()
                                    try await pause?()
                                    guard let path = cardPaths[file] else { throw failed }
                                    guard let parts = safeRelativeComponents(path), stillOnCard(file, path) else {
                                        for target in prepared { await failure(target.index, path, sourceChangedError()) }
                                        continue
                                    }
                                    try await slots.withPermit {
                                        #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
                                        hooks.slotLab?("card", 1)
                                        defer { hooks.slotLab?("card", -1) }
                                        #endif
                                        do {
                                            try await copyFileFanOut(from: file, relativePath: path, components: parts,
                                                destinations: [primary], allowReuse: false,
                                                verificationMode: .standard, checksumService: checksumService, pauseCheck: pause,
                                                hooks: hooks, onIOBytes: meter, onSourceReadEvidence: { path, read in
                                                    cardReads.withLock { $0[path] = read }
                                                    await evidence(path, read)
                                                },
                                                onPublished: published, onProgress: progress,
                                                onError: { index, path, error in
                                                    if ResultFailureReason.saysCardChanged(error) {
                                                        cardChanged.withLock { $0[path] = error }
                                                    }
                                                    await failure(index, path, error)
                                                }, spaceExhausted: full)
                                        } catch is CancellationError { throw CancellationError() }
                                        catch { await failure(primary.index, path, error) }
                                    }
                                    guard let ticket = try await readback(path), ticket.path.utf8.elementsEqual(path.utf8) else {
                                        if let error = cardChanged.withLock({ $0[path] }) {
                                            for target in others { await failure(target.index, path, error) }
                                            continue
                                        }
                                        try await fromCard(path, others)
                                        continue
                                    }
                                    guard !others.isEmpty else { continue }
                                    try Task.checkCancellation()
                                    guard case .enqueued = send.yield(ticket) else {
                                        try Task.checkCancellation()
                                        throw failed
                                    }
                                }
                            }
                        }
                        try await producers.waitForAll()
                    }
                }
            }
            stages.addTask {
                try await withThrowingTaskGroup(of: Void.self) { consumers in
                    var count = 0
                    for await ticket in queue {
                        try Task.checkCancellation()
                        if count == limit { try await consumers.next(); count -= 1 }
                        consumers.addTask {
                            try await donorGate.withPermit { try await secondary(ticket) }
                        }
                        count += 1
                    }
                    try await consumers.waitForAll()
                    try Task.checkCancellation()
                }
            }
            while let _ = try await stages.next() {}
        }
    }
    #endif

    static func copyAllSafelyFanOut(
        from src: URL,
        toPinnedRoots destinations: [FanOutDestination],
        verificationMode: VerificationMode,
        workers: Int,
        checksumService: any ChecksumService,
        preEnumeratedFiles: [URL],
        streams: Set<String> = [],
        attemptID: UUID = UUID(),
        pauseCheck: (@Sendable () async throws -> Void)? = nil,
        hooks: FanOutHooks? = nil,
        onIOBytes: IOByteCallback? = nil,
        onSourceReadEvidence: @escaping @Sendable (String, SourceReadEvidence) async -> Void = { _, _ in },
        onPublished: @escaping @Sendable (Int, String, PublishedFile) async -> Void = { _, _, _ in },
        onEmptyFolderFailure: @escaping @Sendable (Int, String) async -> Void = { _, _ in },
        onProgress: @escaping @Sendable (Int, String, Int64, Bool) async -> Void,
        onError: @escaping @Sendable (Int, String, Error) async -> Void
    ) async throws {
        let sourceResolver = RelativePathResolver(base: src)
        let sourcePaths = try preEnumeratedFiles.map { try sourceResolver.resolve($0) }
        // Root directories are also source names. A marker must not take one
        // of those names on a case-insensitive backup filesystem.
        let sourceRootNames: [String]
        do { sourceRootNames = try FileManager.default.contentsOfDirectory(atPath: src.path) }
        catch { throw sourceReadError(error) }
        var prepared: [FanOutDestination] = []
        for destination in destinations {
            try Task.checkCancellation()
            do {
                try destination.root.preparePublication(
                    attemptID: attemptID,
                    sourcePaths: sourcePaths + sourceRootNames,
                    markerHooks: .init(
                        beforeFileFlush: { try hooks?.beforeMarkerFileFlush?(destination.index) },
                        beforeRootSync: { try hooks?.beforeMarkerRootSync?(destination.index) }
                    )
                )
                prepared.append(destination)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let failure = ResultFailureReason.taggingBackupFault(error)
                for path in sourcePaths { await onError(destination.index, path, failure) }
            }
        }
        for destination in prepared {
            try Task.checkCancellation()
            let failedFolders = try createDirectoryTreeSafely(from: src, in: destination.root)
            // No file below it can fail, so the folder has to be named itself.
            // One is enough to keep this backup from counting as complete.
            if let empty = failedFolders.first(where: { folder in
                !sourcePaths.contains { $0.hasPrefix(folder + "/") }
            }) {
                await onEmptyFolderFailure(destination.index, empty)
            }
        }
        let activeDestinations = prepared
        let spaceExhausted = SpacePauseTracker()

        // FAT/exFAT companion publication can retire or change an AppleDouble
        // entry. Finish media publication before copying its metadata files;
        // retain every manifest entry and the same no-overwrite/reuse proofs.
        let ordinaryFiles = preEnumeratedFiles.filter { !$0.lastPathComponent.hasPrefix("._") }
        let appleDoubleFiles = preEnumeratedFiles.filter { $0.lastPathComponent.hasPrefix("._") }
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        let directGroups: [[URL]]
        if let hooks, hooks.useVerifiedRelay {
            guard verificationMode == .standard else {
                throw FileOperationError.unsafeOperation("Unsupported relay configuration.")
            }
            // Without the first backup there is nothing to relay from.
            let hasPrimary = prepared.first?.index == 0
            // A stream's size is known only at its end, and the relay plans
            // from the size, so every backup gets those from the card. So do
            // empty files: they save nothing, and exFAT can renumber them.
            let named = try ordinaryFiles.map { (file: $0, path: try sourceResolver.resolve($0)) }
            let isRelayed: (String) -> Bool = { !streams.contains($0) && hooks.isEmptyFile?($0) != true }
            let relayed = named.filter { isRelayed($0.path) }
            let direct = named.filter { !isRelayed($0.path) }.map(\.file)
            if hasPrimary, !relayed.isEmpty {
                try await relayFiles(source: src, files: relayed.map(\.file),
                    paths: relayed.map(\.path), prepared: prepared,
                    workers: workers, checksumService: checksumService, pause: pauseCheck, hooks: hooks,
                    meter: onIOBytes, evidence: onSourceReadEvidence, published: onPublished,
                    progress: onProgress, failure: onError,
                    full: spaceExhausted)
            }
            // Companions are always read from the card, after the relay has
            // drained. Their primary uses the ordinary verification queue too.
            directGroups = hasPrimary ? [direct, appleDoubleFiles] : [ordinaryFiles, appleDoubleFiles]
        } else {
            directGroups = [ordinaryFiles, appleDoubleFiles]
        }
        #else
        let directGroups = [ordinaryFiles, appleDoubleFiles]
        #endif
        for files in directGroups where !files.isEmpty {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Workers copy exactly the fail-closed source manifest, never a
                // second walk of the card.
                let cursor = ManifestCursor(files)

                for _ in 0..<max(1, workers) {
                    group.addTask {
                        while true {
                            try Task.checkCancellation()
                            if let pauseCheck { try await pauseCheck() }
                            guard let fileURL = cursor.next() else { break }
                            let relativePath: String
                            do {
                                relativePath = try sourceResolver.resolve(fileURL)
                            } catch {
                                for destination in activeDestinations {
                                    await onError(destination.index, fileURL.path, error)
                                }
                                continue
                            }
                            guard let components = safeRelativeComponents(relativePath) else {
                                let error = NSError(
                                    domain: "DestinationWriter",
                                    code: NSFileWriteNoPermissionError,
                                    userInfo: [NSLocalizedDescriptionKey: "Path contains traversal component"]
                                )
                                for destination in activeDestinations {
                                    await onError(destination.index, relativePath, error)
                                }
                                continue
                            }

                            let resolvedSource = fileURL.resolvingSymlinksKeepingCase()
                            guard PathContainment.isWithin(resolvedSource.path, root: src.resolvingSymlinksKeepingCase().path) else {
                                let error = NSError(
                                    domain: "DestinationWriter",
                                    code: NSFileWriteNoPermissionError,
                                    userInfo: [NSLocalizedDescriptionKey: "Source file resolves outside source directory"]
                                )
                                for destination in activeDestinations {
                                    await onError(destination.index, relativePath, error)
                                }
                                continue
                            }

                            do {
                                try await copyFileFanOut(
                                    from: fileURL,
                                    relativePath: relativePath,
                                    components: components,
                                    destinations: activeDestinations,
                                    isStream: streams.contains(relativePath),
                                    verificationMode: verificationMode,
                                    checksumService: checksumService,
                                    pauseCheck: pauseCheck,
                                    hooks: hooks,
                                    onIOBytes: onIOBytes,
                                    onSourceReadEvidence: onSourceReadEvidence, onPublished: onPublished,
                                    onProgress: onProgress,
                                    onError: onError,
                                    spaceExhausted: spaceExhausted
                                )
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                for destination in activeDestinations {
                                    await onError(destination.index, relativePath, error)
                                }
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
    }
    #endif

    #if canImport(Darwin)
    private final class FanOutTemporaryFile: @unchecked Sendable {
        let destination: FanOutDestination
        private(set) var parentFD: Int32
        let filename: String
        let temporaryName: String
        let directFinal: Bool
        private(set) var temporaryFD: Int32
        private(set) var published = false
        private var flushedIdentity: stat?
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        // As with the descriptor itself, only this lane's one writer touches
        // these fields. A failed flush never advances the saved checkpoint.
        private var prefix = SHA256()
        private var written: Int64 = 0
        private var saved: Int64 = 0
        private var held: (ticket: PartialCheckpoint, save: (Int, PartialCheckpoint) throws -> Void)?

        var hasCheckpoint: Bool { saved > 0 }

        func checkpoint(_ block: Data, sourceURL: URL, source: VerifiedFileIdentity, path: String,
                        stride: Int64, canSave: Bool, save: @escaping (Int, PartialCheckpoint) throws -> Void) throws {
            guard directFinal, source.size > stride else { return }
            prefix.update(data: block)
            written += Int64(block.count)
            // Hash every replayed byte, but never turn an unchecked portion
            // of a prior attempt into its own recovery point.
            guard canSave, written < source.size, written - saved >= stride else { return }
            try Task.checkCancellation()
            let ticket = try PartialCheckpoint.capture(root: destination.root, parent: parentFD,
                fd: temporaryFD, name: filename, path: path, sourceURL: sourceURL, source: source, length: written, digest: prefix)
            try save(destination.index, ticket)
            saved = written
            held = (ticket, save)
        }
        #endif

        init(
            destination: FanOutDestination,
            parentFD: Int32,
            filename: String,
            hooks: FanOutHooks?
        ) throws {
            self.destination = destination
            self.parentFD = parentFD
            self.filename = filename
            directFinal = destination.root.usesDirectFinalPublication
            temporaryName = directFinal ? filename : ".bitmatch.tmp." + UUID().uuidString
            if directFinal {
                try hooks?.beforeDirectFinalCreate?(destination.index, destination.root.logicalRootURL)
                try destination.root.requireIncompletePublicationStatus()
            }
            temporaryFD = try directFinal
                ? PinnedDestinationDirectory.createDirectFinalFile(named: filename, relativeTo: parentFD)
                : PinnedDestinationDirectory.createTemporaryFile(named: temporaryName, relativeTo: parentFD)
            // Both creation paths require F_NOCACHE before the first write.
            hooks?.temporaryFileDidDisableCache?(destination.index, temporaryFD)
        }

        deinit { cleanup() }

        func closeTemporaryFile() throws {
            guard temporaryFD >= 0 else { return }
            let fd = temporaryFD
            do {
                var info = stat()
                guard fstat(fd, &info) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                                  userInfo: [NSLocalizedDescriptionKey: "Unable to inspect destination file"])
                }
                flushedIdentity = info
            }
            // POSIX leaves the descriptor state unspecified when close fails,
            // including after EINTR. Retire it before close and fail the file;
            // the caller must never publish after this method throws.
            temporaryFD = -1
            guard Darwin.close(fd) == 0 else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(errno),
                    userInfo: [NSLocalizedDescriptionKey: "Unable to close temporary destination file"]
                )
            }
        }

        func markPublished() { published = true }

        var publishedFile: PublishedFile? { published ? flushedIdentity.map(PublishedFile.init) : nil }

        func checkDirectFinalName() throws {
            guard directFinal, let flushedIdentity else { return }
            try PinnedDestinationDirectory.namedFileMatchesIdentity(
                flushedIdentity, named: filename, relativeTo: parentFD
            )
        }

        /// The half copy of a failed attempt. When its drive is gone, or the
        /// app stopped, it stays at the clip's name and a retry reports it.
        private func setAsideHalfCopy() {
            guard directFinal, !published, parentFD >= 0 else { return }
            do {
                if temporaryFD >= 0 {
                    try PinnedDestinationDirectory.namedFileMatchesOpenFile(
                        temporaryFD, named: filename, relativeTo: parentFD)
                } else {
                    guard flushedIdentity != nil else { return }
                    try checkDirectFinalName()
                }
            } catch { return }
            let name = PinnedDestinationDirectory.setAsideDirectFinalFile(named: filename, relativeTo: parentFD)
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            // The recovery point follows the half copy to its new name. If this
            // is not saved, the point names no file and recovery refuses.
            if let name, var (ticket, save) = held {
                ticket.heldAs = name
                try? save(destination.index, ticket)
            }
            #endif
        }

        func cleanup() {
            setAsideHalfCopy()
            if temporaryFD >= 0 {
                _ = Darwin.close(temporaryFD)
                temporaryFD = -1
            }
            if !published, !directFinal, parentFD >= 0 {
                PinnedDestinationDirectory.removeItem(named: temporaryName, relativeTo: parentFD)
            }
            if parentFD >= 0 {
                _ = Darwin.close(parentFD)
                parentFD = -1
            }
        }
    }

    private struct FanOutWriteResult: Sendable {
        let file: FanOutTemporaryFile
        let error: (any Error)?
    }

    /// Shared per-attempt record of destinations paused for space.
    private final class SpacePauseTracker: Sendable {
        private let exhausted = Mutex<Set<Int>>([])
        func isPaused(_ index: Int) -> Bool { exhausted.withLock { $0.contains(index) } }
        func pause(_ index: Int) { _ = exhausted.withLock { $0.insert(index) } }
    }

    /// Once a destination reports ENOSPC it is paused for the rest of the
    /// attempt: later files fail fast for that destination without another
    /// write attempt, while other destinations finish normally. Resume is a
    /// new attempt, which revalidates space and identity from scratch.
    private static func isOutOfSpace(_ error: Error) -> Bool {
        let failure = error as NSError
        // The code alone is not enough: a card error can carry it too, and
        // was tagged where the card was read.
        let reason = failure.userInfo[ResultFailureReason.userInfoKey] as? String
        return failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOSPC)
            && (reason == nil || reason == ResultFailureReason.outOfSpace.rawValue)
    }

    /// The first ENOSPC on a destination arrives as the raw system error;
    /// tag it with the same reason the paused follow-ups carry.
    private static func classifyingOutOfSpace(_ error: Error) -> Error {
        guard isOutOfSpace(error) else { return error }
        let failure = error as NSError
        var userInfo = ResultFailureReason.details(of: error)
        userInfo[ResultFailureReason.userInfoKey] = ResultFailureReason.outOfSpace.rawValue
        return NSError(domain: failure.domain, code: failure.code, userInfo: userInfo)
    }

    private static func outOfSpaceError() -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(ENOSPC),
            userInfo: [
                NSLocalizedDescriptionKey: "Destination is out of space; paused for the rest of this attempt",
                ResultFailureReason.userInfoKey: ResultFailureReason.outOfSpace.rawValue
            ]
        )
    }

    /// Retry just the marked file. Keep the original root, publication
    /// marker and relative path. Never walk the tree or replace the marker
    /// while other files in the same attempt may still be in flight.
    static func recopyMarkedFile(
        from source: URL, sourceRoot: URL, relativePath: String,
        destination: FanOutDestination, verificationMode: VerificationMode,
        checksumService: any ChecksumService, pauseCheck: @escaping @Sendable () async throws -> Void,
        firstCardRead: SourceReadEvidence?, hooks: FanOutHooks?, onIOBytes: IOByteCallback?
    ) async throws -> (file: PublishedFile, cardChanged: Bool) {
        try await pauseCheck()
        let resolved = try RelativePathResolver(base: sourceRoot).resolve(source)
        guard resolved.utf8.elementsEqual(relativePath.utf8),
              let components = safeRelativeComponents(relativePath),
              PathContainment.isWithin(source.resolvingSymlinksKeepingCase().path,
                                       root: sourceRoot.resolvingSymlinksKeepingCase().path) else {
            throw FileOperationError.unsafeOperation("The source path changed before re-copy. Keep the card.")
        }
        let failure = Mutex<(any Error)?>(nil)
        let published = Mutex<PublishedFile?>(nil)
        // The card gave this copy other data than it gave the first one.
        // That is the card's fault, whatever the backup does next.
        let cardChanged = Mutex(false)
        do { try await copyFileFanOut(
            from: source, relativePath: relativePath, components: components,
            destinations: [destination], allowReuse: false, verificationMode: verificationMode,
            checksumService: checksumService, pauseCheck: pauseCheck, hooks: hooks,
            onIOBytes: onIOBytes, onSourceReadEvidence: { _, read in
                guard let first = firstCardRead?.cardSHA256, let again = read.cardSHA256 else { return }
                cardChanged.withLock { $0 = first != again }
            },
            onPublished: { _, _, file in published.withLock { $0 = file } }, onProgress: { _, _, _, _ in },
            onError: { _, _, error in failure.withLock { $0 = error } },
            spaceExhausted: SpacePauseTracker())
        } catch is CancellationError where cardChanged.withLock({ $0 }) {
            // Record the card fault, then stop.
            withUnsafeCurrentTask { $0?.cancel() }
            throw sourceChangedError()
        }
        if let error = failure.withLock({ $0 }) { throw cardChanged.withLock { $0 } ? sourceChangedError() : error }
        guard let file = published.withLock({ $0 }) else {
            throw FileOperationError.unsafeOperation("The re-copy could not be confirmed. Keep the card.")
        }
        return (file, cardChanged.withLock { $0 })
    }

    private static func copyFileFanOut(
        from source: URL,
        relativePath: String,
        components: [String],
        destinations: [FanOutDestination],
        isStream: Bool = false,
        allowReuse: Bool = true,
        verificationMode: VerificationMode,
        checksumService: any ChecksumService,
        pauseCheck: (@Sendable () async throws -> Void)?,
        hooks: FanOutHooks?,
        onIOBytes: IOByteCallback?,
        onSourceReadEvidence: @escaping @Sendable (String, SourceReadEvidence) async -> Void,
        onPublished: @escaping @Sendable (Int, String, PublishedFile) async -> Void = { _, _, _ in },
        onProgress: @escaping @Sendable (Int, String, Int64, Bool) async -> Void,
        onError: @escaping @Sendable (Int, String, Error) async -> Void,
        spaceExhausted: SpacePauseTracker
    ) async throws {
        let fm = FileManager.default
        let sourceAttributes: [FileAttributeKey: Any]
        do {
            sourceAttributes = try fm.attributesOfItem(atPath: source.path)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The card could not even describe the file: a source read failure.
            throw sourceReadError(error)
        }
        let sourceSize = (sourceAttributes[.size] as? NSNumber)?.int64Value ?? 0
        let sourceModificationDate = sourceAttributes[.modificationDate] as? Date
        let sourceIdentity = fileIdentity(from: sourceAttributes)

        let filename = components[components.count - 1]
        var pendingReuse: [FanOutDestination] = []
        var active: [FanOutTemporaryFile] = []
        for destination in destinations {
            if spaceExhausted.isPaused(destination.index) {
                await onError(destination.index, relativePath, Self.outOfSpaceError())
                continue
            }
            // The reuse proof reads the card as well as the backup; its card
            // errors are tagged where they are thrown.
            var failure = ResultFailureReason.destinationUnavailable
            do {
                let parentFD = try destination.root.openOrCreateDirectory(at: Array(components.dropLast()))
                var parentOwnedByTemporaryFile = false
                defer {
                    if !parentOwnedByTemporaryFile { _ = Darwin.close(parentFD) }
                }
                if try PinnedDestinationDirectory.isExistingRegularFile(named: filename, relativeTo: parentFD) {
                    guard allowReuse else {
                        throw FileOperationError.unsafeOperation("Another file appeared before re-copy. Keep the card.")
                    }
                    let destinationFile = try PinnedDestinationFile.open(named: filename, relativeTo: parentFD)
                    failure = .destinationReadbackFailed
                    if isStream {
                        // The clip can be read only once. That read is about
                        // to happen, and the usual check afterwards compares
                        // this file with it. It is never replaced.
                        pendingReuse.append(destination)
                        continue
                    }
                    // Reuse either proves the existing file or throws. It never
                    // returns false: a conflicting file must not be overwritten.
                    try await validateReusableExistingDestinationFile(
                        source: source,
                        destination: destinationFile,
                        sourceSize: sourceSize,
                        verificationMode: verificationMode,
                        checksumService: checksumService,
                        destinationIndex: destination.index,
                        relativePath: relativePath,
                        hooks: hooks,
                        onIOBytes: onIOBytes
                    )
                    pendingReuse.append(destination)
                } else {
                    active.append(try FanOutTemporaryFile(
                        destination: destination,
                        parentFD: parentFD,
                        filename: filename,
                        hooks: hooks
                    ))
                    parentOwnedByTemporaryFile = true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isOutOfSpace(error) {
                    spaceExhausted.pause(destination.index)
                }
                await onError(destination.index, relativePath,
                              ResultFailureReason.taggingBackupFault(Self.classifyingOutOfSpace(error), as: failure))
            }
        }

        guard !active.isEmpty || (isStream && !pendingReuse.isEmpty) else {
            for destination in pendingReuse {
                await onProgress(destination.index, relativePath, sourceSize, true)
            }
            return
        }

        let sourceHandle: FileHandle
        do {
            try hooks?.beforeSourceOpen?(source)
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            if let (ticket, pinned, _) = hooks?.donor {
                guard ticket.identity == (try VerifiedFileIdentity(pinned.snapshot())),
                      ticket.identity.size == sourceSize else { throw sourceChangedError() }
                sourceHandle = try pinned.readingHandle()
            } else {
                sourceHandle = try uncachedSourceHandle(for: source)
            }
            #else
            sourceHandle = try uncachedSourceHandle(for: source)
            #endif
            hooks?.sourceDidOpen?(source)
        } catch is CancellationError {
            for file in active { file.cleanup() }
            throw CancellationError()
        } catch {
            let error = sourceReadError(error)
            for file in active { file.cleanup() }
            for destination in pendingReuse {
                await onError(destination.index, relativePath, error)
            }
            for file in active {
                await onError(file.destination.index, relativePath, error)
            }
            return
        }
        defer { closeFileHandle(sourceHandle, context: source.path) }
        let attempted = active.map(\.destination)
        // A relay's source is a backup, not the card.
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        let sourceIsCard = hooks?.donor == nil
        // A read can fail while the run is stopping. Keep what the card said.
        let cardReadError = Mutex<(any Error)?>(nil)
        #endif

        var initialSourceStat = stat()
        guard fstat(sourceHandle.fileDescriptor, &initialSourceStat) == 0 else {
            let error = sourceReadError(NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unable to inspect source file"]))
            for file in active { file.cleanup() }
            for destination in pendingReuse { await onError(destination.index, relativePath, error) }
            for file in active { await onError(file.destination.index, relativePath, error) }
            return
        }

        // What a complete copy holds. A stream's size is known at its end.
        var copiedSize = sourceSize
        do {
            let chunkSize = 4 * 1024 * 1024
            var bytesRead: Int64 = 0
            var chunkIndex = 0
            // Thorough judges the backups by its second card read. Keep one
            // digest of the first, so two reads that differ blame the card.
            // Paranoid's own digest serves, unless a test damages the stream.
            let keepsFirstRead = verificationMode == .thorough
                || (verificationMode == .paranoid && hooks?.sourceDidRead != nil)
            let firstRead = Mutex(MultiDigestHasher(algorithms: keepsFirstRead ? [.sha256] : []))
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            // The other policies plan from the size.
            let policy = isStream ? .ordinary : hooks?.buffering ?? .ordinary
            let openedIdentity = VerifiedFileIdentity(initialSourceStat)
            let recovery = isStream ? nil : try hooks?.readCheckpoint?(relativePath).map { ticket, root in
                try PartialCheckpoint.Reader(ticket: ticket, root: root, sourceURL: source, source: openedIdentity,
                    path: relativePath, components: components)
            }
            defer { try? recovery?.handle.close() }
            if let recovery { try sourceHandle.seek(toOffset: UInt64(recovery.ticket.partial.size)) }
            var recoveredDigest = SHA256()
            var prefixValidated = recovery == nil && !isStream
            // A relayed copy reads a backup, not the card. A recovered one starts
            // partway in, and reads the whole card file again before its end.
            let samplesCard = verificationMode == .standard && hooks?.donor == nil && recovery == nil && !isStream
            let sample = Mutex(CardSample(fileSize: sourceSize, enabled: samplesCard))
            #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
            let adaptive = !isStream && (policy == .adaptive || hooks?.experimentalWindow != nil)
            let readAhead = !isStream && (policy == .readAhead || hooks?.readAheadLab == true)
            guard !adaptive || !readAhead else {
                throw FileOperationError.unsafeOperation("Choose one buffer policy.")
            }
            #else
            let adaptive = policy == .adaptive
            let readAhead = policy == .readAhead
            #endif
            var window = AdaptiveWriteWindow()
            let timings = Mutex<[Double]>([])
            var prefetched: Data?
            // One outstanding read. The structured child must join before the
            // descriptor can be inspected at EOF, closed, or used to read again.
            @Sendable func nextRead(_ amount: Int) async throws -> Data? {
                guard amount > 0 else { return nil }
                try Task.checkCancellation()
                do { return try await observed(readSource(sourceHandle, upToCount: amount), atMost: amount) }
                catch {
                    if !(error is CancellationError) { cardReadError.withLock { if $0 == nil { $0 = error } } }
                    throw error
                }
            }
            @Sendable func observed(_ read: Data, atMost amount: Int) async throws -> Data {
                let part = hooks?.transformCopySourceRead?(read) ?? read
                firstRead.withLock { $0.update(part) }
                sample.withLock { $0.observe(part) }
                guard !part.isEmpty, part.count <= amount else {
                    recordSourceStabilityFailure(.copyReadShort, sourceIdentityPresent: true, currentSourceIdentityPresent: false)
                    throw sourceChangedError()
                }
                onIOBytes?(-1, relativePath, .sourceReading, part.count, 0, ProcessInfo.processInfo.systemUptime)
                let transformed = try await hooks?.sourceDidRead?(source, part) ?? part
                guard transformed.count == part.count else {
                    recordSourceStabilityFailure(.copyReadLengthMismatch, sourceIdentityPresent: true, currentSourceIdentityPresent: true)
                    throw sourceChangedError()
                }
                return transformed
            }
            #endif
            #if !(BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
            let sample = Mutex(CardSample(fileSize: sourceSize, enabled: verificationMode == .standard && !isStream))
            #endif
            var sourceHasher = MultiDigestHasher(
                algorithms: verificationMode == .quick || verificationMode == .thorough
                    ? []
                    : verificationMode.checksumTypes + [.md5]
            )
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            /// Adds the next block. The last one is judged before any backup
            /// gets it: a direct-final file cannot be taken back once complete.
            func absorb(_ part: Data) throws {
                bytesRead += Int64(part.count)
                sourceHasher.update(part)
                guard bytesRead == sourceSize else { return }
                do {
                    if let (ticket, pinned, root) = hooks?.donor {
                        try ticket.validateStream(sourceHasher.finalize(), size: sourceSize, opened: initialSourceStat,
                                                  relativePath: relativePath, pinned: pinned, root: root)
                    }
                    if let first = hooks?.firstCardRead, first.digests != sourceHasher.finalize() {
                        throw sourceChangedError()
                    }
                } catch {
                    cardReadError.withLock { if $0 == nil { $0 = error } }
                    throw error
                }
            }
            #endif
            @Sendable func writeChunk(_ file: FanOutTemporaryFile, _ chunkData: Data,
                                      _ currentChunkIndex: Int, canSaveCheckpoint: Bool = false) async throws -> TimeInterval {
                var elapsed: TimeInterval = 0
                try Task.checkCancellation()
                if let pauseCheck { try await pauseCheck() }
                try await hooks?.beforeWrite?(
                    file.destination.index,
                    file.destination.root.logicalRootURL,
                    currentChunkIndex
                )
                try Task.checkCancellation()
                // A marker read on every 4 MiB chunk would
                // add thousands of small disk reads to one
                // long clip. Check at entry and every 256 MiB;
                // final coverage validates it again.
                if file.directFinal && currentChunkIndex.isMultiple(of: 64) {
                    try file.destination.root.requireIncompletePublicationStatus()
                }
                try file.destination.measure(bytes: chunkData.count) {
                    try writeAll(chunkData, to: file.temporaryFD) { count, seconds, ended in
                        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                        elapsed += seconds
                        #endif
                        onIOBytes?(file.destination.index, relativePath, .writing, count, seconds, ended)
                    }
                }
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                if let hooks, let save = hooks.saveCheckpoint,
                   hooks.retireCheckpoint == nil || file.destination.index == 0 {
                    try file.checkpoint(chunkData, sourceURL: source, source: openedIdentity, path: relativePath,
                                        stride: hooks.checkpointStride, canSave: canSaveCheckpoint, save: save)
                }
                #endif
                return elapsed
            }
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            if hooks?.useIndependentWriters == true, !isStream, sourceSize > chunkSize, active.count > 1 {
                guard !adaptive, !readAhead, verificationMode == .standard else {
                    throw FileOperationError.unsafeOperation("Unsupported independent queue policy.")
                }
                let lanes = active
                try await IndependentWriters.run(
                    lanes: lanes.count, size: sourceSize,
                    read: { amount in
                        try await pauseCheck?()
                        guard let bytes = try await nextRead(amount) else { throw sourceChangedError() }
                        return bytes
                    },
                    accept: { try absorb($0) },
                    write: { lane, part, index in
                        _ = try await writeChunk(lanes[lane], part, index, canSaveCheckpoint: recovery == nil)
                    },
                    failed: { lane, error in
                        let file = lanes[lane]
                        if Self.isOutOfSpace(error) { spaceExhausted.pause(file.destination.index) }
                        active.removeAll { $0 === file }
                        file.cleanup()
                        // Only the backup is touched in a write lane.
                        await onError(file.destination.index, relativePath,
                                      ResultFailureReason.taggingBackupFault(Self.classifyingOutOfSpace(error)))
                    })
                guard active.isEmpty || bytesRead == sourceSize else { throw sourceChangedError() }
            }
            #endif
            var streamPart: Data?
            if isStream { streamPart = try readStream(source, sourceHandle, offset: 0, upToCount: chunkSize, hooks: hooks) }
            while isStream ? streamPart?.isEmpty == false : bytesRead < sourceSize && !active.isEmpty {
                do {
                    try Task.checkCancellation()
                    if let pauseCheck { try await pauseCheck() }
                } catch {
                    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                    // A block read ahead still says whether the card misread.
                    if let part = prefetched { try? absorb(part) }
                    #endif
                    throw error
                }
                let requested = isStream ? 0 : min(chunkSize, Int(sourceSize - bytesRead))
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                let data: Data
                if let recovery, bytesRead < recovery.ticket.partial.size {
                    let part = try recovery.readPrefix(at: bytesRead, limit: requested)
                    recoveredDigest.update(data: part)
                    if bytesRead + Int64(part.count) == recovery.ticket.partial.size {
                        let saved = Data(recoveredDigest.finalize())
                        try PartialCheckpoint.blamingEarlierCopy {
                            guard saved == recovery.ticket.prefixSHA256 else { throw PartialCheckpoint.Refusal.changed }
                        }
                        try recovery.validate()
                        prefixValidated = true
                    }
                    prefetched = part
                }
                if let part = prefetched {
                    data = part
                    prefetched = nil
                } else if let part = streamPart {
                    data = try await observed(part, atMost: chunkSize)
                } else {
                    guard let part = try await nextRead(requested) else { throw sourceChangedError() }
                    data = part
                }
                try absorb(data)
                let remaining = isStream ? 0 : Int(sourceSize - bytesRead)
                let requestAhead = readAhead ? min(remaining, chunkSize) : 0
                #else
                var data = try streamPart ?? readSource(sourceHandle, upToCount: requested)
                data = hooks?.transformCopySourceRead?(data) ?? data
                firstRead.withLock { [data] in $0.update(data) }
                sample.withLock { [data] in $0.observe(data) }
                guard !data.isEmpty else {
                    recordSourceStabilityFailure(.copyReadShort, sourceIdentityPresent: true,
                                                 currentSourceIdentityPresent: false)
                    throw sourceChangedError()
                }
                bytesRead += Int64(data.count)
                onIOBytes?(-1, relativePath, .sourceReading, data.count, 0, ProcessInfo.processInfo.systemUptime)
                if let sourceDidRead = hooks?.sourceDidRead {
                    let readCount = data.count
                    data = try await sourceDidRead(source, data)
                    guard data.count == readCount else {
                        recordSourceStabilityFailure(.copyReadLengthMismatch, sourceIdentityPresent: true,
                                                     currentSourceIdentityPresent: false)
                        throw sourceChangedError()
                    }
                }
                sourceHasher.update(data)
                #endif
                let filesForChunk = active
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                if bytesRead == sourceSize, let recovery {
                    // The old prefix is payload only. Require an independent
                    // whole-card-file read before admitting the last block.
                    let original = try await uncachedSourceDigests(source,
                        algorithms: verificationMode.checksumTypes + [.md5], relativePath: relativePath,
                        hooks: hooks, onIOBytes: onIOBytes)
                    guard original.identity == openedIdentity, original.digests == sourceHasher.finalize()
                    else { throw sourceChangedError() }
                    try recovery.validate()
                }
                let batch: [Data]
                if adaptive {
                    guard let ready = try window.take(data, last: bytesRead == sourceSize, lanes: active.count) else {
                        chunkIndex += 1
                        continue
                    }
                    batch = ready
                    #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
                    hooks?.experimentalWindow?(.init(firstIndex: chunkIndex + 1 - ready.count, chunks: ready.count,
                        bytes: ready.reduce(0) { $0 + $1.count }, destinations: active.count))
                    #endif
                } else {
                    batch = [data]
                }
                let firstIndex = chunkIndex + 1 - batch.count
                let canSaveCheckpoint = prefixValidated
                #else
                let chunkData = data
                let currentChunkIndex = chunkIndex
                #endif

                func drainWrites() async throws -> [FanOutTemporaryFile] {
                    let results = await withTaskGroup(
                        of: FanOutWriteResult.self,
                        returning: [FanOutWriteResult].self
                    ) { writes in
                        for file in filesForChunk {
                            writes.addTask {
                                do {
                                    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                                    var elapsed: TimeInterval = 0
                                    for (offset, part) in batch.enumerated() {
                                        elapsed += try await writeChunk(file, part, firstIndex + offset,
                                                                       canSaveCheckpoint: canSaveCheckpoint)
                                    }
                                    if adaptive { timings.withLock { $0.append(elapsed) } }
                                    #else
                                    _ = try await writeChunk(file, chunkData, currentChunkIndex)
                                    #endif
                                    return FanOutWriteResult(file: file, error: nil)
                                } catch {
                                    return FanOutWriteResult(file: file, error: error)
                                }
                            }
                        }
                        var completed: [FanOutWriteResult] = []
                        for await result in writes { completed.append(result) }
                        return completed
                    }

                    var survivors: [FanOutTemporaryFile] = []
                    var sawCancellation = false
                    for result in results {
                        if let error = result.error {
                            // One cancelled lane must not erase a sibling's drive
                            // error just because it happened to finish first.
                            if error is CancellationError {
                                sawCancellation = true
                                continue
                            }
                            if Self.isOutOfSpace(error) {
                                spaceExhausted.pause(result.file.destination.index)
                            }
                            result.file.cleanup()
                            // Only the backup is touched in a write lane.
                            await onError(result.file.destination.index, relativePath,
                                          ResultFailureReason.taggingBackupFault(Self.classifyingOutOfSpace(error)))
                        } else {
                            survivors.append(result.file)
                        }
                    }
                    // The outer cancellation handler closes every active file.
                    if sawCancellation { throw CancellationError() }
                    return survivors
                }

                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                // Only the read-ahead policy needs a child task. Join it before
                // inspecting the descriptor again, including on early exit.
                if requestAhead > 0 {
                    async let upcoming: Data? = {
                        try Task.checkCancellation()
                        try await pauseCheck?()
                        return try await nextRead(requestAhead)
                    }()
                    // Judge the read even when no backup is left, or the run is
                    // stopping: it may be the only sign that the card misread.
                    do { active = try await drainWrites() }
                    catch {
                        if let part = try? await upcoming { try? absorb(part) }
                        throw error
                    }
                    guard let part = try await upcoming else { throw sourceChangedError() }
                    guard !active.isEmpty else {
                        try absorb(part)
                        break
                    }
                    prefetched = part
                } else {
                    active = try await drainWrites()
                }
                if adaptive {
                    let seconds = timings.withLock { samples in
                        defer { samples.removeAll(keepingCapacity: true) }
                        return samples
                    }
                    window.observe(seconds: seconds, lostLane: active.count != filesForChunk.count)
                }
                #else
                active = try await drainWrites()
                #endif
                chunkIndex += 1
                // An earlier copy still has to be compared with the whole clip.
                if active.isEmpty && !(isStream && !pendingReuse.isEmpty) { break }
                if isStream { streamPart = try readStream(source, sourceHandle, offset: bytesRead, upToCount: chunkSize, hooks: hooks) }
            }

            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            guard window.isDrained || active.isEmpty else { throw sourceChangedError() }
            // The card was read whole even if the first backup then failed.
            // The others are about to read it again, so keep what it said.
            let keepsEvidence = !active.isEmpty
                || (isStream && !pendingReuse.isEmpty)
                || (hooks?.useVerifiedRelay == true && sourceIsCard && bytesRead == sourceSize)
            #else
            let keepsEvidence = !active.isEmpty || (isStream && !pendingReuse.isEmpty)
            #endif
            if keepsEvidence {
                if isStream {
                    guard bytesRead > 0 else { throw emptyStreamError(source) }
                    copiedSize = bytesRead
                }
                let trailingData = isStream ? Data() : try readSource(sourceHandle, upToCount: 1)
                for piece in sample.withLock({ $0.pieces }) {
                    try Task.checkCancellation()
                    if let pauseCheck { try await pauseCheck() }
                    // One read may return less than asked. That is not a difference.
                    var again = Data()
                    while again.count < piece.count {
                        do { try sourceHandle.seek(toOffset: UInt64(piece.offset) + UInt64(again.count)) }
                        catch { throw sourceReadError(error) }
                        let read = try readSource(sourceHandle, upToCount: piece.count - again.count)
                        let part = try hooks?.transformVerificationSourceRead?(relativePath, read) ?? read
                        guard !part.isEmpty else { break }
                        again.append(part)
                    }
                    guard SHA256.hash(data: again) == piece.digest else {
                        recordSourceStabilityFailure(.copySampleChanged, sourceIdentityPresent: true, currentSourceIdentityPresent: true)
                        throw sourceChangedError()
                    }
                }
                let finalSourceAttributes: [FileAttributeKey: Any]
                do {
                    finalSourceAttributes = try fm.attributesOfItem(atPath: source.path)
                } catch {
                    if error is CancellationError { throw CancellationError() }
                    recordSourceStabilityFailure(.copyPathChanged,
                                                 sourceIdentityPresent: true,
                                                 currentSourceIdentityPresent: false,
                                                 lookupError: error)
                    // The source vanished or changed under the copy.
                    throw sourceLookupFailure(sourceInstabilityError(error))
                }
                var finalSourceStat = stat()
                guard bytesRead == copiedSize else {
                    recordSourceStabilityFailure(.copyFinalCoverage,
                                                 changedFields: sourceAttributeChangedFields(
                                                    initialSize: sourceSize,
                                                    initialModificationDate: sourceModificationDate,
                                                    initialIdentity: sourceIdentity,
                                                    finalAttributes: finalSourceAttributes),
                                                 sourceIdentityPresent: true,
                                                 currentSourceIdentityPresent: true)
                    throw sourceChangedError()
                }
                guard trailingData.isEmpty else {
                    recordSourceStabilityFailure(.copyFinalTrailingData,
                                                 changedFields: sourceAttributeChangedFields(
                                                    initialSize: sourceSize,
                                                    initialModificationDate: sourceModificationDate,
                                                    initialIdentity: sourceIdentity,
                                                    finalAttributes: finalSourceAttributes),
                                                 sourceIdentityPresent: true,
                                                 currentSourceIdentityPresent: true)
                    throw sourceChangedError()
                }
                guard fstat(sourceHandle.fileDescriptor, &finalSourceStat) == 0 else {
                    let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    recordSourceStabilityFailure(.copyFinalDescriptorLookup, initial: verifiedIdentity(from: initialSourceStat),
                                                 currentSourceIdentityPresent: false, lookupError: failure)
                    throw sourceLookupFailure(sourceChangedError())
                }
                let finalDescriptorIdentity = verifiedIdentity(from: finalSourceStat)
                guard pinnedFileRemainedStable(initialSourceStat, finalSourceStat) else {
                    recordSourceStabilityFailure(.copyDescriptorChanged,
                                                 initial: verifiedIdentity(from: initialSourceStat),
                                                 current: finalDescriptorIdentity)
                    throw sourceChangedError()
                }
                guard sourceRemainedStable(
                    initialSize: sourceSize,
                    initialModificationDate: sourceModificationDate,
                    initialIdentity: sourceIdentity,
                    finalAttributes: finalSourceAttributes
                ) else {
                    recordSourceStabilityFailure(.copyPathChanged,
                                                 changedFields: sourceAttributeChangedFields(
                                                    initialSize: sourceSize,
                                                    initialModificationDate: sourceModificationDate,
                                                    initialIdentity: sourceIdentity,
                                                    finalAttributes: finalSourceAttributes),
                                                 sourceIdentityPresent: true,
                                                 currentSourceIdentityPresent: true)
                    throw sourceChangedError()
                }
                if verificationMode == .thorough {
                    let second = try await uncachedSourceDigests(
                        source,
                        algorithms: verificationMode.checksumTypes + [.md5],
                        relativePath: relativePath,
                        hooks: hooks, onIOBytes: onIOBytes
                    )
                    guard second.digests.sha256 == firstRead.withLock({ $0.finalize().sha256 }) else { throw sourceChangedError() }
                    await onSourceReadEvidence(relativePath, second)
                } else if verificationMode != .quick {
                    let hash = sourceHasher.finalize()
                    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                    try recovery?.validate()
                    if let (ticket, pinned, root) = hooks?.donor {
                        guard VerifiedFileIdentity(finalSourceStat) == ticket.identity else {
                            throw sourceChangedError()
                        }
                        try ticket.validateStream(hash, size: sourceSize, opened: initialSourceStat,
                                                  relativePath: relativePath, pinned: pinned, root: root)
                    }
                    if let first = hooks?.firstCardRead,
                       first.digests != hash || first.identity != verifiedIdentity(from: finalSourceStat) {
                        throw sourceChangedError()
                    }
                    #endif
                    await onSourceReadEvidence(relativePath, SourceReadEvidence(
                        digests: hash, identity: verifiedIdentity(from: finalSourceStat),
                        streamedSize: isStream ? copiedSize : nil,
                        rawSHA256: firstRead.withLock { $0.finalize().sha256 }))
                }
            }
        } catch is CancellationError {
            for file in active { file.cleanup() }
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            if let error = cardReadError.withLock({ $0 }), ResultFailureReason.isCardFault(error) {
                for destination in attempted { await onError(destination.index, relativePath, error) }
            }
            #endif
            throw CancellationError()
        } catch {
            for file in active { file.cleanup() }
            for destination in pendingReuse {
                await onError(destination.index, relativePath, error)
            }
            for file in active {
                await onError(file.destination.index, relativePath, error)
            }
            // Every backup had already dropped out. The misread must still be
            // reported. A relay takes it as its first backup's fault.
            if active.isEmpty, ResultFailureReason.isCardFault(error) {
                for destination in attempted { await onError(destination.index, relativePath, error) }
            }
            return
        }

        for destination in pendingReuse {
            await onProgress(destination.index, relativePath, copiedSize, true)
        }
        for file in active {
            var reason = ResultFailureReason.destinationUnavailable
            do {
                try Task.checkCancellation()
                if let pauseCheck { try await pauseCheck() }
                var temporaryInfo = stat()
                guard fstat(file.temporaryFD, &temporaryInfo) == 0,
                      Int64(temporaryInfo.st_size) == copiedSize else {
                    throw NSError(domain: "DestinationWriter", code: -2, userInfo: [NSLocalizedDescriptionKey: "Size mismatch after copy"])
                }
                var modificationSeconds = sourceModificationDate.map { Int($0.timeIntervalSince1970) }
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                if let ticket = hooks?.donor?.0 { modificationSeconds = ticket.cardModificationSeconds }
                #endif
                if let modificationSeconds {
                    var times = [
                        timespec(tv_sec: modificationSeconds, tv_nsec: 0),
                        timespec(tv_sec: modificationSeconds, tv_nsec: 0)
                    ]
                    guard futimens(file.temporaryFD, &times) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unable to preserve destination modification date"])
                    }
                }
                try hooks?.beforeFlush?(file.destination.index, file.destination.root.logicalRootURL)
                try file.destination.measure(bytes: 0) {
                    try PinnedDestinationDirectory.flushToMedium(file.temporaryFD)
                }
                try hooks?.beforeClose?(file.destination.index, file.destination.root.logicalRootURL)
                if file.directFinal {
                    try PinnedDestinationDirectory.namedFileMatchesOpenFile(
                        file.temporaryFD, named: file.filename, relativeTo: file.parentFD
                    )
                }
                try file.closeTemporaryFile()
                try hooks?.beforePublish?(file.destination.index, file.destination.root.logicalRootURL)
                do {
                    if !file.directFinal {
                        try PinnedDestinationDirectory.publishTemporaryFile(
                            named: file.temporaryName,
                            as: file.filename,
                            relativeTo: file.parentFD
                        )
                    }
                } catch {
                    let failure = error as NSError
                    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                    if hooks?.useVerifiedRelay == true { throw error }
                    #endif
                    guard allowReuse, !isStream, verificationMode != .quick,
                          failure.domain == NSPOSIXErrorDomain, failure.code == Int(EEXIST) else { throw error }
                    // A matching file may appear after the initial exists check
                    // (including filesystem-created AppleDouble metadata). Never
                    // replace it: use the same pinned, uncached reuse proof as a
                    // file that was already present at the start of this copy.
                    reason = .destinationReadbackFailed
                    let existing = try file.destination.root.openRegularFile(at: components)
                    try await validateReusableExistingDestinationFile(
                        source: source, destination: existing, sourceSize: sourceSize,
                        verificationMode: verificationMode, checksumService: checksumService,
                        destinationIndex: file.destination.index, relativePath: relativePath,
                        hooks: hooks, onIOBytes: onIOBytes)
                    file.cleanup()
                    await onProgress(file.destination.index, relativePath, sourceSize, true)
                    continue
                }
                file.markPublished()
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                if file.hasCheckpoint { try hooks?.retireCheckpoint?(relativePath) }
                #endif
                try PinnedDestinationDirectory.synchronizeDirectory(file.parentFD)
                try file.checkDirectFinalName()
                try hooks?.afterPublish?(file.destination.index, file.destination.root.logicalRootURL)
                try file.checkDirectFinalName()
                if let output = file.publishedFile {
                    await onPublished(file.destination.index, relativePath, output)
                }
                await onProgress(file.destination.index, relativePath, copiedSize, false)
            } catch is CancellationError {
                file.cleanup()
                throw CancellationError()
            } catch {
                if Self.isOutOfSpace(error) {
                    spaceExhausted.pause(file.destination.index)
                }
                file.cleanup()
                await onError(file.destination.index, relativePath,
                              ResultFailureReason.taggingBackupFault(Self.classifyingOutOfSpace(error), as: reason))
            }
        }
    }

    /// Keeps work-meter phases distinct for both early and raced reuse proofs.
    private static func reuseValidationIOCallback(_ callback: IOByteCallback?) -> IOByteCallback? {
        guard let callback else { return nil }
        return { index, path, phase, bytes, duration, ended in
            let reusePhase: TransferIOPhase
            switch phase {
            case .readingBack: reusePhase = .validatingExisting
            case .sourceHashing: reusePhase = .sourceReuseHashing
            default: reusePhase = phase
            }
            callback(index, path, reusePhase, bytes, duration, ended)
        }
    }

    private static func reuseComparisonIOCallback(_ callback: IOByteCallback?) -> IOByteCallback? {
        guard let callback else { return nil }
        return { index, path, phase, bytes, duration, ended in
            let reusePhase: TransferIOPhase
            switch phase {
            case .readingBack: reusePhase = .destinationReuseComparing
            case .sourceVerifying: reusePhase = .sourceReuseComparing
            default: reusePhase = phase
            }
            callback(index, path, reusePhase, bytes, duration, ended)
        }
    }

    private static func uncachedSourceHandle(for source: URL) throws -> FileHandle {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let fd = source.path.withCString { Darwin.open($0, flags) }
        guard fd >= 0 else {
            throw sourceReadError(NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unable to open source file"]))
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fd)
            throw sourceReadError(FileOperationError.unsafeOperation("Source item is not a regular file"))
        }
        guard UncachedReads.begin(fd) else {
            let failure = errno
            _ = Darwin.close(fd)
            throw sourceReadError(NSError(domain: NSPOSIXErrorDomain, code: Int(failure), userInfo: [NSLocalizedDescriptionKey: "Unable to bypass the source read cache"]))
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func sourceReadError(_ error: Error) -> NSError {
        let original = error as NSError
        var info = ResultFailureReason.details(of: error)
        if info[ResultFailureReason.userInfoKey] == nil {
            let changedDuringChecksum = original.domain == "ChecksumEngine" && [-10, -11].contains(original.code)
            info[ResultFailureReason.userInfoKey] = changedDuringChecksum
                ? ResultFailureReason.sourceUnstable.rawValue : ResultFailureReason.sourceReadFailed.rawValue
        }
        return NSError(domain: original.domain, code: original.code, userInfo: info)
    }

    private static func readSource(_ handle: FileHandle, upToCount count: Int) throws -> Data {
        do { return try handle.read(upToCount: count) ?? Data() }
        catch is CancellationError { throw CancellationError() }
        catch { throw sourceReadError(error) }
    }

    /// Reads a clip that is produced while it is read. Foundation may trust
    /// the size a file announces, and these announce none.
    private static func readStream(_ source: URL, _ handle: FileHandle, offset: Int64, upToCount count: Int,
                                   hooks: FanOutHooks?) throws -> Data {
        try Task.checkCancellation()
        do {
            if let read = hooks?.readStream { return try read(source, offset, count) }
            var data = Data(count: count)
            while true {
                let got = data.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, count) }
                if got >= 0 { return data.prefix(got) }
                guard errno == EINTR else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw sourceReadError(error) }
    }

    private static func emptyStreamError(_ source: URL) -> Error {
        sourceReadError(NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError, userInfo: [
            NSLocalizedDescriptionKey: "CODEX gave no data for \(source.lastPathComponent). It was not copied. Keep the original card."]))
    }

    private static func writeAll(
        _ data: Data,
        to fd: Int32,
        onWritten: (Int, TimeInterval, TimeInterval) -> Void
    ) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let started = ProcessInfo.processInfo.systemUptime
                let count = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if count > 0 {
                    written += count
                    // Count successful syscalls even if a later write for the
                    // same chunk fails and the temporary file is discarded.
                    let ended = ProcessInfo.processInfo.systemUptime
                    onWritten(count, ended - started, ended)
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unable to write destination file"])
                }
            }
        }
    }

    static func sourceChangedError() -> NSError {
        NSError(
            domain: "DestinationWriter",
            code: -4,
            userInfo: [
                NSLocalizedDescriptionKey: "Source file changed during copy; keep the source and inspect the backup for a partial file",
                ResultFailureReason.userInfoKey: ResultFailureReason.sourceUnstable.rawValue
            ]
        )
    }

    private static func sourceInstabilityError(_ error: Error) -> NSError {
        let original = error as NSError
        var info = ResultFailureReason.details(of: error)
        info[ResultFailureReason.userInfoKey] = ResultFailureReason.sourceUnstable.rawValue
        return NSError(domain: original.domain, code: original.code, userInfo: info)
    }

    /// Set when the card gave no answer about a file, not a different one.
    /// Then it may have been pulled.
    static let sourceLookupFailedKey = "BitMatchSourceLookupFailed"

    private static func sourceLookupFailure(_ error: NSError) -> NSError {
        var info = ResultFailureReason.details(of: error)
        info[sourceLookupFailedKey] = true
        return NSError(domain: error.domain, code: error.code, userInfo: info)
    }

    private static func recordSourceStabilityFailure(
        _ stage: SharedLogger.SourceStabilityStage,
        initial: VerifiedFileIdentity? = nil,
        current: VerifiedFileIdentity? = nil,
        changedFields suppliedFields: [SharedLogger.IdentityField]? = nil,
        sourceIdentityPresent: Bool? = nil,
        currentSourceIdentityPresent: Bool? = nil,
        lookupError: Error? = nil
    ) {
        let fields = suppliedFields ?? sourceIdentityChangedFields(initial, current)
        SharedLogger.sourceStabilityRejected(
            run: TransferDiagnostics.runID,
            stage: stage,
            ordinal: TransferDiagnostics.verifyOrdinal,
            changedFields: fields,
            sourceIdentityPresent: sourceIdentityPresent ?? (initial != nil),
            currentSourceIdentityPresent: currentSourceIdentityPresent ?? (current != nil),
            lookupError: lookupError
        )
    }

    private static func sourceIdentityChangedFields(
        _ initial: VerifiedFileIdentity?, _ current: VerifiedFileIdentity?
    ) -> [SharedLogger.IdentityField] {
        guard let initial, let current else { return [] }
        var fields: [SharedLogger.IdentityField] = []
        if initial.device != current.device { fields.append(.device) }
        if initial.inode != current.inode { fields.append(.inode) }
        if initial.size != current.size { fields.append(.size) }
        if initial.modificationSeconds != current.modificationSeconds
            || initial.modificationNanoseconds != current.modificationNanoseconds { fields.append(.modificationTime) }
        if initial.changeSeconds != current.changeSeconds
            || initial.changeNanoseconds != current.changeNanoseconds { fields.append(.changeTime) }
        return fields
    }

    private static func sourceAttributeChangedFields(
        initialSize: Int64,
        initialModificationDate: Date?,
        initialIdentity: (volume: UInt64?, file: UInt64?),
        finalAttributes: [FileAttributeKey: Any]
    ) -> [SharedLogger.IdentityField] {
        var fields: [SharedLogger.IdentityField] = []
        let finalSize = (finalAttributes[.size] as? NSNumber)?.int64Value ?? -1
        if initialSize != finalSize { fields.append(.size) }
        let finalIdentity = fileIdentity(from: finalAttributes)
        if let before = initialIdentity.volume, let after = finalIdentity.volume, before != after {
            fields.append(.device)
        }
        if let before = initialIdentity.file, let after = finalIdentity.file, before != after {
            fields.append(.inode)
        }
        let finalModificationDate = finalAttributes[.modificationDate] as? Date
        if initialModificationDate != finalModificationDate { fields.append(.modificationTime) }
        return fields
    }
    #endif

    #if canImport(Darwin)
    /// A folder that cannot be made gets no result row: rows are files, and
    /// the saved plan counts files. Each file below it tries to make the
    /// folder again and fails as its own row. Returns the folders that failed.
    private static func createDirectoryTreeSafely(
        from sourceRoot: URL,
        in pinnedRoot: PinnedDestinationDirectory
    ) throws -> [String] {
        var failed: [String] = []
        let entries: [CardSource.TreeEntry]
        do { entries = try CardSource.enumerateTree(base: sourceRoot) }
        catch is CancellationError { throw CancellationError() }
        catch { throw sourceReadError(error) }
        for entry in entries where entry.kind == .directory {
            try Task.checkCancellation()
            guard let components = safeRelativeComponents(entry.relativePath) else {
                SharedLogger.warning("Skipped an unsafe folder path: \(entry.relativePath)", category: .transfer)
                failed.append(entry.relativePath)
                continue
            }
            do {
                let fd = try pinnedRoot.openOrCreateDirectory(at: components)
                _ = Darwin.close(fd)
            } catch {
                SharedLogger.warning("Could not make folder \(entry.relativePath): \(error.localizedDescription)", category: .transfer)
                failed.append(entry.relativePath)
            }
        }
        return failed
    }
    #endif

    private static func safeRelativeComponents(_ relativePath: String) -> [String]? {
        PathContainment.validatedRelativeComponents(relativePath)
    }

    private static func closeFileHandle(_ handle: FileHandle, context: String) {
        do {
            try handle.close()
        } catch {
            SharedLogger.warning("Failed to close file handle for \(context): \(error)", category: .transfer)
        }
    }


    #if canImport(Darwin)
    /// `contentDiffers`: same size, different bytes or checksum. That is
    /// either a rewritten backup or a card that read back differently, so it
    /// gets a token that leaves the card unproven; a size difference is
    /// plainly a different file.
    private static func reuseConflict(_ reason: String, relativePath: String, contentDiffers: Bool = false) -> NSError {
        guard (relativePath as NSString).lastPathComponent.hasPrefix("._") else {
            return existingDestinationConflictError(reason, failureReason: contentDiffers
                ? .existingDestinationContentDiffers : .existingDestinationConflict)
        }
        return existingDestinationConflictError(
            "A hidden companion file on the backup differs from the source. macOS can create or update these files on exFAT drives. BitMatch is refusing to overwrite it. Nothing was overwritten. Keep the source intact and export the results before retrying.",
            failureReason: .companionConflict
        )
    }

    private static func validateReusableExistingDestinationFile(
        source: URL,
        destination: PinnedDestinationFile,
        sourceSize: Int64,
        verificationMode: VerificationMode,
        checksumService: any ChecksumService,
        destinationIndex: Int,
        relativePath: String,
        hooks: FanOutHooks?,
        onIOBytes: IOByteCallback?
    ) async throws {
        if verificationMode != .quick, try await extendedRecordVerification(
            source: source, pinnedDestination: destination, relativePath: relativePath,
            checksumService: checksumService, sourceReadEvidence: nil) != nil { return }
        let destinationInfo = try destination.snapshot()
        guard Int64(destinationInfo.st_size) == sourceSize else {
            if ASCMHLExtension.isChain(relativePath) {
                throw reuseConflict("This folder holds a different version of the card’s ASC MHL record. Copy the card to a new folder", relativePath: relativePath)
            }
            throw reuseConflict("Existing destination file differs in size", relativePath: relativePath)
        }

        if verificationMode == .quick {
            throw existingDestinationConflictError(
                "Quick mode cannot prove an existing destination file matches. Choose Standard verification to check existing files without overwriting them."
            )
        }

        // Paranoid reuse matches the copy verify path
        // (`verifyPinnedDestinationFile`): byte-by-byte comparison plus SHA-256.
        if verificationMode == .paranoid {
            guard try await byteComparison(
                source: source,
                pinnedDestination: destination,
                destinationIndex: destinationIndex,
                relativePath: relativePath,
                hooks: hooks,
                onIOBytes: reuseComparisonIOCallback(onIOBytes)
            ) else {
                throw reuseConflict("Existing destination file bytes differ; refusing to overwrite it", relativePath: relativePath, contentDiffers: true)
            }
        }

        guard try await checksumsMatch(
            source: source,
            pinnedDestination: destination,
            verificationMode: verificationMode,
            checksumService: checksumService,
            destinationIndex: destinationIndex,
            relativePath: relativePath,
            hooks: hooks,
            onIOBytes: reuseValidationIOCallback(onIOBytes)
        ) else {
            throw reuseConflict("Existing destination file checksum differs; refusing to overwrite it", relativePath: relativePath, contentDiffers: true)
        }

    }

    /// Verifies a destination file by opening it below `pinnedRoot`. The URL
    /// returned to callers remains presentation metadata; no destination read
    /// follows that URL after the directory has been pinned.
    ///
    /// The destination side of every checksum comparison always reads
    /// through one pinned, descriptor-relative handle (`pinnedDestinationDigests`),
    /// in every verification mode including `.standard`/`.quick`, so the
    /// TOCTOU protection the pinned-reads hardening added is never bypassed.
    /// The source digest comes from the stable fan-out read in a transfer; a
    /// direct verification call falls back to the caller's checksum service.
    public static func verifyPinnedDestinationFile(
        source: URL,
        pinnedRoot: PinnedDestinationDirectory,
        relativePath: String,
        verificationMode: VerificationMode,
        checksumService: any ChecksumService
    ) async throws -> VerificationResult {
        try await verifyPinnedDestinationFile(
            source: source,
            pinnedRoot: pinnedRoot,
            relativePath: relativePath,
            verificationMode: verificationMode,
            checksumService: checksumService,
            clipURL: nil
        ).verification
    }

    /// Verifies and then performs the advisory atom scan through the same
    /// pinned file object. A failed advisory read returns no finding and does
    /// not alter the checksum result.
    static func verifyPinnedDestinationFileAndInspectClip(
        source: URL,
        pinnedRoot: PinnedDestinationDirectory,
        relativePath: String,
        verificationMode: VerificationMode,
        checksumService: any ChecksumService,
        clipURL: URL,
        sourceReadEvidence: SourceReadEvidence? = nil,
        destinationIndex: Int = -1,
        hooks: FanOutHooks? = nil,
        onIOBytes: IOByteCallback? = nil,
        inspection: @Sendable (PinnedDestinationFile) throws -> ClipIntegrityFinding = {
            try $0.inspectClipIntegrity()
        }
    ) async throws -> (verification: VerificationResult, clipIntegrity: ClipIntegrityFinding?) {
        try await verifyPinnedDestinationFile(
            source: source,
            pinnedRoot: pinnedRoot,
            relativePath: relativePath,
            verificationMode: verificationMode,
            checksumService: checksumService,
            clipURL: clipURL,
            sourceReadEvidence: sourceReadEvidence,
            destinationIndex: destinationIndex,
            hooks: hooks,
            onIOBytes: onIOBytes,
            inspection: inspection
        )
    }

    private static func verifyPinnedDestinationFile(
        source: URL,
        pinnedRoot: PinnedDestinationDirectory,
        relativePath: String,
        verificationMode: VerificationMode,
        checksumService: any ChecksumService,
        clipURL: URL?,
        sourceReadEvidence: SourceReadEvidence? = nil,
        destinationIndex: Int = -1,
        hooks: FanOutHooks? = nil,
        onIOBytes: IOByteCallback? = nil,
        inspection: @Sendable (PinnedDestinationFile) throws -> ClipIntegrityFinding = {
            try $0.inspectClipIntegrity()
        }
    ) async throws -> (verification: VerificationResult, clipIntegrity: ClipIntegrityFinding?) {
        guard let components = safeRelativeComponents(relativePath) else {
            throw FileOperationError.unsafeOperation("Invalid destination file path")
        }
        let destination = try pinnedRoot.openRegularFile(at: components)
        let startTime = Date()
        let verification: VerificationResult

        let checksumTypes = verificationMode.checksumTypes
        guard !checksumTypes.isEmpty else {
            throw FileOperationError.unsafeOperation("Verification mode does not provide a checksum")
        }
        if let extended = try await extendedRecordVerification(
            source: source, pinnedDestination: destination, relativePath: relativePath,
            checksumService: checksumService, sourceReadEvidence: sourceReadEvidence) { return (extended, nil) }
        if verificationMode == .paranoid {
            let matches = try await byteComparison(
                source: source,
                pinnedDestination: destination,
                firstCardRead: sourceReadEvidence,
                destinationIndex: destinationIndex,
                relativePath: relativePath,
                hooks: hooks,
                onIOBytes: onIOBytes
            )
            // Paranoid mode still byte-compares through the pinned handle,
            // and also computes a real SHA-256 digest (source via the stable
            // fan-out read, destination via the pinned readback handle)
            // so MHL files carry a usable checksum instead of a
            // "byte-comparison" placeholder.
            let digest: VerificationResult
            do {
                digest = try await multiDigestVerification(
                    source: source,
                    pinnedDestination: destination,
                    requiredTypes: checksumTypes,
                    checksumService: checksumService,
                    sourceReadEvidence: sourceReadEvidence,
                    destinationIndex: destinationIndex,
                    relativePath: relativePath,
                    hooks: hooks,
                    onIOBytes: onIOBytes
                )
            } catch where !matches && !ResultFailureReason.isCardFault(error) {
                // The bytes were already seen to differ. Neither a later
                // backup read error nor a cancellation may lose that. A card
                // fault stays one, which already keeps the card. A reader can
                // be cancelled without its task: cancel the task too, so the
                // caller records the difference and then stops.
                if error is CancellationError { withUnsafeCurrentTask { $0?.cancel() } }
                digest = VerificationResult(
                    sourceChecksum: "", destinationChecksum: "", matches: false, checksumType: .sha256,
                    processingTime: Date().timeIntervalSince(startTime), fileSize: (try? destination.snapshot()).map { Int64($0.st_size) } ?? 0)
            }
            verification = VerificationResult(
                sourceChecksum: digest.sourceChecksum,
                destinationChecksum: digest.destinationChecksum,
                matches: matches && digest.matches,
                checksumType: .sha256,
                processingTime: Date().timeIntervalSince(startTime),
                fileSize: digest.fileSize,
                sourceDigests: digest.sourceDigests,
                destinationDigests: digest.destinationDigests,
                destinationReadIdentity: digest.destinationReadIdentity
            )
        } else {
            verification = try await multiDigestVerification(
                source: source,
                pinnedDestination: destination,
                requiredTypes: checksumTypes,
                checksumService: checksumService,
                sourceReadEvidence: sourceReadEvidence,
                destinationIndex: destinationIndex,
                relativePath: relativePath,
                hooks: hooks,
                onIOBytes: onIOBytes
            )
        }

        let clipIntegrity: ClipIntegrityFinding?
        if verification.matches, let clipURL, ClipIntegrityCheck.supports(clipURL) {
            do {
                if let ordinal = TransferDiagnostics.verifyOrdinal {
                    SharedLogger.verifyEvent(.clipInspectionStarted, run: TransferDiagnostics.runID, ordinal: ordinal, destinationIndex: destinationIndex, bytes: verification.fileSize)
                }
                defer {
                    if let ordinal = TransferDiagnostics.verifyOrdinal {
                        SharedLogger.verifyEvent(.clipInspectionFinished, run: TransferDiagnostics.runID, ordinal: ordinal, destinationIndex: destinationIndex, bytes: verification.fileSize)
                    }
                }
                clipIntegrity = try inspection(destination)
            } catch {
                SharedLogger.warning(
                    "Clip integrity inspection failed for \(relativePath): \(error.localizedDescription)",
                    category: .transfer
                )
                clipIntegrity = nil
            }
        } else {
            clipIntegrity = nil
        }
        return (verification, clipIntegrity)
    }

    /// An earlier run added its entry to the card's ASC MHL chain on this
    /// backup. It still holds the card's file exactly, so copying the card
    /// again must accept it. Nil for every other file, which takes the usual
    /// checks. A chain is a few kilobytes, so both sides are compared whole.
    private static func extendedRecordVerification(
        source: URL, pinnedDestination: PinnedDestinationFile, relativePath: String,
        checksumService: any ChecksumService, sourceReadEvidence: SourceReadEvidence?
    ) async throws -> VerificationResult? {
        guard ASCMHLExtension.isChain(relativePath) else { return nil }
        let started = Date()
        let sourceSize = try sourceFileSize(source)
        let before = try pinnedDestination.snapshot()
        guard Int64(before.st_size) > sourceSize else { return nil }
        let card: Data?
        do {
            let handle = try uncachedSourceHandle(for: source)
            defer { try? handle.close() }
            card = try ASCMHLExtension.bytes(handle, size: sourceSize)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw sourceReadError(error)
        }
        guard let card else { return nil }
        let digest = ASCMHLExtension.hex(SHA256.hash(data: card))
        if let first = sourceReadEvidence?.digests.sha256, first.lowercased() != digest { throw sourceChangedError() }
        let handle = try pinnedDestination.readingHandle()
        defer { try? handle.close() }
        _ = UncachedReads.begin(handle.fileDescriptor)
        guard let bytes = try ASCMHLExtension.bytes(handle, size: Int64(before.st_size)),
              ASCMHLExtension.original(in: bytes, size: sourceSize, sha256: digest) == card else { return nil }
        // Its added entries have to be intact as well. An entry an earlier run
        // was stopped in the middle of is removed when this run adds its own.
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &path) == 0 else { return nil }
        let directory = URL(fileURLWithPath: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }).deletingLastPathComponent()
        guard let intact = try ASCMHLExtension.addedEntriesAreIntact(
                bytes, in: directory, unfinished: ASCMHLGenerator.unfinishedManifests(in: directory)),
              intact.inode == UInt64(before.st_ino), intact.device == before.st_dev else { return nil }
        let identity = VerifiedFileIdentity(before)
        guard VerifiedFileIdentity(try pinnedDestination.snapshot()) == identity,
              pinnedDestination.nameStillMatchesPinnedFile(before) else { return nil }
        let digests = VerifiedDigests(sha256: digest)
        var result = VerificationResult(
            sourceChecksum: digest, destinationChecksum: digest, matches: true, checksumType: .sha256,
            processingTime: Date().timeIntervalSince(started), fileSize: sourceSize,
            sourceDigests: digests, destinationDigests: digests, destinationReadIdentity: identity)
        result.published = ExtendedChainFile(size: Int64(bytes.count), sha256: ASCMHLExtension.hex(SHA256.hash(data: bytes)))
        return result
    }

    private static func checksumsMatch(
        source: URL,
        pinnedDestination: PinnedDestinationFile,
        verificationMode: VerificationMode,
        checksumService: any ChecksumService,
        destinationIndex: Int,
        relativePath: String,
        hooks: FanOutHooks?,
        onIOBytes: IOByteCallback?
    ) async throws -> Bool {
        let types = verificationMode.checksumTypes
        guard !types.isEmpty else { return false }
        return try await multiDigestVerification(
            source: source,
            pinnedDestination: pinnedDestination,
            requiredTypes: types,
            checksumService: checksumService,
            sourceReadEvidence: nil,
            destinationIndex: destinationIndex,
            relativePath: relativePath,
            hooks: hooks,
            onIOBytes: onIOBytes
        ).matches
    }

    /// Every destination digest is produced by one pinned, cache-bypassing
    /// read. A transfer supplies either Standard's stable fan-out evidence or
    /// Thorough's separately read evidence; direct verification and reuse
    /// retain the service fallback.
    private static func multiDigestVerification(
        source: URL,
        pinnedDestination: PinnedDestinationFile,
        requiredTypes: [ChecksumAlgorithm],
        checksumService: any ChecksumService,
        sourceReadEvidence: SourceReadEvidence?,
        destinationIndex: Int,
        relativePath: String,
        hooks: FanOutHooks?,
        onIOBytes: IOByteCallback?
    ) async throws -> VerificationResult {
        let startTime = Date()
        var sourceValues: [ChecksumAlgorithm: String] = [:]
        let sourceSize = try sourceFileSize(source)
        func sourceChecksum(_ type: ChecksumAlgorithm) async throws -> String {
            let lastBytes = Mutex<Int64>(0)
            do {
                return try await checksumService.generateChecksum(for: source, type: type) { fraction, _ in
                    guard fraction.isFinite else { return }
                    let current: Int64 = fraction >= 1 ? sourceSize
                        : max(0, Int64(Double(sourceSize) * max(0, fraction)))
                    let delta = lastBytes.withLock { last -> Int64 in
                        let delta = max(0, current - last)
                        last = max(last, current)
                        return delta
                    }
                    if delta > 0 {
                        onIOBytes?(destinationIndex, relativePath, .sourceHashing, Int(delta), 0, ProcessInfo.processInfo.systemUptime)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw sourceReadError(error)
            }
        }
        if let sourceReadEvidence {
            let copied = hooks?.recordedCardIdentityBeforeVerify?(relativePath, sourceReadEvidence.identity)
                ?? sourceReadEvidence.identity
            // An empty file may get another number on exFAT. An HDE clip only
            // looks empty.
            func isWhatWasCopied(_ current: VerifiedFileIdentity) -> Bool {
                current == copied || (sourceReadEvidence.streamedSize == nil && copied.isSameEmptyFile(as: current))
            }
            let beforeIdentity = try sourceIdentity(at: source, stage: .checksumIdentityBefore)
            guard isWhatWasCopied(beforeIdentity) else {
                recordSourceStabilityFailure(.checksumIdentityBefore, initial: copied, current: beforeIdentity)
                throw sourceChangedError()
            }
            for type in requiredTypes {
                if let value = sourceReadEvidence.digests[type] {
                    sourceValues[type] = value
                } else {
                    sourceValues[type] = try await sourceChecksum(type)
                }
            }
            let afterIdentity = try sourceIdentity(at: source, stage: .checksumIdentityAfter)
            guard isWhatWasCopied(afterIdentity) else {
                recordSourceStabilityFailure(.checksumIdentityAfter, initial: copied, current: afterIdentity)
                throw sourceChangedError()
            }
        } else {
            for type in requiredTypes {
                sourceValues[type] = try await sourceChecksum(type)
            }
        }
        // MD5 is collected in the same pass even when SHA-256 is the only
        // verdict algorithm, so a later ASC MHL never needs another disk read.
        let destinationRead = try await pinnedDestinationDigests(
            pinnedDestination,
            algorithms: Array(Set(requiredTypes + [.md5])),
            destinationIndex: destinationIndex,
            relativePath: relativePath,
            hooks: hooks,
            onIOBytes: onIOBytes
        )
        let primary = requiredTypes.contains(.sha256) ? ChecksumAlgorithm.sha256 : requiredTypes[0]
        let matches = requiredTypes.allSatisfy { type in
            guard let sourceDigest = sourceValues[type],
                  let destinationDigest = destinationRead.digests[type] else { return false }
            return sourceDigest.caseInsensitiveCompare(destinationDigest) == .orderedSame
        }
        let sourceDigests = VerifiedDigests(
            sha256: sourceValues[.sha256] ?? sourceReadEvidence?.digests.sha256,
            sha1: sourceValues[.sha1] ?? sourceReadEvidence?.digests.sha1,
            md5: sourceValues[.md5] ?? sourceReadEvidence?.digests.md5
        )
        return VerificationResult(
            sourceChecksum: sourceValues[primary] ?? "",
            destinationChecksum: destinationRead.digests[primary] ?? "",
            matches: matches,
            checksumType: primary,
            processingTime: Date().timeIntervalSince(startTime),
            fileSize: try sourceReadEvidence?.streamedSize ?? sourceFileSize(source),
            sourceDigests: sourceDigests,
            destinationDigests: destinationRead.digests,
            destinationReadIdentity: destinationRead.identity
        )
    }

    private struct PinnedDigestRead: Sendable {
        let digests: VerifiedDigests
        let identity: VerifiedFileIdentity
    }

    private struct MultiDigestHasher {
        private let algorithms: Set<ChecksumAlgorithm>
        private var sha256 = SHA256()
        private var sha1 = Insecure.SHA1()
        private var md5 = Insecure.MD5()

        init(algorithms: [ChecksumAlgorithm]) {
            self.algorithms = Set(algorithms)
        }

        mutating func update(_ data: Data) {
            if algorithms.contains(.sha256) { sha256.update(data: data) }
            if algorithms.contains(.sha1) { sha1.update(data: data) }
            if algorithms.contains(.md5) { md5.update(data: data) }
        }

        func finalize() -> VerifiedDigests {
            VerifiedDigests(
                sha256: algorithms.contains(.sha256) ? Self.hex(sha256.finalize()) : nil,
                sha1: algorithms.contains(.sha1) ? Self.hex(sha1.finalize()) : nil,
                md5: algorithms.contains(.md5) ? Self.hex(md5.finalize()) : nil
            )
        }

        private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
            digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Whether a verified empty file differs from its readback in nothing but
    /// its file number, on a drive where that can change on its own. `lifs` is
    /// what iPhone and iPad report for an external exFAT drive.
    static func emptyFileNeedsFreshRead(
        _ row: FileOperationResult, currentIdentity: VerifiedFileIdentity?, mode: VerificationMode, fileSystem: String
    ) -> Bool {
        guard ["exfat", "lifs"].contains(fileSystem), mode != .quick, row.success, row.fileSize == 0,
              let previous = row.verificationResult, previous.isValid, previous.fileSize == 0,
              previous.checksumType == .sha256,
              let before = previous.destinationReadIdentity, let currentIdentity,
              before.inode != currentIdentity.inode,
              before.isSameEmptyFile(as: currentIdentity),
              validHex(previous.sourceChecksum, count: 64),
              previous.destinationChecksum.lowercased() == previous.sourceChecksum.lowercased(),
              previous.sourceDigests?.sha256?.lowercased() == previous.sourceChecksum.lowercased(),
              previous.destinationDigests?.sha256?.lowercased() == previous.sourceChecksum.lowercased(),
              let oldMD5 = previous.destinationDigests?.md5, validHex(oldMD5, count: 32) else { return false }
        return true
    }

    /// A changed inode requires a fresh proof; old readback is never treated as
    /// current evidence. No source or destination writes occur here.
    static func refreshEmptyFile(
        _ row: FileOperationResult,
        currentIdentity: VerifiedFileIdentity?,
        pinnedRoot: PinnedDestinationDirectory,
        relativePath: String,
        mode: VerificationMode,
        destinationIndex: Int = -1,
        hooks: FanOutHooks? = nil,
        publish: (@Sendable (FileOperationResult) async -> Void)? = nil
    ) async throws -> FileOperationResult? {
        try Task.checkCancellation()
        guard emptyFileNeedsFreshRead(row, currentIdentity: currentIdentity, mode: mode,
                                      fileSystem: try pinnedRoot.fileSystemType()),
              let previous = row.verificationResult, let oldMD5 = previous.destinationDigests?.md5 else { return nil }

        let started = Date()
        let destination = try pinnedRoot.openExistingRegularFile(at: relativePath)
        defer { withExtendedLifetime(destination) {} }
        let initial = try destination.snapshot()
        guard verifiedIdentity(from: initial) == currentIdentity else {
            throw FileOperationError.unsafeOperation("Destination changed before its fresh empty-file proof")
        }
        try await hooks?.beforeDestinationRead?(destinationIndex, relativePath)
        try await PauseGate.waitIfCurrentIsPaused()
        try Task.checkCancellation()
        let handle = try destination.readingHandle() // Requires F_NOCACHE.
        defer { closeFileHandle(handle, context: "fresh empty destination") }
        hooks?.destinationDidOpenForRead?(destinationIndex, relativePath)
        var hasher = MultiDigestHasher(algorithms: [.sha256, .md5])
        // One byte proves EOF. A file that grew fails immediately rather than
        // letting an unbounded fallback read a substituted large file.
        let count = try autoreleasepool { () throws -> Int in
            let data = try handle.read(upToCount: 1) ?? Data()
            if !data.isEmpty { hasher.update(data) }
            return data.count
        }
        try Task.checkCancellation()
        let final = try destination.snapshot()
        let freshIdentity = verifiedIdentity(from: final)
        let digests = hasher.finalize()
        guard let sha256 = digests.sha256,
              count == 0, pinnedFileRemainedStable(initial, final),
              destination.nameStillMatchesPinnedFile(final),
              try pinnedRoot.currentRegularFileIdentity(at: relativePath) == freshIdentity,
              pinnedRoot.logicalRootStillMatchesPinnedDirectory(),
              sha256 == previous.sourceChecksum.lowercased(),
              digests.md5 == oldMD5.lowercased() else {
            throw FileOperationError.unsafeOperation("Destination changed during its fresh empty-file proof")
        }
        // The descriptor remains alive through the last named/root lookup.
        // exFAT ASC MHL still rereads this file; its safety policy is unchanged.
        let verification = VerificationResult(sourceChecksum: previous.sourceChecksum,
            destinationChecksum: sha256, matches: true, checksumType: .sha256,
            processingTime: previous.processingTime + Date().timeIntervalSince(started), fileSize: 0,
            sourceDigests: previous.sourceDigests, destinationDigests: digests,
            destinationReadIdentity: freshIdentity)
        let refreshed = FileOperationResult(sourceURL: row.sourceURL, destinationURL: row.destinationURL,
            success: true, error: nil, fileSize: 0, verificationResult: verification,
            processingTime: row.processingTime + Date().timeIntervalSince(started),
            clipIntegrity: row.clipIntegrity, wasReused: row.wasReused,
            failedOutputMarking: row.failedOutputMarking, recopyOutcome: row.recopyOutcome)
        // Retain the original pin and fresh reader through result publication.
        // A callback may suspend or replace a visible name, so the proof is not
        // accepted until every identity/path check is repeated after it returns.
        await publish?(refreshed)
        try Task.checkCancellation()
        let afterPublication = try destination.snapshot()
        guard verifiedIdentity(from: afterPublication) == freshIdentity,
              destination.nameStillMatchesPinnedFile(afterPublication),
              try pinnedRoot.currentRegularFileIdentity(at: relativePath) == freshIdentity,
              pinnedRoot.logicalRootStillMatchesPinnedDirectory() else {
            throw FileOperationError.unsafeOperation("Destination changed while its fresh empty-file result was published")
        }
        return refreshed
    }

    private static func validHex(_ value: String, count: Int) -> Bool {
        value.count == count && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    private static func pinnedDestinationDigests(
        _ destination: PinnedDestinationFile,
        algorithms: [ChecksumAlgorithm],
        destinationIndex: Int,
        relativePath: String,
        hooks: FanOutHooks?,
        onIOBytes: IOByteCallback?
    ) async throws -> PinnedDigestRead {
        var hasher = MultiDigestHasher(algorithms: algorithms)
        let identity = try await readPinnedDestination(
            destination,
            destinationIndex: destinationIndex,
            relativePath: relativePath,
            hooks: hooks,
            onIOBytes: onIOBytes
        ) { hasher.update($0) }
        let digests = hasher.finalize()
        if let ordinal = TransferDiagnostics.verifyOrdinal {
            SharedLogger.verifyEvent(.verifyDigestFinished, run: TransferDiagnostics.runID,
                                     ordinal: ordinal, destinationIndex: destinationIndex,
                                     bytes: identity.size)
        }
        return PinnedDigestRead(digests: digests, identity: identity)
    }

    /// Thorough's independent card pass. SHA-256 and MD5 are accumulated
    /// together from one fresh F_NOCACHE handle, then shared by every
    /// destination verification for this file.
    private static func uncachedSourceDigests(
        _ source: URL,
        algorithms: [ChecksumAlgorithm],
        relativePath: String,
        hooks: FanOutHooks?,
        onIOBytes: IOByteCallback? = nil
    ) async throws -> SourceReadEvidence {
        let handle = try uncachedSourceHandle(for: source)
        hooks?.verificationSourceDidOpen?(relativePath)
        defer { closeFileHandle(handle, context: source.path) }

        var initial = stat()
        guard fstat(handle.fileDescriptor, &initial) == 0 else {
            throw sourceReadError(NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unable to inspect source file"]))
        }
        var hasher = MultiDigestHasher(algorithms: algorithms)
        var bytesRead: Int64 = 0
        while bytesRead < Int64(initial.st_size) {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            let requested = min(4 * 1024 * 1024, Int(Int64(initial.st_size) - bytesRead))
            // Drain each chunk's buffer; see readPinnedDestination.
            let count = try autoreleasepool { () throws -> Int in
                let read = try readSource(handle, upToCount: requested)
                let data = try hooks?.transformVerificationSourceRead?(relativePath, read) ?? read
                guard data.count == read.count else {
                    recordSourceStabilityFailure(.thoroughReadLengthMismatch,
                                                 initial: verifiedIdentity(from: initial),
                                                 currentSourceIdentityPresent: false)
                    throw sourceChangedError()
                }
                if !data.isEmpty { hasher.update(data) }
                return data.count
            }
            guard count > 0 else {
                recordSourceStabilityFailure(.thoroughReadShort,
                                             initial: verifiedIdentity(from: initial),
                                             currentSourceIdentityPresent: false)
                throw sourceChangedError()
            }
            hooks?.verificationSourceDidRead?(relativePath, count)
            onIOBytes?(-1, relativePath, .sourceVerifying, count, 0, ProcessInfo.processInfo.systemUptime)
            bytesRead += Int64(count)
        }
        let trailingData = try readSource(handle, upToCount: 1)
        var final = stat()
        guard trailingData.isEmpty else {
            recordSourceStabilityFailure(.thoroughFinalTrailingData,
                                         initial: verifiedIdentity(from: initial),
                                         currentSourceIdentityPresent: false)
            throw sourceChangedError()
        }
        guard bytesRead == Int64(initial.st_size) else {
            recordSourceStabilityFailure(.thoroughFinalCoverage,
                                         initial: verifiedIdentity(from: initial),
                                         currentSourceIdentityPresent: false)
            throw sourceChangedError()
        }
        guard fstat(handle.fileDescriptor, &final) == 0 else {
            let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            recordSourceStabilityFailure(.thoroughFinalDescriptorLookup,
                                         initial: verifiedIdentity(from: initial),
                                         currentSourceIdentityPresent: false, lookupError: failure)
            throw sourceLookupFailure(sourceChangedError())
        }
        guard pinnedFileRemainedStable(initial, final) else {
            recordSourceStabilityFailure(.thoroughDescriptorChanged,
                                         initial: verifiedIdentity(from: initial),
                                         current: verifiedIdentity(from: final))
            throw sourceChangedError()
        }
        return SourceReadEvidence(
            digests: hasher.finalize(),
            identity: verifiedIdentity(from: final)
        )
    }

    /// How often a pipelined verify records how far it has read.
    private static let verifyReadBreadcrumbInterval: Int64 = 8 * 1024 * 1024 * 1024

    private static func readPinnedDestination(
        _ destination: PinnedDestinationFile,
        destinationIndex: Int,
        relativePath: String,
        hooks: FanOutHooks?,
        onIOBytes: IOByteCallback?,
        consume: (Data) -> Void
    ) async throws -> VerifiedFileIdentity {
        let initial = try destination.snapshot()
        try await hooks?.beforeDestinationRead?(destinationIndex, relativePath)
        let handle = try destination.readingHandle()
        hooks?.destinationDidOpenForRead?(destinationIndex, relativePath)
        defer { closeFileHandle(handle, context: "pinned destination") }
        let ordinal = TransferDiagnostics.verifyOrdinal
        if ordinal != nil {
            SharedLogger.verifyEvent(.verifyOpenedDestination, run: TransferDiagnostics.runID,
                                     ordinal: ordinal, destinationIndex: destinationIndex, bytes: 0)
        }
        var bytesRead: Int64 = 0
        var nextBreadcrumb = verifyReadBreadcrumbInterval
        while true {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            // Bound temporary Foundation allocations to this chunk, even when
            // the pause gate returns without suspending the task.
            let (count, readSeconds, readEnded) = try autoreleasepool { () throws -> (Int, TimeInterval, TimeInterval) in
                let readStarted = ProcessInfo.processInfo.systemUptime
                let data = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
                let readEnded = ProcessInfo.processInfo.systemUptime
                if !data.isEmpty { consume(data) }
                return (data.count, readEnded - readStarted, readEnded)
            }
            if count == 0 { break }
            hooks?.destinationDidRead?(destinationIndex, relativePath, count)
            onIOBytes?(destinationIndex, relativePath, .readingBack, count, readSeconds, readEnded)
            bytesRead += Int64(count)
            if ordinal != nil, bytesRead >= nextBreadcrumb {
                nextBreadcrumb += verifyReadBreadcrumbInterval
                SharedLogger.verifyEvent(.verifyRead, run: TransferDiagnostics.runID,
                                         ordinal: ordinal, destinationIndex: destinationIndex, bytes: bytesRead)
            }
        }
        let final = try destination.snapshot()
        guard bytesRead == Int64(initial.st_size), pinnedFileRemainedStable(initial, final),
              destination.nameStillMatchesPinnedFile(final) else {
            throw NSError(
                domain: "DestinationWriter",
                code: -11,
                userInfo: [NSLocalizedDescriptionKey: "Pinned destination file changed while reading"]
            )
        }
        return verifiedIdentity(from: final)
    }

    private static func byteComparison(
        source: URL,
        pinnedDestination: PinnedDestinationFile,
        firstCardRead: SourceReadEvidence? = nil,
        destinationIndex: Int = -1,
        relativePath: String = "",
        hooks: FanOutHooks? = nil,
        onIOBytes: IOByteCallback? = nil
    ) async throws -> Bool {
        let sourceAttributes: [FileAttributeKey: Any]
        do {
            sourceAttributes = try FileManager.default.attributesOfItem(atPath: source.path)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw sourceReadError(error)
        }
        let sourceSize = (sourceAttributes[.size] as? NSNumber)?.int64Value ?? -1
        let sourceIdentity = fileIdentity(from: sourceAttributes)
        let sourceModificationDate = sourceAttributes[.modificationDate] as? Date
        let destinationInitial = try pinnedDestination.snapshot()
        guard sourceSize == Int64(destinationInitial.st_size) else { return false }

        let sourceHandle = try uncachedSourceHandle(for: source)
        try await hooks?.beforeDestinationRead?(destinationIndex, relativePath)
        let destinationHandle = try pinnedDestination.readingHandle()
        hooks?.verificationSourceDidOpen?(relativePath)
        hooks?.destinationDidOpenForRead?(destinationIndex, relativePath)
        defer {
            closeFileHandle(sourceHandle, context: source.path)
            closeFileHandle(destinationHandle, context: "pinned destination")
        }

        // A difference alone cannot say which side misread. Digest what the
        // card gives here, and hold it to what it gave the copy.
        let expected = firstCardRead?.cardSHA256
        let cardRead = Mutex(MultiDigestHasher(algorithms: expected == nil ? [] : [.sha256]))
        func cardAgrees() -> Bool { expected == nil || cardRead.withLock { $0.finalize().sha256 } == expected }

        var bytesRead: Int64 = 0
        while bytesRead < sourceSize {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            // Drain each chunk's buffers; see readPinnedDestination.
            let (sourceCount, destinationCount, same, readSeconds, readEnded) = try autoreleasepool { () throws -> (Int, Int, Bool, TimeInterval, TimeInterval) in
                let sourceRead = try readSource(sourceHandle, upToCount: 4 * 1024 * 1024)
                let sourceData = try hooks?.transformVerificationSourceRead?(relativePath, sourceRead) ?? sourceRead
                guard sourceData.count == sourceRead.count else {
                    recordSourceStabilityFailure(.comparisonReadLengthMismatch,
                                                 sourceIdentityPresent: true,
                                                 currentSourceIdentityPresent: false)
                    throw sourceChangedError()
                }
                cardRead.withLock { $0.update(sourceData) }
                let readStarted = ProcessInfo.processInfo.systemUptime
                let destinationData = try destinationHandle.read(upToCount: 4 * 1024 * 1024) ?? Data()
                let readEnded = ProcessInfo.processInfo.systemUptime
                return (sourceData.count, destinationData.count, sourceData == destinationData,
                        readEnded - readStarted, readEnded)
            }
            guard sourceCount > 0, destinationCount > 0 else {
                if sourceCount <= 0 {
                    recordSourceStabilityFailure(.comparisonReadShort,
                                                 sourceIdentityPresent: true,
                                                 currentSourceIdentityPresent: false)
                    throw sourceInstabilityError(NSError(domain: "DestinationWriter", code: -11,
                        userInfo: [NSLocalizedDescriptionKey: "File changed while comparing bytes"]))
                }
                throw NSError(domain: "DestinationWriter", code: -11, userInfo: [NSLocalizedDescriptionKey: "File changed while comparing bytes"])
            }
            hooks?.verificationSourceDidRead?(relativePath, sourceCount)
            hooks?.destinationDidRead?(destinationIndex, relativePath, destinationCount)
            onIOBytes?(destinationIndex, relativePath, .readingBack, destinationCount, readSeconds, readEnded)
            onIOBytes?(destinationIndex, relativePath, .sourceVerifying, sourceCount, 0, readEnded)
            bytesRead += Int64(sourceCount)
            guard !same else { continue }
            // Finish the card's side. A stop keeps the difference already seen.
            while expected != nil, bytesRead < sourceSize {
                guard !Task.isCancelled, (try? await PauseGate.waitIfCurrentIsPaused()) != nil else { return false }
                let count = try autoreleasepool { () throws -> Int in
                    let read = try readSource(sourceHandle, upToCount: 4 * 1024 * 1024)
                    let data = try hooks?.transformVerificationSourceRead?(relativePath, read) ?? read
                    cardRead.withLock { $0.update(data) }
                    return data.count
                }
                guard count > 0 else { throw sourceChangedError() }
                hooks?.verificationSourceDidRead?(relativePath, count)
                onIOBytes?(destinationIndex, relativePath, .sourceVerifying, count, 0, ProcessInfo.processInfo.systemUptime)
                bytesRead += Int64(count)
            }
            guard cardAgrees() else { throw sourceChangedError() }
            return false
        }
        guard cardAgrees() else { throw sourceChangedError() }

        let sourceTrailingData = try readSource(sourceHandle, upToCount: 1)
        let destinationTrailingData = try destinationHandle.read(upToCount: 1) ?? Data()
        let destinationFinal = try pinnedDestination.snapshot()
        guard sourceTrailingData.isEmpty else {
            recordSourceStabilityFailure(.comparisonSourceTrailingData,
                                         sourceIdentityPresent: true,
                                         currentSourceIdentityPresent: false)
            throw sourceInstabilityError(NSError(domain: "DestinationWriter", code: -11,
                userInfo: [NSLocalizedDescriptionKey: "File changed while comparing bytes"]))
        }
        guard destinationTrailingData.isEmpty else {
            throw NSError(domain: "DestinationWriter", code: -11, userInfo: [NSLocalizedDescriptionKey: "File changed while comparing bytes"])
        }
        let sourceFinalAttributes: [FileAttributeKey: Any]
        do {
            sourceFinalAttributes = try FileManager.default.attributesOfItem(atPath: source.path)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            recordSourceStabilityFailure(.comparisonSourceChanged,
                                         sourceIdentityPresent: true,
                                         currentSourceIdentityPresent: false,
                                         lookupError: error)
            throw sourceLookupFailure(sourceInstabilityError(error))
        }
        guard sourceRemainedStable(
            initialSize: sourceSize,
            initialModificationDate: sourceModificationDate,
            initialIdentity: sourceIdentity,
            finalAttributes: sourceFinalAttributes
        ) else {
            recordSourceStabilityFailure(.comparisonSourceChanged,
                                         changedFields: sourceAttributeChangedFields(
                                            initialSize: sourceSize,
                                            initialModificationDate: sourceModificationDate,
                                            initialIdentity: sourceIdentity,
                                            finalAttributes: sourceFinalAttributes),
                                         sourceIdentityPresent: true,
                                         currentSourceIdentityPresent: true)
            throw sourceInstabilityError(NSError(domain: "DestinationWriter", code: -11,
                userInfo: [NSLocalizedDescriptionKey: "File changed while comparing bytes"]))
        }
        guard pinnedFileRemainedStable(destinationInitial, destinationFinal) else {
            throw NSError(domain: "DestinationWriter", code: -11, userInfo: [NSLocalizedDescriptionKey: "File changed while comparing bytes"])
        }
        return true
    }

    private static func sourceFileSize(_ source: URL) throws -> Int64 {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
            return (attributes[.size] as? NSNumber)?.int64Value ?? 0
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw sourceReadError(error)
        }
    }

    private static func sourceIdentity(
        at source: URL, stage: SharedLogger.SourceStabilityStage
    ) throws -> VerifiedFileIdentity {
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            recordSourceStabilityFailure(stage, sourceIdentityPresent: true,
                                         currentSourceIdentityPresent: false, lookupError: failure)
            throw sourceLookupFailure(sourceChangedError())
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            recordSourceStabilityFailure(stage, sourceIdentityPresent: true,
                                         currentSourceIdentityPresent: true)
            throw sourceChangedError()
        }
        return verifiedIdentity(from: info)
    }

    private static func verifiedIdentity(from info: stat) -> VerifiedFileIdentity {
        VerifiedFileIdentity(
            device: UInt64(bitPattern: Int64(info.st_dev)),
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            changeSeconds: Int64(info.st_ctimespec.tv_sec),
            changeNanoseconds: Int64(info.st_ctimespec.tv_nsec)
        )
    }

    private static func pinnedFileRemainedStable(_ initial: stat, _ final: stat) -> Bool {
        initial.st_dev == final.st_dev
            && initial.st_ino == final.st_ino
            && initial.st_size == final.st_size
            && initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec
            && initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec
            && initial.st_ctimespec.tv_sec == final.st_ctimespec.tv_sec
            && initial.st_ctimespec.tv_nsec == final.st_ctimespec.tv_nsec
    }
    #endif

    fileprivate static func existingDestinationConflictError(_ reason: String, failureReason: ResultFailureReason? = nil) -> NSError {
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: reason]
        if let failureReason { userInfo[ResultFailureReason.userInfoKey] = failureReason.rawValue }
        return NSError(
            domain: "DestinationWriter",
            code: NSFileWriteFileExistsError,
            userInfo: userInfo
        )
    }



    private static func fileIdentity(from attributes: [FileAttributeKey: Any]) -> (volume: UInt64?, file: UInt64?) {
        let volume = (attributes[.systemNumber] as? NSNumber)?.uint64Value
        let file = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        return (volume, file)
    }

    private static func sourceRemainedStable(
        initialSize: Int64,
        initialModificationDate: Date?,
        initialIdentity: (volume: UInt64?, file: UInt64?),
        finalAttributes: [FileAttributeKey: Any]
    ) -> Bool {
        let finalSize = (finalAttributes[.size] as? NSNumber)?.int64Value ?? -1
        guard finalSize == initialSize else { return false }

        let finalIdentity = fileIdentity(from: finalAttributes)
        if let initialVolume = initialIdentity.volume, let finalVolume = finalIdentity.volume, initialVolume != finalVolume {
            return false
        }
        if let initialFile = initialIdentity.file, let finalFile = finalIdentity.file, initialFile != finalFile {
            return false
        }

        let finalModificationDate = finalAttributes[.modificationDate] as? Date
        return initialModificationDate == finalModificationDate
    }
}

#if canImport(Darwin)
public extension DestinationWriter {
    private static func logMemoryUsage(context: String) {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<Int32>.size)
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return }
        let usedMB = Double(info.resident_size) / 1_048_576.0
        let formatted = String(format: "%.2f", usedMB)
        SharedLogger.debug("Memory [\(context)]: \(formatted) MB resident", category: .transfer)
    }
}
#else
public extension DestinationWriter {
    private static func logMemoryUsage(context: String) {}
}
#endif

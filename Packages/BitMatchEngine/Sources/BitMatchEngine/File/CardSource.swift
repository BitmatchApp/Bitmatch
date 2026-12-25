// CardSource.swift - The fail-closed list of files on a card.
import Foundation
import CryptoKit
import Synchronization
#if canImport(Darwin)
import Darwin
#endif

/// Lightweight entry for cached file enumeration (Perf 1)
public struct FileEntry: Sendable {
    public let url: URL
    public let relativePath: String
    public let size: Int64
    public let modificationDate: Date?
    // From the directory walk itself. Never rebaseline a file after it verified.
    var identity: VerifiedFileIdentity?
    /// Set for a CODEX HDE clip: it announces no bytes, has no size until it
    /// has been read, and must be read only once. This is the room to plan for.
    var plannedStreamSize: Int64?
    var plannedSize: Int64 { max(0, plannedStreamSize ?? size) }

    public init(url: URL, relativePath: String, size: Int64, modificationDate: Date? = nil) {
        self.url = url
        self.relativePath = relativePath
        self.size = size
        self.modificationDate = modificationDate
    }
}

public enum SourceFingerprint: Sendable {
    /// SHA-256 of a canonical, order-independent manifest listing. Length
    /// prefixes keep file names containing separators unambiguous. Finder
    /// metadata is excluded so mounting a card on macOS cannot change its
    /// identity by adding AppleDouble, `.DS_Store`, or volume metadata.
    /// Entries BitMatch does not copy are part of the card's identity: a card
    /// that gained a link since it was verified is not the card that was
    /// verified. A card without any keeps the fingerprint it always had.
    public static func make<S: Sequence>(_ entries: S, unsupported: [CardSource.UnsupportedEntry] = []) -> String where S.Element == FileEntry {
        let sorted = entries.filter { !isMacMetadata($0.relativePath) }.sorted {
            if $0.relativePath != $1.relativePath { return $0.relativePath < $1.relativePath }
            if $0.size != $1.size { return $0.size < $1.size }
            return dateBits($0.modificationDate) < dateBits($1.modificationDate)
        }
        var canonical = ""
        canonical.reserveCapacity(sorted.count * 80)
        for entry in sorted {
            let pathBytes = entry.relativePath.lengthOfBytes(using: .utf8)
            canonical += "\(pathBytes):\(entry.relativePath)\u{0}\(entry.plannedSize)\u{0}\(dateBits(entry.modificationDate))\n"
        }
        if !unsupported.isEmpty {
            canonical += "\u{0}unsupported\n"
            for entry in unsupported.sorted(by: { $0.relativePath < $1.relativePath }) {
                canonical += "\(entry.relativePath.lengthOfBytes(using: .utf8)):\(entry.relativePath)\u{0}\(entry.kind.rawValue)\n"
            }
        }
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func dateBits(_ date: Date?) -> UInt64 {
        date?.timeIntervalSince1970.bitPattern ?? UInt64.max
    }

    private static func isMacMetadata(_ relativePath: String) -> Bool {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = components.first, let last = components.last else { return false }
        if last == ".DS_Store" || last.hasPrefix("._") { return true }
        // The walker skips these only when they are root directories. A
        // regular root file with the same name is user data and affects the
        // source identity; directory descendants are macOS volume metadata.
        return components.count > 1
            && CardSource.skippedVolumeMetadataDirectories.contains(String(first))
    }
}

public struct CloudSourceFilesError: LocalizedError, Equatable, Sendable {
    public let count: Int
    public let firstFileName: String

    public var errorDescription: String? {
        let files = count == 1 ? "1 file" : "\(count) files"
        return "\(files) on this source are stored in the cloud, not on this disk. Download them first. First file: \(firstFileName)."
    }
}

public struct CloudManagedSourceError: LocalizedError, Equatable, Sendable {
    public init() {}

    public var errorDescription: String? {
        "This source is in a cloud-managed location. Choose a source on a local disk."
    }
}

/// Computes paths relative to a base folder. FileManager's enumerator may report
/// URLs through a different alias than the caller supplied (macOS resolves /var to
/// /private/var, and Foundation strips /private again when resolving), so both forms
/// are compared. It never guesses: an item that cannot be placed below the base
/// throws, because flattening it to a bare filename would misplace or overwrite data.
public struct RelativePathResolver: Sendable {
    public let base: URL
    private let basePaths: [String]

    public init(base: URL) {
        self.base = base
        var paths = [base.path, base.resolvingSymlinksKeepingCase().path, base.standardizedFileURL.path]
        paths = paths.map { $0.hasSuffix("/") && $0.count > 1 ? String($0.dropLast()) : $0 }
        var unique: [String] = []
        for path in paths where !unique.contains(path) { unique.append(path) }
        basePaths = unique
    }

    public func resolve(_ item: URL) throws -> String {
        for candidate in [item.path, item.resolvingSymlinksKeepingCase().path] {
            for basePath in basePaths {
                if let relative = PathContainment.relativePath(candidate, under: basePath) { return relative }
            }
        }
        throw NSError(
            domain: "CardSource",
            code: NSFileReadUnknownError,
            userInfo: [NSLocalizedDescriptionKey: "Could not determine the path of \(item.lastPathComponent) relative to \(base.lastPathComponent)"]
        )
    }
}

public enum CardSource: Sendable {
    private static let dataLessFlag: UInt32 = 0x40000000

    /// Metadata-only cloud placeholders must never reach a source read.
    /// `lstat` does not follow the final path component.
    public static func isDatalessFile(_ url: URL) -> Bool {
#if canImport(Darwin)
        var info = stat()
        if lstat(url.path, &info) == 0,
           (UInt32(info.st_flags) & dataLessFlag) != 0 {
            return true
        }
#endif
        guard let values = try? url.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
        ]) else {
            return false
        }
        if let status = values.ubiquitousItemDownloadingStatus {
            return status != .current
        }
        return values.isUbiquitousItem == true
    }

    /// A source entry BitMatch does not copy. It is recorded so the run can
    /// say so, and never opened or followed: a FIFO would block, a device
    /// would be read, a link would reach outside the card.
    public enum UnsupportedEntryKind: String, Equatable, Sendable, CaseIterable {
        case symbolicLink
        case namedPipe
        case socket
        case characterDevice
        case blockDevice
        case whiteout
        /// A second stream of bytes that belongs to a regular file. The file
        /// itself is copied; this part is not.
        case resourceFork
        case other

        public var noun: String {
            switch self {
            case .symbolicLink: "symbolic link"
            case .namedPipe: "named pipe"
            case .socket: "socket"
            case .characterDevice: "character device"
            case .blockDevice: "block device"
            case .whiteout: "whiteout"
            case .resourceFork: "resource fork"
            case .other: "item of an unknown kind"
            }
        }

        public var plural: String {
            switch self {
            case .other: "items of an unknown kind"
            default: noun + "s"
            }
        }
    }

    enum TreeEntryKind: Equatable, Sendable {
        case regularFile
        case directory
        case unsupported(UnsupportedEntryKind)
    }

    public struct UnsupportedEntry: Hashable, Sendable {
        public let url: URL
        public let relativePath: String
        public let kind: UnsupportedEntryKind
    }

    /// Everything a walk found: the regular files to copy and the entries
    /// that cannot be. A consumer that drops the second list must say so.
    public struct SourceEnumeration: Sendable {
        public let files: [FileEntry]
        public let unsupported: [UnsupportedEntry]
    }

    struct TreeEntry: Sendable {
        let url: URL
        let relativePath: String
        let kind: TreeEntryKind
        let size: Int64
        let modificationDate: Date?
        var identity: VerifiedFileIdentity? = nil
    }
    /// macOS volume metadata directories written to the root of removable media. They are
    /// not user data and are frequently unreadable without Full Disk Access, so descending
    /// into them would abort the whole transfer with a permission error. Only direct
    /// children of the source root are skipped; a user folder that happens to share one
    /// of these names deeper in the tree is real data and is kept.
    public static let skippedVolumeMetadataDirectories: Set<String> = [
        ".Spotlight-V100",
        ".fseventsd",
        ".Trashes",
        ".TemporaryItems",
        ".DocumentRevisions-V100",
    ]

    /// A metadata name is skipped only when the root item is actually a
    /// directory. A user file with the same name remains part of the
    /// manifest, and a symlink is never treated as metadata.
    public static func isRootVolumeMetadataDirectory(_ url: URL) -> Bool {
        guard skippedVolumeMetadataDirectories.contains(url.lastPathComponent) else {
            return false
        }
#if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
#else
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }
        return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
#endif
    }

    /// An authoritative empty-source check for queue admission. It uses the
    /// same walker, symlink rules, and root-metadata rules as the manifest,
    /// and likewise refuses cloud-managed roots and dataless placeholders
    /// instead of admitting them as an empty or readable source.
    public static func containsRegularFile(base: URL) throws -> Bool {
        try !enumerateRegularFiles(base: base).isEmpty
    }

    /// Perf 1: Enumerate regular files once and cache the list.
    /// Pass result to both copy and verify phases to eliminate triple filesystem walk.
    /// ~20 bytes per entry overhead for 100K files ≈ 20MB - acceptable.
    ///
    /// The POSIX descriptor walker below is the single enumeration path, so
    /// `._` AppleDouble sidecars are included. Every regular file the walker
    /// reports is checked with `isDataless` before any content is read, and a
    /// cloud-managed root is refused before enumeration starts.
    public static func enumerateRegularFiles(
        base: URL,
        checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() },
        isDataless: @Sendable (URL) -> Bool = CardSource.isDatalessFile
    ) throws -> [FileEntry] {
        try enumerateSource(base: base, checkCancellation: checkCancellation, isDataless: isDataless).files
    }

    /// The regular files plus every entry the card holds that BitMatch does
    /// not copy. The transfer records a failed row for each of the latter;
    /// a walk that only lists regular files could certify a card as fully
    /// backed up while a link or pipe on it was never mentioned.
    public static func enumerateSource(
        base: URL,
        checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() },
        isDataless: @Sendable (URL) -> Bool = CardSource.isDatalessFile,
        mount: (@Sendable (URL) -> (type: String, path: String)?)? = nil
    ) throws -> SourceEnumeration {
        try enumerateSource(base: base, copiesHDE: nil, checkCancellation: checkCancellation, isDataless: isDataless, mount: mount)
    }

    static func enumerateSource(
        base: URL,
        copiesHDE: HDECopying?,
        checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() },
        isDataless: @Sendable (URL) -> Bool = CardSource.isDatalessFile,
        mount: (@Sendable (URL) -> (type: String, path: String)?)? = nil
    ) throws -> SourceEnumeration {
        try checkCancellation()
        if BackupTargetPolicy.isCloudManagedPath(base.standardizedFileURL.path) {
            throw CloudManagedSourceError()
        }
        let tree = try enumerateTree(base: base, checkCancellation: checkCancellation)
        var entries: [FileEntry] = []
        var unsupported: [UnsupportedEntry] = []
        var datalessPaths: [String] = []
        for entry in tree {
            try checkCancellation()
            if case .unsupported(let kind) = entry.kind {
                unsupported.append(UnsupportedEntry(url: entry.url, relativePath: entry.relativePath, kind: kind))
                continue
            }
            guard entry.kind == .regularFile else { continue }
            if isDataless(entry.url) {
                datalessPaths.append(entry.relativePath)
                continue
            }
            var file = FileEntry(url: entry.url, relativePath: entry.relativePath,
                                 size: entry.size, modificationDate: entry.modificationDate)
            file.identity = entry.identity
            entries.append(file)
        }
        if let first = datalessPaths.min() {
            throw CloudSourceFilesError(
                count: datalessPaths.count,
                firstFileName: first
            )
        }
        let volume = mount.map { $0(base).map { HDEVolume.Mount(type: $0.type, path: $0.path) } }
            ?? HDEVolume.mount(of: base)
        // FAT and exFAT keep a fork in a "._" file, which the walk lists itself.
        if let type = volume?.type.lowercased(), type == "apfs" || type == "hfs" {
            for file in entries {
                try checkCancellation()
                guard try hasResourceFork(file.url) else { continue }
                // Its own name, so it never stands for the file, which is copied.
                let name = file.relativePath + " (resource fork)"
                unsupported.append(UnsupportedEntry(url: URL(fileURLWithPath: file.url.path + " (resource fork)"),
                                                    relativePath: name, kind: .resourceFork))
            }
        }
        if HDEVolume.matches(entries, mount: volume) {
            guard let copiesHDE, let root = copiesHDE.volumeRoot ?? volume.map({ URL(fileURLWithPath: $0.path) }) else { throw HDEVolumeError() }
            entries = try HDEVolume.prepared(entries, volumeRoot: root)
        }
        try checkCancellation()
        return SourceEnumeration(files: entries, unsupported: unsupported)
    }

    /// Whether a file has a resource fork that holds something. Finder tags,
    /// comments and flags are other attributes and never count. Nor do an
    /// empty fork, or the "Icon\r" file that only draws a folder's icon.
    /// `readSize` is a test hook: the fork's size, or -1 with `errno` set.
    static func hasResourceFork(_ file: URL, readSize: ((String) -> Int)? = nil) throws -> Bool {
#if canImport(Darwin)
        guard file.lastPathComponent != "Icon\r" else { return false }
        let name = "com.apple.ResourceFork"
        let size = readSize?(file.path) ?? getxattr(file.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else {
            let code = errno
            // No fork, or a file the copy itself will report.
            if [ENOATTR, ENOTSUP, EPERM, EACCES, ENOENT].contains(code) { return false }
            // One unreadable fork must not refuse the whole card: it is listed
            // as not copied. A card that went away is still an error.
            var info = stat()
            if lstat(file.path, &info) == 0 { return true }
            throw posixError("Could not inspect \(file.lastPathComponent)", code: code)
        }
        guard size > 0 else { return false }
        var header = [UInt8](repeating: 0, count: 16)
        guard getxattr(file.path, name, &header, header.count, 0, XATTR_NOFOLLOW) == header.count else { return true }
        return !isEmptyResourceFork(header: header, size: size)
#else
        return false
#endif
    }

    /// Some apps leave a fork with a header and an index but no resources:
    /// its data length, bytes 8 to 11, is zero. `header` is its first 16 bytes.
    static func isEmptyResourceFork(header: [UInt8], size: Int) -> Bool {
        func number(_ offset: Int) -> Int { header[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) } }
        let mapLength = number(12)
        return number(8) == 0 && mapLength >= 28 && number(4) + mapLength <= size
    }

    /// Enumerates through directory descriptors because Foundation hides every
    /// `._` name on Apple filesystems. Symlinks are never followed.
    static func enumerateTree(base: URL, checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() },
                              includeVolumeMetadataDirectories: Bool = false) throws -> [TreeEntry] {
        try checkCancellation()
        if BackupTargetPolicy.isCloudManagedPath(base.standardizedFileURL.path) {
            throw CloudManagedSourceError()
        }
#if canImport(Darwin)
        let root = base.standardizedFileURL.resolvingSymlinksKeepingCase()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let rootFD = root.path.withCString { Darwin.open($0, flags) }
        guard rootFD >= 0 else {
            let openError = errno
            if openError == ENOENT { throw BitMatchError.fileNotFound(base) }
            throw posixError("Could not open source folder \(base.lastPathComponent)", code: openError)
        }
        defer { _ = Darwin.close(rootFD) }
        var rootInfo = stat()
        let rootStatus = fstat(rootFD, &rootInfo)
        let rootError = errno
        guard rootStatus == 0, (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            if rootStatus != 0 {
                throw posixError("Could not inspect source folder \(base.lastPathComponent)", code: rootError)
            }
            throw BitMatchError.fileNotFound(base)
        }

        return try enumerateTree(directoryFD: rootFD, root: root, checkCancellation: checkCancellation,
                                 includeVolumeMetadataDirectories: includeVolumeMetadataDirectories)
#else
        return try foundationTree(base: base, checkCancellation: checkCancellation)
#endif
    }

#if canImport(Darwin)
    /// The internal hook lets tests change a root entry between readdir and
    /// fstatat without timing a filesystem race. Production callers omit it.
    static func enumerateTree(
        directoryFD: Int32,
        root: URL,
        checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() },
        onRootEntryRead: ((String) throws -> Void)? = nil,
        includeVolumeMetadataDirectories: Bool = false
    ) throws -> [TreeEntry] {
        var entries: [TreeEntry] = []
        try walk(
            directoryFD: directoryFD,
            root: root,
            relativeDirectory: "",
            depth: 0,
            onRootEntryRead: onRootEntryRead,
            checkCancellation: checkCancellation,
            includeVolumeMetadataDirectories: includeVolumeMetadataDirectories,
            entries: &entries
        )
        try checkCancellation()
        return entries.sorted { $0.relativePath < $1.relativePath }
    }

    private static func walk(
        directoryFD: Int32,
        root: URL,
        relativeDirectory: String,
        depth: Int,
        onRootEntryRead: ((String) throws -> Void)?,
        checkCancellation: @Sendable () throws -> Void,
        includeVolumeMetadataDirectories: Bool,
        entries: inout [TreeEntry]
    ) throws {
        let scanFD = Darwin.dup(directoryFD)
        let duplicateError = errno
        guard scanFD >= 0 else {
            throw posixError("Could not read source folder", code: duplicateError)
        }
        guard let directory = fdopendir(scanFD) else {
            let openError = errno
            if scanFD >= 0 { _ = Darwin.close(scanFD) }
            throw posixError("Could not read source folder", code: openError)
        }
        defer { _ = closedir(directory) }

        while true {
            try checkCancellation()
            errno = 0
            let rawEntry = readdir(directory)
            let readError = errno
            guard let rawEntry else {
                if readError != 0 {
                    throw posixError("Could not finish reading source folder", code: readError)
                }
                break
            }
            var directoryEntry = rawEntry.pointee
            let name: String? = withUnsafeBytes(of: &directoryEntry.d_name) { rawName in
                let bytes = rawName.bindMemory(to: UInt8.self)
                guard let terminator = bytes.firstIndex(of: 0) else { return nil }
                return String(bytes: bytes[..<terminator], encoding: .utf8)
            }
            guard let name else {
                throw NSError(
                    domain: "CardSource",
                    code: NSFileReadUnknownError,
                    userInfo: [NSLocalizedDescriptionKey: "The source contains a filename that is not valid UTF-8"]
                )
            }
            if name == "." || name == ".." { continue }
            if depth == 0 { try onRootEntryRead?(name) }

            var info = stat()
            let status = name.withCString { fstatat(directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW) }
            let inspectError = errno
            guard status == 0 else {
                // macOS may remove a root volume-metadata directory while we
                // enumerate it. Ordinary source items remain fail-closed.
                if depth == 0,
                   inspectError == ENOENT,
                   directoryEntry.d_type == DT_DIR,
                   skippedVolumeMetadataDirectories.contains(name) {
                    continue
                }
                throw posixError("Could not inspect source item \(name)", code: inspectError)
            }
            let relativePath = relativeDirectory.isEmpty ? name : relativeDirectory + "/" + name
            let itemURL = root.appendingPathComponent(relativePath)
            let type = info.st_mode & S_IFMT
            if type == S_IFDIR {
                if depth == 0 && !includeVolumeMetadataDirectories && skippedVolumeMetadataDirectories.contains(name) { continue }
                entries.append(TreeEntry(
                    url: itemURL,
                    relativePath: relativePath,
                    kind: .directory,
                    size: 0,
                    modificationDate: modificationDate(info)
                ))
                let childFD = name.withCString {
                    openat(directoryFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                let childError = errno
                guard childFD >= 0 else {
                    throw posixError("Could not open source folder \(name)", code: childError)
                }
                do {
                    try walk(
                        directoryFD: childFD,
                        root: root,
                        relativeDirectory: relativePath,
                        depth: depth + 1,
                        onRootEntryRead: onRootEntryRead,
                        checkCancellation: checkCancellation,
                        includeVolumeMetadataDirectories: includeVolumeMetadataDirectories,
                        entries: &entries
                    )
                    _ = Darwin.close(childFD)
                } catch {
                    _ = Darwin.close(childFD)
                    throw error
                }
            } else if type == S_IFREG {
                entries.append(TreeEntry(
                    url: itemURL,
                    relativePath: relativePath,
                    kind: .regularFile,
                    size: Int64(info.st_size),
                    modificationDate: modificationDate(info),
                    identity: VerifiedFileIdentity(info)
                ))
            } else {
                // Every other kind is recorded, never opened or followed.
                entries.append(TreeEntry(
                    url: itemURL,
                    relativePath: relativePath,
                    kind: .unsupported(unsupportedKind(type)),
                    size: 0,
                    modificationDate: modificationDate(info)
                ))
            }
        }
    }

    private static func unsupportedKind(_ type: mode_t) -> UnsupportedEntryKind {
        switch type {
        case S_IFLNK: .symbolicLink
        case S_IFIFO: .namedPipe
        case S_IFSOCK: .socket
        case S_IFCHR: .characterDevice
        case S_IFBLK: .blockDevice
        case S_IFWHT: .whiteout
        default: .other
        }
    }

    private static func modificationDate(_ info: stat) -> Date {
        Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }

    private static func posixError(_ message: String, code: Int32) -> NSError {
        return NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: message + ": " + String(cString: strerror(code))]
        )
    }
#else
    private static func foundationTree(base: URL, checkCancellation: @Sendable () throws -> Void) throws -> [TreeEntry] {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey,
        ]
        let traversalError = Mutex<(any Error)?>(nil)
        guard let enumerator = FileManager.default.enumerator(
            at: base,
            includingPropertiesForKeys: Array(keys),
            errorHandler: { _, error in
                traversalError.withLock { $0 = error }
                return false
            }
        ) else {
            throw BitMatchError.fileAccessDenied(base)
        }
        let resolver = RelativePathResolver(base: base)
        var entries: [TreeEntry] = []
        while let item = enumerator.nextObject() as? URL {
            try checkCancellation()
            if enumerator.level == 1, isRootVolumeMetadataDirectory(item) {
                enumerator.skipDescendants()
                continue
            }
            let values = try item.resourceValues(forKeys: keys)
            let kind: TreeEntryKind
            if values.isSymbolicLink == true { kind = .unsupported(.symbolicLink) }
            else if values.isRegularFile == true { kind = .regularFile }
            else if values.isDirectory == true { kind = .directory }
            else { kind = .unsupported(.other) }
            entries.append(TreeEntry(
                url: item,
                relativePath: try resolver.resolve(item),
                kind: kind,
                size: Int64(values.fileSize ?? 0),
                modificationDate: values.contentModificationDate
            ))
        }
        if let traversalError = traversalError.withLock({ $0 }) { throw traversalError }
        try checkCancellation()
        return entries
    }
#endif
}

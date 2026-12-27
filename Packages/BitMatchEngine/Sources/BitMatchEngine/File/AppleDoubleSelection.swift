import Foundation
import Darwin

/// An explicit, reviewed transfer selection. A filename alone never authorizes
/// exclusion: it must describe a bounded AppleDouble v2 container and have a
/// regular-file or directory companion. All other source data is preserved.
public enum AppleDoubleSelection {
    // RFC 1740 appendices A–C describe these metadata entries. Fixed-size
    // records must not be truncated. Finder info may also carry macOS attrs.
    // https://www.rfc-editor.org/rfc/rfc1740.html#appendix-C
    private static let minimumEntryLengths: [UInt32: UInt64] = [
        2: 0, 3: 0, 4: 0, 8: 16, 9: 32, 10: 4, 11: 8, 12: 2,
        13: 0, 14: 4, 15: 4
    ]

    private static let emptyResourceForkLength = 286
    /// Smaller than any clip.
    private static let largestSkippedCompanion: Int64 = 65_536

    /// `allowsResourceFork: false` leaves out a file whose resource fork holds
    /// something, except for the "Icon\r" file that only draws a folder's icon.
    public static func companions(in manifest: [FileEntry], allowsResourceFork: Bool = true, checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> [FileEntry] {
        try manifest.filter { entry in
            try checkCancellation()
            guard entry.url.lastPathComponent.hasPrefix("._"), entry.size >= 26 else { return false }
            let name = String(entry.url.lastPathComponent.dropFirst(2))
            guard !name.isEmpty else { return false }
            let companion = entry.url.deletingLastPathComponent().appendingPathComponent(name)
            var companionInfo = stat()
            guard lstat(companion.path, &companionInfo) == 0,
                  (companionInfo.st_mode & S_IFMT) == S_IFREG || (companionInfo.st_mode & S_IFMT) == S_IFDIR else { return false }
            let fd = open(entry.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { close(fd) }
            return try isMetadataOnlyCompanion(fd: fd, size: entry.size, allowsResourceFork: allowsResourceFork || name == "Icon\r",
                                               checkCancellation: checkCancellation)
        }.sorted { $0.relativePath < $1.relativePath }
    }

    /// The same bounded parser is used for source selection and the exact
    /// filesystem-created companions beside a directly published FAT history.
    /// The caller owns the descriptor, which can be opened relative to a
    /// pinned directory without following the companion's pathname.
    /// `onlyAsMacOSWritesIt` accepts nothing but Finder info, attributes and an
    /// empty resource fork in a small file, with no byte left unexplained.
    static func isMetadataOnlyCompanion(fd: Int32, size: Int64, allowsResourceFork: Bool = true, onlyAsMacOSWritesIt: Bool = false,
                                        checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> Bool {
        guard size >= 26, !onlyAsMacOSWritesIt || size <= largestSkippedCompanion else { return false }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              Int64(before.st_size) == size else {
            throw FileOperationError.unsafeOperation("Source metadata changed while reviewing exclusions. Review the source again.")
        }
        func read(_ count: Int, at offset: Int64) throws -> [UInt8] {
            var buffer = [UInt8](repeating: 0, count: count)
            var done = 0
            while done < count {
                try checkCancellation()
                let received = buffer.withUnsafeMutableBytes { bytes in
                    pread(fd, bytes.baseAddress!.advanced(by: done), count - done, offset + Int64(done))
                }
                if received < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard received > 0 else {
                    throw FileOperationError.unsafeOperation("Unable to read source metadata while reviewing exclusions.")
                }
                done += received
            }
            return buffer
        }
        let header = try read(26, at: 0)
        func uint32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
            bytes[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        guard uint32(header, 0) == 0x00051607, uint32(header, 4) == 0x00020000 else { return false }
        let count = Int(header[24]) * 256 + Int(header[25])
        guard count > 0, count <= 1024, 26 + count * 12 <= size else { return false }
        let records = try read(count * 12, at: 26)
        var ids = Set<UInt32>()
        var ranges: [(UInt64, UInt64)] = []
        for index in 0..<count {
            let start = index * 12
            let id = uint32(records, start)
            let offset = UInt64(uint32(records, start + 4))
            let length = UInt64(uint32(records, start + 8))
            // AppleDouble metadata entries only; data-fork entry 1 is not
            // safe to omit. Unknown extensions stay in the transfer.
            guard let minimumLength = Self.minimumEntryLengths[id], length >= minimumLength,
                  ids.insert(id).inserted,
                  offset >= UInt64(26 + count * 12), offset + length <= UInt64(size) else { return false }
            if id == 2, length > 0, !allowsResourceFork {
                guard length >= 16, CardSource.isEmptyResourceFork(header: try read(16, at: Int64(offset)), size: Int(length))
                else { return false }
            }
            if onlyAsMacOSWritesIt {
                switch id {
                case 2: guard length <= UInt64(emptyResourceForkLength) else { return false }
                case 9 where length > 32:
                    // Two bytes of padding, then the attributes.
                    guard length >= 38, try read(6, at: Int64(offset) + 32) == [0, 0] + Array("ATTR".utf8) else { return false }
                case 9: break
                default: return false
                }
            }
            ranges.append((offset, offset + length))
        }
        let ordered = ranges.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        for index in ordered.indices.dropFirst() {
            guard ordered[index - 1].1 <= ordered[index].0 else { return false }
        }
        if onlyAsMacOSWritesIt {
            var end = UInt64(26 + count * 12)
            for range in ordered + [(UInt64(size), UInt64(size))] {
                // Zeros between entries are padding.
                guard range.0 - end <= 4096, try read(Int(range.0 - end), at: Int64(end)).allSatisfy({ $0 == 0 }) else { return false }
                end = range.1
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw FileOperationError.unsafeOperation("Source metadata changed while reviewing exclusions. Review the source again.")
        }
        return true
    }

    /// What `reviewCard` finds: the companions to leave out, and those of them
    /// that belong to a Finder view file.
    public struct Review: Sendable {
        let all: [String]
        let besideFinderFiles: Set<String>

        /// A companion of a `.DS_Store` that is skipped is skipped with it. It
        /// is not left out by this setting, which keeps a card from being safe.
        public func paths(skippingFinderFiles skips: Bool) -> [String] {
            skips ? all.filter { !besideFinderFiles.contains($0) } : all
        }
    }

    public static func reviewCard(_ source: URL, checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> Review {
        let files = try CardSource.enumerateRegularFiles(base: source, checkCancellation: checkCancellation)
        let all = try companions(in: files, checkCancellation: checkCancellation).map(\.relativePath)
        guard all.contains(where: { FinderMetadataSelection.path(besideCompanion: $0) != nil }) else {
            return Review(all: all, besideFinderFiles: [])
        }
        let finder = try FinderMetadataSelection.skipped(in: files, checkCancellation: checkCancellation, onUnclassified: { _, _ in })
        return Review(all: all, besideFinderFiles: Set(finder.map(\.relativePath)))
    }

    public static func review(source: URL, skipsFinderFiles: Bool = false,
                              checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> [String] {
        try reviewCard(source, checkCancellation: checkCancellation).paths(skippingFinderFiles: skipsFinderFiles)
    }

    /// Saved as the attempt's summary, and recognised there by
    /// `SourceFaultLineage`, so it must stay as it is.
    static let refusal = "AppleDouble exclusions changed since review. Review the source again; nothing was copied."

    /// Re-prove the classification at Start. A stale review must never silently
    /// omit a new file or a file whose contents are no longer AppleDouble.
    /// `skipped` files are already accounted for. An older list may name the
    /// companions among them.
    public static func excluded(in manifest: [FileEntry], reviewedPaths: [String]?, skipped: Set<String> = []) throws -> [FileEntry] {
        guard let reviewedPaths else { return [] }
        let entries = try companions(in: manifest).filter { !skipped.contains($0.relativePath) }
        guard Set(reviewedPaths).count == reviewedPaths.count,
              entries.map(\.relativePath) == reviewedPaths.filter({ !skipped.contains($0) }).sorted() else {
            throw FileOperationError.unsafeOperation(refusal)
        }
        return entries
    }
}

public extension CameraLabelSettings {
    /// The list of left-out `._` files belongs to one card at one moment. A
    /// new card, or a retry, needs its own list or the transfer is refused.
    /// A card that cannot be read keeps the list: its transfer says why.
    func reviewingAppleDoubles(on source: URL) -> CameraLabelSettings {
        guard excludedAppleDoublePaths != nil else { return self }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard let paths = try? AppleDoubleSelection.review(source: source, skipsFinderFiles: skipFinderViewFiles) else { return self }
        var settings = self
        settings.excludedAppleDoublePaths = paths
        return settings
    }
}

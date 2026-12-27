import Foundation
import CryptoKit
import Darwin

/// Writes an initial ASC MHL 2.0 file inventory and its C4-protected chain.
/// A complete history the card brought with it, copied and verified by the same
/// run, gets one new generation. BitMatch's own record of exactly these files,
/// from an earlier attempt, stands as it is once every checksum in it matches.
/// Any other existing history is left alone. SHA-256 remains
/// the copy-verification algorithm; an independent MD5 digest provides ASC compatibility.
/// No directory/root hashes are claimed: only the supplied files are inventoried.
public enum ASCMHLGenerator: Sendable {
    /// FAT histories retain this status file. Check requires its completion
    /// record and verifies it against both ASC files before trusting them.
    static let publicationStatusName = "BITMATCH_HISTORY_STATUS.txt"
    /// Where a history is prepared next to its place. A crash can leave it there.
    static let stagingPrefix = ".bitmatch-ascmhl-"
    static let fatManifestPrefix = "0001_BitMatch_FAT_"
    /// Measured network shares (`DirectPublicationFilesystems`) cannot do an
    /// exclusive directory rename either, so their histories are claimed the
    /// FAT way and named so Check requires the same status record.
    static let directClaimManifestPrefix = "0001_BitMatch_DIRECT_"
    static let publicationOpening = Data("BitMatch ASC MHL publication v1\nINCOMPLETE until a valid COMPLETE record follows. Keep the source.\n".utf8)

    static func publicationCompletion(name: String, manifest: Data, chain: Data) -> Data {
        let manifestHash = hex(SHA256.hash(data: manifest))
        let chainHash = hex(SHA256.hash(data: chain))
        return Data("COMPLETE \(name) \(manifest.count) \(manifestHash) \(chain.count) \(chainHash)\n".utf8)
    }

    /// Exact v1 writer bytes, also used to verify the original FAT completion
    /// witness after a different tool appends supported generations. Equivalent
    /// XML is insufficient: size and SHA-256 must match the original witness.
    static func initialChain(name: String, manifest: Data) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <ascmhldirectory xmlns="urn:ASC:MHL:DIRECTORY:v2.0">
          <hashlist sequencenr="1"><path>\(name)</path><c4>\(c4(manifest))</c4></hashlist>
        </ascmhldirectory>

        """
    }

    private static func isGeneratedFATManifestName(_ name: String) -> Bool {
        let match = name.range(
            of: #"^0001_BitMatch_(FAT|DIRECT)_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}Z\.mhl$"#,
            options: .regularExpression
        )
        return match == name.startIndex..<name.endIndex
    }

    private static func isInitialManifestName(_ name: String) -> Bool {
        let match = name.range(
            of: #"^0001_BitMatch_((FAT|DIRECT)_)?[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}Z\.mhl$"#,
            options: .regularExpression
        )
        return match == name.startIndex..<name.endIndex
    }

    public struct Progress: Sendable {
        public let bytesProcessed: Int64
        public let totalBytes: Int64
        public let filesProcessed: Int
        public let totalFiles: Int
        public let published: Bool
        public init(bytesProcessed: Int64, totalBytes: Int64, filesProcessed: Int, totalFiles: Int, published: Bool) {
            self.bytesProcessed = bytesProcessed; self.totalBytes = totalBytes
            self.filesProcessed = filesProcessed; self.totalFiles = totalFiles; self.published = published
        }
    }
    public typealias ProgressHandler = @Sendable (Progress) -> Void

    public struct VerifiedFile: Sendable {
        public let relativePath: String
        public let size: Int64
        /// Source-side SHA-256 that the destination must match.
        public let expectedSHA256: String
        /// SHA-256 produced by this run's pinned destination readback.
        public let verifiedSHA256: String?
        /// MD5 produced by the same pinned destination readback.
        public let verifiedMD5: String?
        public let destinationReadIdentity: VerifiedFileIdentity?

        public init(relativePath: String, size: Int64, expectedSHA256: String) {
            self.init(
                relativePath: relativePath,
                size: size,
                expectedSHA256: expectedSHA256,
                verifiedSHA256: nil,
                verifiedMD5: nil,
                destinationReadIdentity: nil
            )
        }

        init(
            relativePath: String,
            size: Int64,
            expectedSHA256: String,
            verifiedSHA256: String?,
            verifiedMD5: String?,
            destinationReadIdentity: VerifiedFileIdentity?
        ) {
            self.relativePath = relativePath
            self.size = size
            self.expectedSHA256 = expectedSHA256
            self.verifiedSHA256 = verifiedSHA256
            self.verifiedMD5 = verifiedMD5
            self.destinationReadIdentity = destinationReadIdentity
        }
    }

    struct ReadHooks: Sendable {
        var didOpenForRead: (@Sendable (String) -> Void)?
        var didRead: (@Sendable (String, Int) -> Void)?
        var fileSystemType: (@Sendable () -> String?)?
        var didClaimHistory: (@Sendable () throws -> Void)?
        var beforePublishingClaim: (@Sendable () throws -> Void)?
        var didWritePublicHistoryFile: (@Sendable (String) throws -> Void)?
        var beforePublishingCompletion: (@Sendable () throws -> Void)?
        var afterPublishingCompletion: (@Sendable () throws -> Void)?
        var beforeExclusiveRename: (@Sendable () throws -> Void)?
        var didStageEntry: (@Sendable () throws -> Void)?
        var beforeReplacingChain: (@Sendable () throws -> Void)?
        var didReplaceChain: (@Sendable () throws -> Void)?
    }

    public enum GenerationError: LocalizedError, Sendable {
        case sourceOverlap
        case emptyInventory, existingHistory, invalidPath(String), duplicatePath(String)
        case changedFile(String), invalidChecksum(String), unsupportedFile(String)
        case differsFromRecord(String, count: Int), missingFromCard(String, count: Int), differsFromEarlierCopy(String)
        case notInThisCopy(String, count: Int), unmatchedPath(String)
        /// The card brought a record that cannot be used, so nothing on the
        /// card was compared with it.
        case cardRecordNotCompared
        public var errorDescription: String? {
            switch self {
            case .sourceOverlap: return "ASC MHL cannot write inside the source or to a destination containing the source."
            case .emptyInventory: return "ASC MHL needs at least one verified file."
            case .existingHistory: return "The existing ASC MHL record was kept as it is. BitMatch can’t add to it; it may be from an earlier attempt with other files. To finish without a new record, choose Retry without ASC MHL in History. For a project card, turn off ASC MHL handoff record under Advanced before you start the retry."
            case .invalidPath(let path): return "Unsafe ASC MHL file path: \(path)"
            case .duplicatePath(let path): return "Duplicate ASC MHL file path: \(path)"
            case .changedFile(let path): return "File changed or did not match its verified copy: \(path)"
            case .invalidChecksum(let path): return "Missing or invalid SHA-256 verification checksum: \(path)"
            case .differsFromRecord(let path, let count):
                return "Nothing was added to the card’s own record, because \(count == 1 ? "1 file does" : "\(count) files do") not match it: \(path)\(count == 1 ? "" : " and more")."
            case .missingFromCard(let path, let count):
                return "Nothing was added to the card’s own record, because it lists \(count == 1 ? "a file" : "\(count) files") the card no longer has: \(path)\(count == 1 ? "" : " and more")."
            case .notInThisCopy(let path, let count):
                return "Nothing was added to the card’s own record, because it lists \(count == 1 ? "a file that is" : "\(count) files that are") not in this copy: \(path)\(count == 1 ? "" : " and more")."
            case .unmatchedPath(let path):
                return "Nothing was added to the card’s own record, because it writes file paths in a way BitMatch can’t match: \(path). Look at that record before you erase the card."
            case .cardRecordNotCompared:
                return "BitMatch can’t use the card’s own record and did not compare the card with it. Look at that record before you erase the card."
            case .differsFromEarlierCopy(let path):
                return "\(path) changed since BitMatch last added to the record on this backup. Copy the card to a new folder to record it."
            case .unsupportedFile(let path): return "ASC MHL requires a regular file without symbolic links: \(path)"
            }
        }

        /// Follows "does" or "do" in the saved concern. `SourceFaultLineage`
        /// looks for it, also in saved records, so it must stay as it is.
        static let recordMismatch = " not match the card’s earlier ASC MHL record."

        /// What this says about the card itself. Every copy can match the card
        /// and this stays true, so it follows the card through later retries.
        public var cardConcern: String? {
            switch self {
            case .differsFromRecord(let path, let count):
                return "\(count == 1 ? "\(path) does" : "\(count) files, starting with \(path), do")\(Self.recordMismatch) The copy matches the card as it is now. Keep the card."
            case .missingFromCard(let path, let count):
                return "The card’s earlier ASC MHL record lists \(count == 1 ? "\(path), which the card no longer has" : "\(count) files the card no longer has, starting with \(path)"). Keep the card."
            default: return nil
            }
        }
    }

    /// Call only after every expected file in this destination completed verification.
    /// Reuses digests from a matching pinned readback identity, otherwise re-reads
    /// the destination with F_NOCACHE. Exclusive rename is atomic where available;
    /// FAT histories carry an incomplete marker until their direct writes are durable.
    public static func generateInitialHistory(
        destinationURL: URL, files: [VerifiedFile], startTime: Date, sourceURL: URL? = nil,
        toolVersion: String, progress: ProgressHandler? = nil, diagnosticRun: UUID? = nil,
        operatorName: String = "", notes: String = ""
    ) throws -> URL {
        try generateInitialHistory(
            destinationURL: destinationURL,
            files: files,
            startTime: startTime,
            sourceURL: sourceURL,
            toolVersion: toolVersion,
            readHooks: nil, progress: progress, diagnosticRun: diagnosticRun, operatorName: operatorName, notes: notes
        )
    }

    static func generateInitialHistory(
        destinationURL: URL, files: [VerifiedFile], startTime: Date, sourceURL: URL? = nil,
        toolVersion: String,
        readHooks: ReadHooks?, progress: ProgressHandler? = nil, diagnosticRun: UUID? = nil,
        operatorName: String = "", notes: String = ""
    ) throws -> URL {
        try generateHistory(
            destinationURL: destinationURL, files: files, startTime: startTime, sourceURL: sourceURL,
            toolVersion: toolVersion, readHooks: readHooks, progress: progress, diagnosticRun: diagnosticRun,
            operatorName: operatorName, notes: notes)
    }

    /// Starts a history, or adds a generation to the one the card brought.
    static func generateHistory(
        destinationURL: URL, files: [VerifiedFile], startTime: Date, sourceURL: URL? = nil,
        toolVersion: String,
        readHooks: ReadHooks? = nil, progress: ProgressHandler? = nil, diagnosticRun: UUID? = nil,
        operatorName: String = "", notes: String = "",
        skippedFinderFiles: Set<String> = [],
        chainExtended: ((ASCMHLChainExtension) -> Void)? = nil,
        cardConcern: ((String) -> Void)? = nil
    ) throws -> URL {
        guard !files.isEmpty else { throw GenerationError.emptyInventory }
        let sourceFD: Int32
        if let sourceURL {
            sourceFD = open(sourceURL.path, O_RDONLY | O_DIRECTORY)
            guard sourceFD >= 0 else { throw posixError() }
        } else {
            sourceFD = -1
        }
        defer { if sourceFD >= 0 { close(sourceFD) } }
        let initialSourcePath = sourceFD >= 0 ? try descriptorPath(sourceFD) : nil
        let root = destinationURL.standardizedFileURL
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else { throw posixError() }
        defer { close(rootFD) }
        var rootIdentity = stat()
        guard fstat(rootFD, &rootIdentity) == 0 else { throw posixError() }
        let destinationFileSystemType: String?
        if let injectedFileSystemType = readHooks?.fileSystemType {
            destinationFileSystemType = injectedFileSystemType()
        } else {
            destinationFileSystemType = fileSystemType(for: rootFD)
        }
        let destinationHasRealChangeTime = hasRealChangeTime(
            fileSystemType: destinationFileSystemType
        )
        try rejectSourceOverlap(rootFD: rootFD, sourceFD: sourceFD, initialSourcePath: initialSourcePath)
        let existing: CardHistory?
        do {
            existing = try cardHistory(root, files: files)
        } catch GenerationError.existingHistory where !recordFolders(in: files.map(\.relativePath)).isEmpty {
            throw GenerationError.cardRecordNotCompared
        }
        let files = listed(files)
        guard !files.isEmpty else { throw GenerationError.emptyInventory }
        if let existing {
            let present = Set(files.map(\.relativePath))
            let absent = existing.recorded.keys
                .filter { !present.contains($0) && !skippedFinderFiles.contains($0) && !isVolumeMetadata($0) }.sorted()
            let gone = goneFromCard(absent, card: sourceURL ?? root)
            if let path = gone.first { throw GenerationError.missingFromCard(path, count: gone.count) }
            if let path = absent.first(where: { $0.utf8.contains(0x5C) }) { throw GenerationError.unmatchedPath(path) }
            if let path = absent.first { throw GenerationError.notInThisCopy(path, count: absent.count) }
        }
        var differing: [String] = []
        // A stop, or an error in another file, does not unlearn a difference
        // already found. This may be the only run that compares the card.
        var comparedAll = false
        defer {
            if !comparedAll, let path = differing.first,
               let concern = GenerationError.differsFromRecord(path, count: differing.count).cardConcern { cardConcern?(concern) }
        }
        let totalBytes = files.reduce(Int64(0)) { $0 + max(0, $1.size) }
        var processedBytes: Int64 = 0
        var processedFiles = 0
        func emit(_ published: Bool = false) {
            progress?(Progress(bytesProcessed: processedBytes, totalBytes: totalBytes,
                               filesProcessed: processedFiles, totalFiles: files.count, published: published))
        }
        emit()
        let date = ISO8601DateFormatter()
        var entries: [String] = []
        var paths = Set<String>()
        for file in files.sorted(by: { $0.relativePath < $1.relativePath }) {
            try Task.checkCancellation()
            let path = file.relativePath
            guard let parts = PathContainment.validatedRelativeComponents(path), !path.utf8.contains(0x5C),
                  // Finder keeps a folder's own icon in a file named "Icon\r".
                  !path.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\r" }),
                  parts.allSatisfy({ $0.lowercased() != "ascmhl" }) else {
                throw GenerationError.invalidPath(path)
            }
            guard paths.insert(path).inserted else { throw GenerationError.duplicatePath(path) }
            guard file.expectedSHA256.count == 64,
                  file.expectedSHA256.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw GenerationError.invalidChecksum(path)
            }
            var url = root
            var actualParts: [String] = []
            for part in parts {
                url.appendPathComponent(part)
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .nameKey])
                actualParts.append(values.name ?? part)
                guard values.isSymbolicLink != true else { throw GenerationError.unsupportedFile(path) }
            }
            let before = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard before.isRegularFile == true else { throw GenerationError.unsupportedFile(path) }
            guard Int64(before.fileSize ?? -1) == file.size else { throw GenerationError.changedFile(path) }
            let fileFD = try openFile(parts: parts, rootFD: rootFD)
            var readIdentity = stat()
            guard fstat(fileFD, &readIdentity) == 0 else {
                close(fileFD)
                throw posixError()
            }
            let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
            defer { try? handle.close() }
            let canReuseReadback = destinationHasRealChangeTime
                && file.destinationReadIdentity == verifiedIdentity(from: readIdentity)
                && Int64(readIdentity.st_size) == file.size
                && file.verifiedSHA256?.count == 64
                && file.verifiedSHA256?.allSatisfy({ $0.isASCII && $0.isHexDigit }) == true
                && file.verifiedMD5?.count == 32
                && file.verifiedMD5?.allSatisfy({ $0.isASCII && $0.isHexDigit }) == true
            let recorded = existing?.recorded[path], earlier = existing?.added[path]
            let extras = try Set((recorded?.algorithmsToRead ?? []) + (earlier?.algorithmsToRead ?? []))
                .map { try ASCMHLRecordedFile.Hasher($0) }
            let reusesReadback = canReuseReadback && extras.isEmpty
            let digestsAndCount: (sha256: String, md5: String, count: Int64)
            if reusesReadback,
               let verifiedSHA256 = file.verifiedSHA256,
               let verifiedMD5 = file.verifiedMD5 {
                digestsAndCount = (
                    sha256: verifiedSHA256.lowercased(),
                    md5: verifiedMD5.lowercased(),
                    count: file.size
                )
            } else {
                guard UncachedReads.begin(fileFD) else { throw posixError() }
                readHooks?.didOpenForRead?(path)
                var sha = SHA256()
                var md5 = Insecure.MD5()
                var count: Int64 = 0
                while true {
                    try Task.checkCancellation()
                    // This is a synchronous, whole-file pass. Drain Foundation's
                    // temporary read buffer before the next chunk; large exFAT
                    // media cannot rely on an async suspension to release it.
                    let chunkCount = try autoreleasepool { () throws -> Int in
                        let data = try handle.read(upToCount: 4 * 1_024 * 1_024) ?? Data()
                        if !data.isEmpty {
                            sha.update(data: data)
                            md5.update(data: data)
                            for extra in extras { try extra.update(data) }
                        }
                        return data.count
                    }
                    if chunkCount == 0 { break }
                    count += Int64(chunkCount)
                    readHooks?.didRead?(path, chunkCount)
                    processedBytes += Int64(chunkCount)
                    emit()
                }
                digestsAndCount = (
                    sha256: hex(sha.finalize()),
                    md5: hex(md5.finalize()),
                    count: count
                )
            }
            if reusesReadback { processedBytes += file.size }
            var finishedIdentity = stat()
            guard fstat(fileFD, &finishedIdentity) == 0,
                  readIdentity.st_size == finishedIdentity.st_size,
                  readIdentity.st_mtimespec.tv_sec == finishedIdentity.st_mtimespec.tv_sec,
                  readIdentity.st_mtimespec.tv_nsec == finishedIdentity.st_mtimespec.tv_nsec,
                  readIdentity.st_ctimespec.tv_sec == finishedIdentity.st_ctimespec.tv_sec,
                  readIdentity.st_ctimespec.tv_nsec == finishedIdentity.st_ctimespec.tv_nsec else {
                throw GenerationError.changedFile(path)
            }
            let after = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard digestsAndCount.count == file.size, before.fileSize == after.fileSize,
                  before.contentModificationDate == after.contentModificationDate,
                  digestsAndCount.sha256 == file.expectedSHA256.lowercased() else {
                throw GenerationError.changedFile(path)
            }
            processedFiles += 1
            emit()
            let modified = after.contentModificationDate.map { " lastmodificationdate=\"\(date.string(from: $0))\"" } ?? ""
            // C4 is case-sensitive; hexadecimal is stored in lowercase.
            var values: [SavedChecksumCheck.Algorithm: String] = [.md5: digestsAndCount.md5, .sha256: digestsAndCount.sha256]
            for extra in extras { values[extra.algorithm] = extra.finish() }
            guard recorded?.agrees(size: file.size, values: values) != false else { differing.append(path); continue }
            guard earlier?.agrees(size: file.size, values: values) != false else { throw GenerationError.differsFromEarlierCopy(path) }
            var compared = recorded?.elements(values) ?? []
            if compared.isEmpty { compared = earlier?.elements(values) ?? [] }
            let action = compared.isEmpty ? "original" : "verified"
            if compared.isEmpty { compared = [("md5", digestsAndCount.md5)] }
            let hashes = compared.map { "<\($0.name) action=\"\(action)\" hashdate=\"\(date.string(from: Date()))\">\($0.value)</\($0.name)>" }.joined()
            entries.append("    <hash><path size=\"\(file.size)\"\(modified)>\(escapePath(actualParts.joined(separator: "/")))</path>\(hashes)</hash>")
        }
        comparedAll = true
        if let path = differing.first { throw GenerationError.differsFromRecord(path, count: differing.count) }
        if let existing, let name = existing.latestAdded(listing: paths) {
            // An earlier run already recorded exactly these files here, and
            // they still match it. Another entry would say nothing new.
            guard try ASCMHLChainValidator.validate(directory: existing.snapshot.directory) == existing.snapshot else {
                throw GenerationError.existingHistory
            }
            // This run relies on that entry too, so it is watched like a new one.
            chainExtended?(try chainExtension(existing.snapshot, root: destinationURL, rootFD: rootFD))
            try requireCurrentRoot(root, expected: rootIdentity)
            emit(true)
            return root.appendingPathComponent("ascmhl").appendingPathComponent(name)
        }
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist xmlns="urn:ASC:MHL:v2.0" version="2.0">
          <creatorinfo>
            <creationdate>\(date.string(from: startTime))</creationdate>
            <hostname>\(escape(localHostName()))</hostname>
            <tool version="\(escape(toolVersion))">BitMatch</tool>
            <comment>\(escape(creatorComment(extending: existing != nil, operatorName: operatorName, notes: notes)))</comment>
          </creatorinfo>
          <processinfo><process>in-place</process></processinfo>
          <hashes>
        \(entries.joined(separator: "\n"))
          </hashes>
        </hashlist>

        """
        let timestamp = DateFormatter()
        timestamp.locale = Locale(identifier: "en_US_POSIX")
        timestamp.timeZone = TimeZone(secondsFromGMT: 0)
        timestamp.dateFormat = "yyyy-MM-dd_HHmmss'Z'"
        let fileSystemType = destinationFileSystemType?.lowercased() ?? ""
        let fatFamily = DirectPublicationFilesystems.fatFamily.contains(fileSystemType)
        if let existing {
            try rejectSourceOverlap(rootFD: rootFD, sourceFD: sourceFD, initialSourcePath: initialSourcePath)
            try requireCurrentRoot(root, expected: rootIdentity)
            let name = String(format: "%04d", existing.snapshot.names.count + 1) + "_BitMatch_\(timestamp.string(from: Date())).mhl"
            let added = try extend(existing, root: destinationURL, rootFD: rootFD, name: name, manifest: Data(xml.utf8), readHooks: readHooks)
            try requireCurrentRoot(root, expected: rootIdentity)
            chainExtended?(added)
            emit(true)
            return root.appendingPathComponent("ascmhl").appendingPathComponent(name)
        }
        // Deliberately name-based: every SMB volume claims the history
        // folder directly, even one that says it can hard link, where the
        // file writer (`PinnedDestinationDirectory.publishesDirectly`) would
        // still link. Claiming the public name once and writing through its
        // descriptor never needs a rename, so it is the stricter choice and
        // is safe on any volume; it only gives up the staging rename.
        let claimsDirectly = fatFamily || DirectPublicationFilesystems.measuredWithoutHardLinks.contains(fileSystemType)
        let prefix = fatFamily ? fatManifestPrefix : (claimsDirectly ? directClaimManifestPrefix : "0001_BitMatch_")
        let name = "\(prefix)\(timestamp.string(from: Date())).mhl"
        let chain = initialChain(name: name, manifest: Data(xml.utf8))
        try Task.checkCancellation()
        try rejectExistingHistory(root)
        var currentIdentity = stat()
        guard lstat(root.path, &currentIdentity) == 0,
              currentIdentity.st_dev == rootIdentity.st_dev,
              currentIdentity.st_ino == rootIdentity.st_ino,
              (currentIdentity.st_mode & S_IFMT) == S_IFDIR else {
            throw GenerationError.changedFile(root.path)
        }
        // All writes and publication are relative to the pinned destination descriptor.
        // Neither replacing the destination URL nor a staging symlink can redirect writes.
        try rejectSourceOverlap(rootFD: rootFD, sourceFD: sourceFD, initialSourcePath: initialSourcePath)
        if claimsDirectly {
            // FAT and SMB cannot do an exclusive directory rename. Claim the public
            // name once, then write only through its pinned descriptor. No
            // staging name is created, renamed over, or deleted on this path.
            guard mkdirat(rootFD, "ascmhl", 0o700) == 0 else { throw posixError() }
            let historyFD = openat(rootFD, "ascmhl", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard historyFD >= 0 else { throw posixError() }
            defer { close(historyFD) }
            try synchronizeDirectory(rootFD)
            // An interrupted empty reservation also blocks retries; never
            // delete it automatically because another writer may now own it.
            try readHooks?.didClaimHistory?()
            try Task.checkCancellation()
            try rejectSourceOverlap(rootFD: rootFD, sourceFD: sourceFD, initialSourcePath: initialSourcePath)
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
            try requireHistoryEntries([], directoryFD: historyFD, allowFinderViewFile: true)
            try readHooks?.beforePublishingClaim?()
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)

            let statusFD = openat(historyFD, publicationStatusName,
                                  O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard statusFD >= 0 else { throw posixError() }
            let statusHandle = FileHandle(fileDescriptor: statusFD, closeOnDealloc: true)
            defer { try? statusHandle.close() }
            try statusHandle.write(contentsOf: publicationOpening)
            try PinnedDestinationDirectory.flushToMedium(statusFD)
            // The incomplete status and directory name are durable before
            // either public ASC file is created. No public name is removed.
            try synchronizeDirectory(historyFD)
            try synchronizeDirectory(rootFD)
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)

            let manifestData = Data(xml.utf8)
            let chainData = Data(chain.utf8)
            try write(manifestData, name: name, directoryFD: historyFD, durable: true)
            try readHooks?.didWritePublicHistoryFile?(name)
            try Task.checkCancellation()
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
            try write(chainData, name: "ascmhl_chain.xml", directoryFD: historyFD, durable: true)
            try readHooks?.didWritePublicHistoryFile?("ascmhl_chain.xml")
            try Task.checkCancellation()
            try synchronizeDirectory(historyFD)
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
            try requireHistoryEntries([publicationStatusName, name, "ascmhl_chain.xml"], directoryFD: historyFD, allowFinderViewFile: true)
            try requireWrittenFile(publicationOpening, name: publicationStatusName, directoryFD: historyFD)
            try requireWrittenFile(manifestData, name: name, directoryFD: historyFD)
            try requireWrittenFile(chainData, name: "ascmhl_chain.xml", directoryFD: historyFD)
            try Task.checkCancellation()
            try rejectSourceOverlap(rootFD: rootFD, sourceFD: sourceFD, initialSourcePath: initialSourcePath)
            try requireCurrentRoot(root, expected: rootIdentity)
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
            try readHooks?.beforePublishingCompletion?()
            try requireCurrentStatus(directoryFD: historyFD, statusFD: statusFD)
            let completion = publicationCompletion(name: name, manifest: manifestData, chain: chainData)
            try statusHandle.write(contentsOf: completion)
            try PinnedDestinationDirectory.flushToMedium(statusFD)
            try synchronizeDirectory(historyFD)
            try readHooks?.afterPublishingCompletion?()
            try requireWrittenFile(publicationOpening + completion, name: publicationStatusName, directoryFD: historyFD)
            try requireCurrentStatus(directoryFD: historyFD, statusFD: statusFD)
            try requireHistoryEntries([publicationStatusName, name, "ascmhl_chain.xml"], directoryFD: historyFD, allowFinderViewFile: true)
            try requireWrittenFile(manifestData, name: name, directoryFD: historyFD)
            try requireWrittenFile(chainData, name: "ascmhl_chain.xml", directoryFD: historyFD)
            try requireCurrentRoot(root, expected: rootIdentity)
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
            SharedLogger.transferEvent(.mhlClaimDirectWrite, run: diagnosticRun)
        } else {
            let stagingName = stagingPrefix + UUID().uuidString
            guard mkdirat(rootFD, stagingName, 0o700) == 0 else { throw posixError() }
            let stageFD = openat(rootFD, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard stageFD >= 0 else { throw posixError() }
            defer { close(stageFD) }
            // A failed private stage is left alone: unlinking mutable names
            // could remove another writer's files or substituted directory.
            try write(Data(xml.utf8), name: name, directoryFD: stageFD)
            try write(Data(chain.utf8), name: "ascmhl_chain.xml", directoryFD: stageFD)
            try Task.checkCancellation()
            try readHooks?.beforeExclusiveRename?()
            try requireCurrentRoot(root, expected: rootIdentity)
            try rejectSourceOverlap(rootFD: rootFD, sourceFD: sourceFD, initialSourcePath: initialSourcePath)
            try requireCurrentNamedDirectory(rootFD: rootFD, name: stagingName, pinnedFD: stageFD)
            guard renameatx_np(rootFD, stagingName, rootFD, "ascmhl", UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                SharedLogger.transferEvent(.mhlExclusiveRename, run: diagnosticRun, code: Int(code))
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            try requireCurrentHistory(rootFD: rootFD, historyFD: stageFD)
            try requireHistoryEntries([name, "ascmhl_chain.xml"], directoryFD: stageFD)
            try requireWrittenFile(Data(xml.utf8), name: name, directoryFD: stageFD)
            try requireWrittenFile(Data(chain.utf8), name: "ascmhl_chain.xml", directoryFD: stageFD)
            try requireCurrentRoot(root, expected: rootIdentity)
            SharedLogger.transferEvent(.mhlExclusiveRename, run: diagnosticRun)
        }
        try requireCurrentRoot(root, expected: rootIdentity)
        emit(true)
        return root.appendingPathComponent("ascmhl").appendingPathComponent(name)
    }

    private static func descriptorPath(_ fd: Int32) throws -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { throw posixError() }
        return path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private static func rejectSourceOverlap(rootFD: Int32, sourceFD: Int32, initialSourcePath: String?) throws {
        guard sourceFD >= 0, let initialSourcePath else { return }
        var sourceIdentity = stat()
        var destinationIdentity = stat()
        guard fstat(sourceFD, &sourceIdentity) == 0, fstat(rootFD, &destinationIdentity) == 0 else { throw posixError() }
        guard sourceIdentity.st_dev != destinationIdentity.st_dev || sourceIdentity.st_ino != destinationIdentity.st_ino else {
            throw GenerationError.sourceOverlap
        }
        let rootPath = try descriptorPath(rootFD)
        for sourcePath in [initialSourcePath, try descriptorPath(sourceFD)] {
            let source = URL(fileURLWithPath: sourcePath).standardizedFileURL.pathComponents
            let destination = URL(fileURLWithPath: rootPath).standardizedFileURL.pathComponents
            if source.starts(with: destination) || destination.starts(with: source) {
                throw GenerationError.sourceOverlap
            }
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private static func fileSystemType(for fd: Int32) -> String? {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { return nil }
        let capacity = MemoryLayout.size(ofValue: info.f_fstypename)
        return withUnsafePointer(to: &info.f_fstypename) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                String(cString: $0)
            }
        }
    }

    private static func hasRealChangeTime(fileSystemType: String?) -> Bool {
        guard let fileSystemType else { return false }
        switch fileSystemType.lowercased() {
        case "apfs", "hfs": return true
        default: return false
        }
    }

    private static func requireCurrentHistory(rootFD: Int32, historyFD: Int32) throws {
        try requireCurrentNamedDirectory(rootFD: rootFD, name: "ascmhl", pinnedFD: historyFD)
    }

    private static func requireCurrentNamedDirectory(rootFD: Int32, name: String, pinnedFD: Int32) throws {
        var pinned = stat()
        var named = stat()
        guard fstat(pinnedFD, &pinned) == 0,
              fstatat(rootFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              pinned.st_dev == named.st_dev, pinned.st_ino == named.st_ino,
              (pinned.st_mode & S_IFMT) == S_IFDIR,
              (named.st_mode & S_IFMT) == S_IFDIR else {
            throw GenerationError.existingHistory
        }
    }

    private static func requireCurrentRoot(_ root: URL, expected: stat) throws {
        var named = stat()
        guard lstat(root.path, &named) == 0,
              named.st_dev == expected.st_dev, named.st_ino == expected.st_ino,
              (named.st_mode & S_IFMT) == S_IFDIR else {
            throw GenerationError.changedFile(root.path)
        }
    }

    private static func requireCurrentStatus(directoryFD: Int32, statusFD: Int32) throws {
        var pinned = stat()
        var named = stat()
        guard fstat(statusFD, &pinned) == 0,
              fstatat(directoryFD, publicationStatusName, &named, AT_SYMLINK_NOFOLLOW) == 0,
              pinned.st_dev == named.st_dev, pinned.st_ino == named.st_ino,
              (pinned.st_mode & S_IFMT) == S_IFREG,
              (named.st_mode & S_IFMT) == S_IFREG else { throw GenerationError.existingHistory }
    }

    /// Check's reader uses the same exact status format as the writer. A
    /// missing, truncated, replaced or mismatching completion stays unsafe.
    static func publicationIsComplete(
        at statusURL: URL,
        beforeFinalIdentityCheck: (@Sendable () throws -> Void)? = nil
    ) throws -> Bool {
        let directory = statusURL.deletingLastPathComponent()
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { return false }
        defer { close(directoryFD) }
        do {
            guard let status = try boundedFile(publicationStatusName, directoryFD: directoryFD, maxBytes: 1024),
                  status.starts(with: publicationOpening),
                  let line = String(data: Data(status.dropFirst(publicationOpening.count)), encoding: .utf8),
                  line.hasSuffix("\n") else { return false }
            let fields = line.dropLast().split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 6, fields[0] == "COMPLETE",
                  isGeneratedFATManifestName(String(fields[1])),
                  let manifestSize = Int(fields[2]), manifestSize >= 0,
                  let chainSize = Int(fields[4]), chainSize >= 0,
                  fields[3].count == 64, fields[5].count == 64,
                  fields[3].allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  fields[5].allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return false }
            let manifestName = String(fields[1])
            guard let manifest = try boundedFile(manifestName, directoryFD: directoryFD, maxBytes: EvidenceReader.maxReportBytes),
                  let chain = try boundedFile("ascmhl_chain.xml", directoryFD: directoryFD, maxBytes: EvidenceReader.maxReportBytes),
                  manifest.count == manifestSize,
                  hex(SHA256.hash(data: manifest)) == fields[3].lowercased() else { return false }
            if chain.count != chainSize || hex(SHA256.hash(data: chain)) != fields[5].lowercased() {
                let original = Data(initialChain(name: manifestName, manifest: manifest).utf8)
                guard original.count == chainSize, hex(SHA256.hash(data: original)) == fields[5].lowercased() else { return false }
                let validated = try ASCMHLChainValidator.validate(directory: directory)
                var pinnedDirectory = stat()
                guard fstat(directoryFD, &pinnedDirectory) == 0,
                      validated.device == pinnedDirectory.st_dev, validated.inode == UInt64(pinnedDirectory.st_ino),
                      validated.evidence[manifestName]?.size == Int64(manifestSize),
                      validated.evidence[manifestName]?.sha256 == fields[3].lowercased(),
                      validated.evidence["ascmhl_chain.xml"]?.sha256 == hex(SHA256.hash(data: chain)),
                      validated.evidence[publicationStatusName]?.sha256 == hex(SHA256.hash(data: status)),
                      validated.names.count > 1, validated.names.first == manifestName else { return false }
            }
            // Test seam only: production never supplies a hook. Both the
            // original-chain and extended-chain paths must still name the
            // directory whose descriptors supplied this completion evidence.
            try beforeFinalIdentityCheck?()
            var pinnedDirectory = stat()
            var namedDirectory = stat()
            guard fstat(directoryFD, &pinnedDirectory) == 0, lstat(directory.path, &namedDirectory) == 0,
                  (namedDirectory.st_mode & S_IFMT) == S_IFDIR,
                  pinnedDirectory.st_dev == namedDirectory.st_dev,
                  pinnedDirectory.st_ino == namedDirectory.st_ino else { return false }
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }

    private static func boundedFile(_ name: String, directoryFD: Int32, maxBytes: Int) throws -> Data? {
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_size >= 0, before.st_size <= Int64(maxBytes) else { return nil }
        var data = Data()
        while data.count < Int(before.st_size) {
            try Task.checkCancellation()
            let count = min(64 * 1024, Int(before.st_size) - data.count)
            let chunk = try autoreleasepool { try handle.read(upToCount: count) ?? Data() }
            guard !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { return nil }
        var after = stat()
        var named = stat()
        guard fstat(fd, &after) == 0,
              fstatat(directoryFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              after.st_dev == named.st_dev, after.st_ino == named.st_ino,
              (named.st_mode & S_IFMT) == S_IFREG else { return nil }
        return data
    }

    private static func entryNames(_ directoryFD: Int32) throws -> Set<String> {
        // A fresh open gives readdir its own offset; dup would share the
        // pinned descriptor's offset and later checks could see no entries.
        let scanFD = openat(directoryFD, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard scanFD >= 0 else { throw posixError() }
        guard let directory = fdopendir(scanFD) else {
            let code = errno
            close(scanFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { closedir(directory) }
        var names = Set<String>()
        errno = 0
        while let entry = readdir(directory) {
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.insert(name) }
            errno = 0
        }
        guard errno == 0 else { throw posixError() }
        return names
    }

    private static func requireHistoryEntries(_ expected: Set<String>, directoryFD: Int32, allowFinderViewFile: Bool = false) throws {
        let actual = try entryNames(directoryFD)
        // macOS creates AppleDouble companions on exFAT. A matching name
        // alone is insufficient: classify its bounded contents through a
        // descriptor opened relative to our pinned public history.
        guard expected.isSubset(of: actual) else { throw GenerationError.existingHistory }
        for companion in actual.subtracting(expected) {
            if allowFinderViewFile && companion == ".DS_Store" {
                let fd = openat(directoryFD, companion, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw GenerationError.existingHistory }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                    throw GenerationError.existingHistory
                }
                do {
                    guard try FinderMetadataSelection.isFinderViewFile(fd: fd, size: Int64(info.st_size)) else {
                        throw GenerationError.existingHistory
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw GenerationError.existingHistory
                }
                continue
            }
            guard companion.hasPrefix("._"), expected.contains(String(companion.dropFirst(2))) else {
                throw GenerationError.existingHistory
            }
            let fd = openat(directoryFD, companion, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw GenerationError.existingHistory }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size >= 26 else { throw GenerationError.existingHistory }
            let valid: Bool
            do {
                valid = try AppleDoubleSelection.isMetadataOnlyCompanion(fd: fd, size: Int64(info.st_size))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw GenerationError.existingHistory
            }
            guard valid else { throw GenerationError.existingHistory }
        }
    }

    private static func synchronizeDirectory(_ fd: Int32) throws {
        guard fsync(fd) == 0 else { throw posixError() }
    }

    private static func requireWrittenFile(_ expected: Data, name: String, directoryFD: Int32) throws {
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw GenerationError.existingHistory }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_size == Int64(expected.count) else { throw GenerationError.existingHistory }
        var offset = 0
        while offset < expected.count {
            try Task.checkCancellation()
            let count = min(64 * 1024, expected.count - offset)
            let chunk = try autoreleasepool { try handle.read(upToCount: count) ?? Data() }
            guard !chunk.isEmpty,
                  chunk.elementsEqual(expected[offset..<(offset + chunk.count)]) else {
                throw GenerationError.existingHistory
            }
            offset += chunk.count
        }
        var named = stat()
        guard fstatat(directoryFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == opened.st_dev, named.st_ino == opened.st_ino,
              named.st_size == opened.st_size,
              (named.st_mode & S_IFMT) == S_IFREG else { throw GenerationError.existingHistory }
    }

    private static func openFile(parts: [String], rootFD: Int32) throws -> Int32 {
        var directoryFD = dup(rootFD)
        guard directoryFD >= 0 else { throw posixError() }
        defer { close(directoryFD) }
        for component in parts.dropLast() {
            let next = openat(directoryFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw posixError() }
            close(directoryFD)
            directoryFD = next
        }
        let fd = openat(directoryFD, parts.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw posixError() }
        var identity = stat()
        guard fstat(fd, &identity) == 0, (identity.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw GenerationError.unsupportedFile(parts.joined(separator: "/"))
        }
        return fd
    }

    private static func write(_ data: Data, name: String, directoryFD: Int32, durable: Bool = false,
                              created: ((stat) -> Void)? = nil) throws {
        let fd = openat(directoryFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        // Even a partly written file is known to be the one made here.
        defer {
            var info = stat()
            if fstat(fd, &info) == 0 { created?(info) }
        }
        try handle.write(contentsOf: data)
        if durable {
            try PinnedDestinationDirectory.flushToMedium(fd)
        } else {
            try handle.synchronize()
        }
    }

    private struct CardHistory {
        let snapshot: ASCMHLChainValidator.Snapshot
        /// What the card's own generations hold about each file.
        let recorded: [String: ASCMHLRecordedFile]
        /// What generations added to this backup since hold.
        let added: [String: ASCMHLRecordedFile]
        /// The files the last of those lists; nil when there are none.
        let latest: Set<String>?

        func latestAdded(listing paths: Set<String>) -> String? { latest == paths ? snapshot.names.last : nil }
    }

    /// The files a history lists: everything but the history itself.
    static func listed(_ files: [VerifiedFile]) -> [VerifiedFile] {
        files.contains { $0.relativePath == "ascmhl/ascmhl_chain.xml" }
            ? files.filter { !$0.relativePath.hasPrefix("ascmhl/") } : files
    }

    /// Nil when the destination has no history. A history is only extended
    /// when it is the one at the top of the copy, its chain is intact, and this
    /// run copied and verified the card's part of it.
    private static func cardHistory(_ root: URL, files: [VerifiedFile]) throws -> CardHistory? {
        let copied = files.filter { $0.relativePath.hasPrefix("ascmhl/") }
        guard !copied.isEmpty else { return try earlierHistory(root, listing: Set(files.map(\.relativePath))) }
        let directory = root.appendingPathComponent("ascmhl", isDirectory: true)
        try rejectExistingHistory(root, except: directory)
        guard let chain = copied.first(where: { $0.relativePath == "ascmhl/ascmhl_chain.xml" }) else { throw GenerationError.existingHistory }
        do {
            // A file that came from the card is never a leftover of this backup.
            try removeUnfinishedEntries(in: directory, keeping: Set(copied.map { $0.relativePath.lowercased() }))
            let snapshot = try ASCMHLChainValidator.validate(directory: directory)
            guard try publicationIsSettled(snapshot) else { throw GenerationError.existingHistory }
            let cardChain: Data
            let handle = try FileHandle(forReadingFrom: directory.appendingPathComponent("ascmhl_chain.xml"))
            defer { try? handle.close() }
            guard let identity = snapshot.evidence["ascmhl_chain.xml"],
                  let bytes = try ASCMHLExtension.bytes(handle, size: identity.size),
                  hex(SHA256.hash(data: bytes)) == identity.sha256 else { throw GenerationError.existingHistory }
            if identity.size == chain.size, identity.sha256 == chain.expectedSHA256.lowercased() {
                cardChain = bytes
            } else if let original = ASCMHLExtension.original(in: bytes, size: chain.size, sha256: chain.expectedSHA256) {
                cardChain = original
            } else { throw GenerationError.existingHistory }
            // The card's records must be this run's verified copies, not
            // merely files that happen to be in the folder.
            let verified = Dictionary(copied.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
            let cardItems = try ASCMHLChainValidator.items(in: cardChain)
            for item in cardItems {
                guard let file = verified["ascmhl/" + item.path], let evidence = snapshot.evidence[item.path],
                      file.size == evidence.size, file.expectedSHA256.lowercased() == evidence.sha256 else {
                    throw GenerationError.existingHistory
                }
            }
            let generations = try SavedChecksumCheck.recordedFiles(in: snapshot, root: root)
            let added = generations.dropFirst(cardItems.count)
            return CardHistory(snapshot: snapshot, recorded: merged(generations.prefix(cardItems.count)),
                               added: merged(added), latest: added.last.map { Set($0.map(\.path)) })
        } catch is SavedChecksumCheck.CheckError {
            throw GenerationError.existingHistory
        }
    }

    /// The record an earlier attempt wrote on this backup, when another backup
    /// then dropped out. It stands only if BitMatch wrote it, whole, for exactly
    /// these files; the caller still compares every checksum in it. Anything
    /// else in the way throws, and nothing is ever added to it.
    private static func earlierHistory(_ root: URL, listing paths: Set<String>) throws -> CardHistory? {
        let directory = root.appendingPathComponent("ascmhl", isDirectory: true)
        try rejectExistingHistory(root, except: directory)
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            guard errno == ENOENT else { throw posixError() }
            return nil
        }
        do {
            let snapshot = try ASCMHLChainValidator.validate(directory: directory)
            guard snapshot.names.count == 1, let name = snapshot.names.first, isInitialManifestName(name),
                  try publicationIsSettled(snapshot) else { throw GenerationError.existingHistory }
            // The chain has to be the exact bytes BitMatch writes for this manifest.
            let manifest = try ClassicMHLFile(url: directory.appendingPathComponent(name)).boundedData(maxBytes: EvidenceReader.maxReportBytes)
            guard let text = String(data: manifest, encoding: .utf8), !text.contains("<!--"), !text.contains("<![CDATA["),
                  let tool = text.range(of: "<tool"), let end = text.range(of: ">\n", range: tool.lowerBound..<text.endIndex),
                  text[tool.lowerBound..<end.upperBound].hasSuffix("\">BitMatch</tool>\n"),
                  hex(SHA256.hash(data: manifest)) == snapshot.evidence[name]?.sha256,
                  hex(SHA256.hash(data: Data(initialChain(name: name, manifest: manifest).utf8))) == snapshot.evidence[chainName]?.sha256
            else { throw GenerationError.existingHistory }
            let files = try SavedChecksumCheck.recordedFiles(in: snapshot, root: root).flatMap { $0 }
            guard files.count == paths.count, Set(files.map(\.path)) == paths,
                  files.allSatisfy({ $0.size != nil && $0.digests.map(\.algorithm) == [.md5] }) else { throw GenerationError.existingHistory }
            return CardHistory(snapshot: snapshot, recorded: [:], added: merged([files]), latest: paths)
        } catch is SavedChecksumCheck.CheckError {
            throw GenerationError.existingHistory
        }
    }

    private static func merged(_ generations: ArraySlice<[SavedChecksumCheck.RecordedFile]>) -> [String: ASCMHLRecordedFile] {
        var result: [String: ASCMHLRecordedFile] = [:]
        for file in generations.joined() { result[file.path, default: .init()].add(size: file.size, digests: file.digests) }
        return result
    }

    /// A history this app wrote directly to a FAT or SMB drive also has to
    /// carry its completion record.
    private static func publicationIsSettled(_ snapshot: ASCMHLChainValidator.Snapshot) throws -> Bool {
        let status = snapshot.directory.appendingPathComponent(publicationStatusName)
        guard FileManager.default.fileExists(atPath: status.path)
                || snapshot.names.contains(where: isGeneratedFATManifestName) else { return true }
        return try publicationIsComplete(at: status)
    }

    private static let chainName = "ascmhl_chain.xml"
    private static let stagedChainPrefix = ".bitmatch-chain-", stagedManifestPrefix = ".bitmatch-mhl-"

    /// Adds one generation. The complete manifest and the longer chain are
    /// first written under private names, so whatever stops this, the card's
    /// chain is either untouched or finished, and the private chain shows a
    /// later run which files were BitMatch's own.
    private static func extend(_ existing: CardHistory, root: URL, rootFD: Int32, name: String, manifest: Data,
                               readHooks: ReadHooks?) throws -> ASCMHLChainExtension {
        let directory = existing.snapshot.directory
        let historyFD = openat(rootFD, "ascmhl", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard historyFD >= 0 else { throw posixError() }
        defer { close(historyFD) }
        try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
        guard let bytes = try boundedFile(chainName, directoryFD: historyFD, maxBytes: ASCMHLChainValidator.maxChainBytes),
              hex(SHA256.hash(data: bytes)) == existing.snapshot.evidence[chainName]?.sha256,
              manifest.count <= EvidenceReader.maxReportBytes,
              let chain = ASCMHLExtension.adding(name, c4: c4(manifest), to: bytes) else { throw GenerationError.existingHistory }
        let id = UUID().uuidString
        let stagedManifest = stagedManifestPrefix + id, stagedChain = stagedChainPrefix + id
        var written: [String: stat] = [:]
        var mayBeReplaced = false
        do {
            // The chain goes first. It is what shows a later run whose the rest is.
            try write(chain, name: stagedChain, directoryFD: historyFD, durable: true) { written[stagedChain] = $0 }
            try write(manifest, name: stagedManifest, directoryFD: historyFD, durable: true) { written[stagedManifest] = $0 }
            try synchronizeDirectory(historyFD)
            try requireWrittenFile(manifest, name: stagedManifest, directoryFD: historyFD)
            try requireWrittenFile(chain, name: stagedChain, directoryFD: historyFD)
            try readHooks?.didStageEntry?()
            try renameWithoutReplacing(stagedManifest, to: name, directoryFD: historyFD)
            written[name] = written.removeValue(forKey: stagedManifest)
            try synchronizeDirectory(historyFD)
            try requireWrittenFile(manifest, name: name, directoryFD: historyFD)
            try readHooks?.beforeReplacingChain?()
            try Task.checkCancellation()
            try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
            guard let staged = written[stagedChain] else { throw GenerationError.existingHistory }
            mayBeReplaced = true
            try replaceChain(with: stagedChain, staged: staged, new: chain, old: bytes, directoryFD: historyFD) {
                try requireWrittenFile(manifest, name: name, directoryFD: historyFD)
            }
            try readHooks?.didReplaceChain?()
        } catch {
            // Never take back a manifest the chain in place already lists, nor
            // when a failing drive no longer shows which chain is in place.
            let inPlace = try? boundedFile(chainName, directoryFD: historyFD, maxBytes: ASCMHLChainValidator.maxChainBytes)
            if inPlace.map({ $0.range(of: Data(name.utf8)) == nil }) ?? !mayBeReplaced {
                // Last the staged chain, so stopping here is recognized too.
                for (name, info) in written where name != stagedChain { removeOwnFile(name, info, directoryFD: historyFD) }
                if let info = written[stagedChain] { removeOwnFile(stagedChain, info, directoryFD: historyFD) }
                try? synchronizeDirectory(historyFD)
            }
            throw error
        }
        try requireCurrentHistory(rootFD: rootFD, historyFD: historyFD)
        let finished = try ASCMHLChainValidator.validate(directory: directory)
        guard finished.names == existing.snapshot.names + [name],
              existing.snapshot.evidence.allSatisfy({ $0.key == chainName || finished.evidence[$0.key] == $0.value }),
              finished.evidence[chainName]?.sha256 == hex(SHA256.hash(data: chain)) else { throw GenerationError.existingHistory }
        return try chainExtension(finished, root: root, rootFD: rootFD)
    }

    /// The files a validated history has now, as this run's own change.
    private static func chainExtension(_ snapshot: ASCMHLChainValidator.Snapshot, root: URL, rootFD: Int32) throws -> ASCMHLChainExtension {
        guard let name = snapshot.names.last, let chain = snapshot.evidence[chainName] else { throw GenerationError.existingHistory }
        func identity(_ name: String) throws -> VerifiedFileIdentity {
            var info = stat()
            guard fstatat(rootFD, "ascmhl/" + name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  let evidence = snapshot.evidence[name], evidence.inode == UInt64(info.st_ino), evidence.device == info.st_dev,
                  evidence.size == info.st_size, evidence.changeSeconds == Int64(info.st_ctimespec.tv_sec),
                  evidence.changeNanoseconds == Int64(info.st_ctimespec.tv_nsec) else { throw GenerationError.existingHistory }
            return verifiedIdentity(from: info)
        }
        return ASCMHLChainExtension(
            root: root, identity: try identity(chainName), manifestPath: "ascmhl/" + name, manifestIdentity: try identity(name),
            statusIdentity: snapshot.evidence[publicationStatusName] == nil ? nil : try identity(publicationStatusName),
            published: ExtendedChainFile(size: chain.size, sha256: chain.sha256))
    }

    /// Puts the staged chain in place. Where the drive can exchange two names,
    /// the old chain is kept until it is shown to be the one that was read.
    private static func replaceChain(with stagedName: String, staged: stat, new: Data, old: Data, directoryFD: Int32,
                                     requireManifest: () throws -> Void) throws {
        guard isOwnFile(stagedName, staged, directoryFD: directoryFD) else { throw GenerationError.existingHistory }
        try requireWrittenFile(new, name: stagedName, directoryFD: directoryFD)
        try requireManifest()
        try requireWrittenFile(old, name: chainName, directoryFD: directoryFD)
        func exchange() -> Int32 { renameatx_np(directoryFD, stagedName, directoryFD, chainName, UInt32(RENAME_SWAP)) }
        if canExchangeNames(directoryFD) {
            guard exchange() == 0 else { throw posixError() }
            var displaced = stat()
            do {
                try requireWrittenFile(new, name: chainName, directoryFD: directoryFD)
                try requireWrittenFile(old, name: stagedName, directoryFD: directoryFD)
                try requireManifest()
                guard fstatat(directoryFD, stagedName, &displaced, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            } catch {
                _ = exchange()
                throw error
            }
            try synchronizeDirectory(directoryFD)
            removeOwnFile(stagedName, displaced, directoryFD: directoryFD)
        } else {
            // FAT and some network drives have no exchange. The longer chain
            // holds every byte of the old one checked just above. Another
            // program replacing that file in this instant cannot be ruled out.
            guard renameat(directoryFD, stagedName, directoryFD, chainName) == 0 else { throw posixError() }
        }
        try synchronizeDirectory(directoryFD)
    }

    /// Ask the drive first: on FAT32, macOS answers an exchange with success
    /// and does a plain rename instead.
    private static func canExchangeNames(_ directoryFD: Int32) -> Bool {
        struct Reply {
            var length: UInt32 = 0
            var capabilities = vol_capabilities_attr_t()
        }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var reply = Reply()
        guard fgetattrlist(directoryFD, &request, &reply, MemoryLayout<Reply>.size, 0) == 0 else { return false }
        let bit = UInt32(VOL_CAP_INT_RENAME_SWAP)
        // Index 1 holds what the volume's interface can do.
        return reply.capabilities.capabilities.1 & reply.capabilities.valid.1 & bit != 0
    }

    private static func renameWithoutReplacing(_ old: String, to new: String, directoryFD: Int32) throws {
        if renameatx_np(directoryFD, old, directoryFD, new, UInt32(RENAME_EXCL)) == 0 { return }
        guard [ENOTSUP, EOPNOTSUPP, EINVAL].contains(errno) else { throw posixError() }
        var info = stat()
        guard fstatat(directoryFD, new, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw GenerationError.existingHistory }
        guard renameat(directoryFD, old, directoryFD, new) == 0 else { throw posixError() }
    }

    private static func isOwnFile(_ name: String, _ expected: stat, directoryFD: Int32) -> Bool {
        var info = stat()
        return fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && (info.st_mode & S_IFMT) == S_IFREG
            && info.st_dev == expected.st_dev && info.st_ino == expected.st_ino && info.st_size == expected.st_size
    }

    private static func removeOwnFile(_ name: String, _ expected: stat, directoryFD: Int32) {
        if isOwnFile(name, expected, directoryFD: directoryFD) { unlinkat(directoryFD, name, 0) }
    }

    /// The one-time id in a staged chain's name; nil for any other name.
    private static func stagedID(_ name: String) -> String? {
        guard name.hasPrefix(stagedChainPrefix) else { return nil }
        let id = String(name.dropFirst(stagedChainPrefix.count))
        return UUID(uuidString: id)?.uuidString == id ? id : nil
    }

    /// The manifests of an entry an earlier run staged and did not finish.
    /// Nil unless the staged chain is exactly the current one plus entries
    /// under BitMatch's names, none of them listed already, and every such
    /// manifest in place has the checksum the staged chain gives it. That
    /// includes one still under its private name.
    private static func unfinishedManifests(stagedAs stagedName: String, directoryFD: Int32) throws -> [String: stat]? {
        let limit = ASCMHLChainValidator.maxChainBytes
        guard let id = stagedID(stagedName), let staged = try boundedFile(stagedName, directoryFD: directoryFD, maxBytes: limit),
              let current = try boundedFile(chainName, directoryFD: directoryFD, maxBytes: limit),
              ASCMHLExtension.original(in: staged, size: Int64(current.count), sha256: hex(SHA256.hash(data: current))) == current
        else { return nil }
        let listed = Set(try ASCMHLChainValidator.items(in: current).map { $0.path.lowercased() })
        var manifests: [String: stat] = [:]
        for item in try ASCMHLChainValidator.items(in: staged).dropFirst(listed.count) {
            guard item.path.dropFirst(4).hasPrefix("_BitMatch_"), item.path.hasSuffix(".mhl"), !item.path.contains("/"),
                  !listed.contains(item.path.lowercased()) else { return nil }
            var info = stat()
            let partner = stagedManifestPrefix + id
            if fstatat(directoryFD, partner, &info, AT_SYMLINK_NOFOLLOW) == 0,
               let manifest = try? boundedFile(partner, directoryFD: directoryFD, maxBytes: EvidenceReader.maxReportBytes),
               c4(manifest) == item.c4 { manifests[partner] = info }
            guard fstatat(directoryFD, item.path, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            guard let manifest = try boundedFile(item.path, directoryFD: directoryFD, maxBytes: EvidenceReader.maxReportBytes),
                  c4(manifest) == item.c4 else { return nil }
            manifests[item.path] = info
        }
        return manifests
    }

    /// Manifests an interrupted run left unlisted and proved to be BitMatch's.
    /// Copying the card again sets them aside until this run adds its entry.
    static func unfinishedManifests(in directory: URL) throws -> Set<String> {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        return Set(try entryNames(fd).flatMap { try unfinishedManifests(stagedAs: $0, directoryFD: fd)?.keys.filter { $0.hasSuffix(".mhl") } ?? [] })
    }

    /// Takes back what an earlier run was stopped in the middle of. The chain
    /// in place is never changed here, and anything not proved to be
    /// BitMatch's is left alone. This run then adds its entry as usual.
    private static func removeUnfinishedEntries(in directory: URL, keeping copied: Set<String>) throws {
        func isCopied(_ name: String) -> Bool { copied.contains("ascmhl/" + name.lowercased()) }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        for name in try entryNames(fd).sorted() where stagedID(name) != nil && !isCopied(name) {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if let manifests = try unfinishedManifests(stagedAs: name, directoryFD: fd) {
                for (manifest, info) in manifests where !isCopied(manifest) { removeOwnFile(manifest, info, directoryFD: fd) }
            } else {
                // Or the chain that was exchanged for the one in place, which
                // still holds every byte of it.
                guard let old = try boundedFile(name, directoryFD: fd, maxBytes: ASCMHLChainValidator.maxChainBytes),
                      let current = try boundedFile(chainName, directoryFD: fd, maxBytes: ASCMHLChainValidator.maxChainBytes),
                      ASCMHLExtension.original(in: current, size: Int64(old.count), sha256: hex(SHA256.hash(data: old))) == old else { continue }
            }
            try synchronizeDirectory(fd)
            removeOwnFile(name, info, directoryFD: fd)
        }
        try synchronizeDirectory(fd)
    }

    /// macOS keeps folders of its own at the top of a card. They change on
    /// their own and are never copied, so a record that lists them is ignored
    /// there and followed for everything else.
    static func isVolumeMetadata(_ path: String) -> Bool {
        guard let parts = PathContainment.validatedRelativeComponents(path), parts.count > 1 else { return false }
        return CardSource.skippedVolumeMetadataDirectories.contains(parts[0])
    }

    /// Files that Finder, Windows or Linux make for themselves. They come and
    /// go on their own, so they say nothing about the footage.
    static func isSystemFile(_ path: String) -> Bool {
        if FolderComparer.isFinderMetadata(path) { return true }
        let parts = path.lowercased().split(separator: "/")
        guard let name = parts.last, let top = parts.first else { return false }
        if name == "thumbs.db" || name == "desktop.ini" { return true }
        return parts.count > 1 && (top == "system volume information" || top == "$recycle.bin" || top.hasPrefix(".trash-"))
    }

    /// Which recorded files the card itself no longer has. The copy leaves some
    /// out, by the settings or by rule, so the card is asked and not the copy.
    private static func goneFromCard(_ paths: [String], card: URL) -> [String] {
        func isGone(_ path: String) -> Bool {
            var info = stat()
            guard lstat(card.appendingPathComponent(path).path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR }
            // A folder under the file's name is not the file.
            return (info.st_mode & S_IFMT) == S_IFDIR
        }
        // A backslash is how another system writes a folder. The card spells such
        // a path differently, so not finding it proves nothing.
        let gone = paths.filter { !isSystemFile($0) && !$0.utf8.contains(0x5C) && isGone($0) }
        // A card that was taken out meanwhile has not lost its files.
        return isGone("ascmhl/" + chainName) ? [] : gone
    }

    /// Why BitMatch cannot add to a card's own record.
    public struct RecordProblem: Equatable, Sendable {
        public let text: String
        /// Set when an intact record shows that the card itself lost or changed
        /// a file. That is so whether or not this run writes a record.
        public let cardConcern: String?
        /// Set when BitMatch can add to the record unless the settings leave
        /// one of these files out of the copy.
        public let onlyIfLeftOut: Set<String>?
        /// Set when the record uses something BitMatch does not support, so the
        /// card cannot be compared with it. That can be an entry for a file
        /// that failed its check.
        public let isUnsupported: Bool

        public init(text: String, cardConcern: String? = nil, onlyIfLeftOut: Set<String>? = nil, isUnsupported: Bool = false) {
            self.text = text
            self.cardConcern = cardConcern
            self.onlyIfLeftOut = onlyIfLeftOut
            self.isUnsupported = isUnsupported
        }
    }

    /// What the card's own record shows about the card, for every run and not
    /// only one that writes ASC MHL. Nil without a record that can be read.
    static func concernAboutCard(_ source: CardSource.SourceEnumeration) throws -> String? {
        guard let chain = source.files.first(where: { $0.relativePath == "ascmhl/" + chainName }) else { return nil }
        let card = chain.url.deletingLastPathComponent().deletingLastPathComponent()
        return try problemContinuingRecord(on: card, paths: source.files.map(\.relativePath))?.cardConcern
    }

    /// The folders with a record among these files, wherever they are.
    private static func recordFolders(in paths: [String]) -> Set<String> {
        Set(paths.compactMap { path -> String? in
            let parts = path.split(separator: "/")
            // Finder's own files may be left out of a copy, and are no record.
            guard let name = parts.last, name != ".DS_Store", !name.hasPrefix("._"),
                  let index = parts.dropLast().firstIndex(where: { $0.lowercased() == "ascmhl" }) else { return nil }
            return parts[...index].joined(separator: "/")
        })
    }

    /// Why a card's own record could not be continued, checked before copying.
    /// Nil when there is no record or BitMatch can add to it. Checksums are
    /// compared after the copy, from the backup.
    public static func problemContinuingRecord(on card: URL, paths: [String]) throws -> RecordProblem? {
        let histories = recordFolders(in: paths)
        guard let history = histories.first else { return nil }
        guard histories.count == 1, history == "ascmhl" else {
            return .init(text: "It is inside a folder, or there is more than one. BitMatch can add to a single record at the top of the card.")
        }
        do {
            let directory = card.appendingPathComponent("ascmhl", isDirectory: true)
            let snapshot = try ASCMHLChainValidator.validate(directory: directory)
            guard try publicationIsSettled(snapshot) else { return .init(text: "It is damaged or incomplete.") }
            let recorded = merged(try SavedChecksumCheck.recordedFiles(in: snapshot, root: card)[...]).filter { !isVolumeMetadata($0.key) }
            // What the record shows about the card comes first. It stays true
            // when BitMatch could not add to the record anyway.
            if let path = recorded.filter({ $0.value.contradictsItself && !isSystemFile($0.key) }).keys.min() {
                return .init(text: "It has two different entries for the same file: \(path).",
                             cardConcern: "The card’s earlier ASC MHL record has two different entries for \(path). Keep the card.")
            }
            let present = Set(paths)
            let absent = recorded.keys.filter { !present.contains($0) }.sorted()
            let gone = goneFromCard(absent, card: card)
            if let path = gone.first {
                return .init(text: gone.count == 1 ? "It lists a file the card no longer has: \(path)."
                                 : "It lists \(gone.count) files the card no longer has, starting with \(path).",
                             cardConcern: GenerationError.missingFromCard(path, count: gone.count).cardConcern)
            }
            let chain = try ClassicMHLFile(url: directory.appendingPathComponent(chainName))
                .boundedData(maxBytes: ASCMHLChainValidator.maxChainBytes)
            guard ASCMHLExtension.adding("0000_BitMatch_2026-01-01_000000Z.mhl", c4: c4(Data()), to: chain) != nil else {
                return .init(text: "It is written in a way BitMatch cannot add to.")
            }
            if let path = absent.first(where: { $0.utf8.contains(0x5C) }) {
                return .init(text: "It writes file paths in a way BitMatch can’t match: \(path).", isUnsupported: true)
            }
            if let path = absent.first {
                return .init(text: absent.count == 1 ? "It lists a file that will not be in the copy: \(path)."
                                 : "It lists \(absent.count) files that will not be in the copy, starting with \(path).")
            }
            let companions = Set(recorded.keys.filter { ($0 as NSString).lastPathComponent.hasPrefix("._") })
            return companions.isEmpty ? nil : .init(text: "It lists ._ files, which this copy leaves out.", onlyIfLeftOut: companions)
        } catch is CancellationError {
            throw CancellationError()
        } catch SavedChecksumCheck.CheckError.unsupportedEvidence {
            return .init(text: "It uses an ASC MHL feature BitMatch does not support yet.", isUnsupported: true)
        } catch {
            return .init(text: "It is damaged or incomplete.")
        }
    }

    private static func rejectExistingHistory(_ root: URL, except allowed: URL? = nil) throws {
        let fm = FileManager.default
        var ancestor = root
        while ancestor.path != "/" {
            let candidate = ancestor.appendingPathComponent("ascmhl")
            if candidate.path != allowed?.path, fm.fileExists(atPath: candidate.path) {
                throw GenerationError.existingHistory
            }
            ancestor.deleteLastPathComponent()
        }
        for entry in try CardSource.enumerateTree(base: root) {
            if entry.url.lastPathComponent.lowercased() == "ascmhl", allowed == nil || entry.relativePath != "ascmhl" {
                throw GenerationError.existingHistory
            }
        }
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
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

    /// C4 is the SHA-512 integer encoded in base 58, padded to 88 characters, prefixed c4.
    public static func c4(_ data: Data) -> String {
        c4(digest: SHA512.hash(data: data))
    }

    static let c4Alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

    static func c4(digest: SHA512.Digest) -> String {
        let alphabet = Array(c4Alphabet)
        var bytes = Array(digest)
        var output = ""
        while bytes.contains(where: { $0 != 0 }) {
            var remainder = 0
            for index in bytes.indices {
                let value = remainder * 256 + Int(bytes[index])
                bytes[index] = UInt8(value / 58)
                remainder = value % 58
            }
            output.insert(alphabet[remainder], at: output.startIndex)
        }
        return "c4" + String(repeating: "1", count: max(0, 88 - output.count)) + output
    }

    /// Keep user-entered context in the schema's existing free-text comment.
    /// Replace characters XML 1.0 cannot represent; never insert raw XML markup.
    /// This device's own name, read without the network. `ProcessInfo.hostName`
    /// looks the address up in DNS and can wait about 30 seconds for a reply.
    static func localHostName() -> String {
        var name = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&name, name.count - 1) == 0 else { return "unknown" }
        let value = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return value.isEmpty ? "unknown" : value
    }

    private static func creatorComment(extending: Bool, operatorName: String, notes: String) -> String {
        var parts = [extending
            ? "Generation added after an offload. Every file was checked against the transfer SHA-256 and, where the earlier record lists it, against that record. No directory hashes."
            : "Initial destination inventory. MD5 computed after checking destination bytes against the transfer SHA-256. Includes listed files only; no inherited history or directory hashes."]
        if let name = EvidenceWriter.normalizedNotes(operatorName) { parts.append("Operator: \(name)") }
        if let notes = EvidenceWriter.normalizedNotes(notes) { parts.append("Notes: \(notes)") }
        return String(String.UnicodeScalarView(parts.joined(separator: "\n").unicodeScalars.map { scalar in
            switch scalar.value {
            case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: scalar
            default: UnicodeScalar(0xFFFD)!
            }
        }))
    }

    /// XML readers turn a bare carriage return into a line feed, which would
    /// name another file. As a character reference it stays what it is.
    private static func escapePath(_ path: String) -> String {
        escape(path).replacingOccurrences(of: "\r", with: "&#13;")
    }

    private static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

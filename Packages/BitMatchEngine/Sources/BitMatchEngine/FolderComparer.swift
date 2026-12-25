// FolderComparer.swift - Compares two folders, file by file.
import CryptoKit
import Foundation
import Darwin

/// Compares two folder trees with the checks a verification mode asks for
/// (`CompareCheckPlan`). Runs off the main actor and stops at task
/// cancellation. `ComparisonCoordinator` is the app's wrapper around it.
public struct FolderComparer: Sendable {
    public let fileAccess: any FileAccess
    public let checksum: any ChecksumService
    private let stagingMarkerRead: @Sendable (URL) throws -> Data
    private let stagingRecords: [LocalTransferRecord]

    public init(fileAccess: any FileAccess, checksum: any ChecksumService, stagingRecords: [LocalTransferRecord] = []) {
        self.fileAccess = fileAccess
        self.checksum = checksum
        self.stagingRecords = stagingRecords
        self.stagingMarkerRead = { try PinnedReportFile.readContents($0, maximumSize: 16 * 1024 * 1024) }
    }

    init(fileAccess: any FileAccess, checksum: any ChecksumService,
         stagingMarkerRead: @escaping @Sendable (URL) throws -> Data) {
        self.fileAccess = fileAccess
        self.checksum = checksum
        self.stagingRecords = []
        self.stagingMarkerRead = stagingMarkerRead
    }

    /// Reports progress through `progress`, which is awaited so updates
    /// arrive in order and before the result.
    public func compare(
        left: URL,
        right: URL,
        verificationMode: VerificationMode,
        progress: @Sendable (OperationProgress) async -> Void
    ) async throws -> CompareStats {
        let run = TransferDiagnostics.runID ?? UUID()
        SharedLogger.comparisonEvent(.compareStarted, run: run, mode: verificationMode)
        do {
            let stats = try await compareContents(left: left, right: right,
                                                  verificationMode: verificationMode, run: run, progress: progress)
            SharedLogger.comparisonEvent(.compareFinished, run: run, outcome: .completed, stats: stats)
            return stats
        } catch {
            SharedLogger.transferError(error, run: run)
            SharedLogger.comparisonEvent(.compareFinished, run: run,
                                         outcome: error is CancellationError ? .cancelled : .failed)
            throw error
        }
    }

    private func compareContents(left: URL, right: URL, verificationMode: VerificationMode,
                                 run: UUID, progress: @Sendable (OperationProgress) async -> Void) async throws -> CompareStats {
        try Task.checkCancellation()
        let didStartLeftScope = fileAccess.startAccessing(url: left)
        let didStartRightScope = fileAccess.startAccessing(url: right)
        defer {
            if didStartLeftScope {
                fileAccess.stopAccessing(url: left)
            }
            if didStartRightScope {
                fileAccess.stopAccessing(url: right)
            }
        }

        let original = try await inventory(left: left, right: right, run: run)
        let common = original.common
        let sourceMap = original.source
        let destMap = original.destination
        let notCompared = original.notCompared

        var mismatched: Set<String> = []
        var hiddenDiffer: Set<String> = []
        var unreadable: Set<String> = []
        // One plan for engine and screen: Paranoid is byte-by-byte plus SHA-256.
        let plan = CompareCheckPlan.make(for: verificationMode)
        let totalCommon = common.count
        var processedCommon = 0
        SharedLogger.comparisonEvent(.comparePhase, run: run, phase: .checkingContents, checked: 0, total: totalCommon)

        await progress(OperationProgress(
            overallProgress: 0,
            currentFile: nil,
            filesProcessed: 0,
            totalFiles: totalCommon,
            currentStage: .verifying,
            speed: nil))

        var lastFile: String?
        for key in common {
            try Task.checkCancellation()
            guard let src = sourceMap[key], let dst = destMap[key] else { throw FoldersChanged() }

            var matches = false
            do {
                if src.size == dst.size {
                    matches = try await contentsMatch(src.url, dst.url, plan: plan)
                } else if ASCMHLExtension.isChain(key) {
                    // One side can be the card's record with BitMatch's entry added.
                    matches = try src.size < dst.size ? Self.isExtendedRecord(src, dst) : Self.isExtendedRecord(dst, src)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                // One bad file must not hide what the others show. Without
                // both folders, a drive is gone and the comparison ends.
                guard SavedChecksumCheck.isReachable(left), SavedChecksumCheck.isReachable(right) else {
                    throw SavedChecksumCheck.CheckError.unreadableMedia(key)
                }
                if !original.hasLostMetadata(key) { unreadable.insert(key) }
            }
            if !matches, !unreadable.contains(key) {
                // macOS rewrites and removes its own `._` files, so a changed one
                // is named but is not a difference. Any other is ordinary data.
                let isMacOSsOwn = try original.hasLostMetadata(key) || (Self.isMacMetadata(src) && Self.isMacMetadata(dst))
                if isMacOSsOwn { hiddenDiffer.insert(key) }
                else { mismatched.insert(key) }
            }
            try Task.checkCancellation()

            processedCommon += 1
            if processedCommon == 1 || processedCommon % 1000 == 0 || processedCommon == totalCommon {
                SharedLogger.comparisonEvent(.compareProgress, run: run, checked: processedCommon, total: totalCommon)
            }
            lastFile = key
            // Publish 100% only once the final inventory check has finished.
            if processedCommon == totalCommon { break }
            let overall = Double(processedCommon) / Double(totalCommon)
            await progress(OperationProgress(
                overallProgress: overall,
                currentFile: key,
                filesProcessed: processedCommon,
                totalFiles: totalCommon,
                currentStage: .verifying,
                speed: nil))
        }

        // A second clip may take minutes to read. A match for the first clip
        // is stale if either copy changed or a new clip arrived meanwhile.
        // Beside another tool's records the screen says all other files match.
        // That tool may add its record meanwhile, so the last look counts.
        var latest = original
        if mismatched.isEmpty, original.differsOnlyInRecords {
            let current = try await inventory(left: left, right: right, run: nil)
            guard let rewritten = try current.rewrittenMetadata(since: original) else { throw FoldersChanged() }
            // Nobody knows whether these still match, so they are named.
            hiddenDiffer.formUnion(rewritten.subtracting(unreadable))
            latest = current
        }
        let onlyInSource = latest.onlyInSource
        let onlyInDest = latest.onlyInDest
        try Task.checkCancellation()
        await progress(OperationProgress(
            overallProgress: 1, currentFile: lastFile, filesProcessed: processedCommon,
            totalFiles: totalCommon, currentStage: .verifying, speed: nil))

        let matched = common.subtracting(mismatched).subtracting(hiddenDiffer).subtracting(unreadable)
        try Task.checkCancellation()

        SharedLogger.info("Comparison complete", category: .transfer)
        SharedLogger.debug("Only in source: \(onlyInSource.count), Only in dest: \(onlyInDest.count), Common: \(matched.count), Mismatched: \(mismatched.count)", category: .transfer)

        return CompareStats(
            onlyInLeftCount: onlyInSource.count,
            onlyInRightCount: onlyInDest.count,
            commonCount: matched.count,
            mismatchedCount: mismatched.count,
            onlyInLeftPaths: onlyInSource.sorted(),
            onlyInRightPaths: onlyInDest.sorted(),
            mismatchedPaths: mismatched.sorted(),
            notComparedPaths: notCompared.sorted(),
            matchingPaths: matched.sorted(),
            hiddenOnlyInLeftPaths: latest.hiddenOnlyInSource.subtracting(common).sorted(),
            hiddenOnlyInRightPaths: latest.hiddenOnlyInDest.subtracting(common).sorted(),
            hiddenDifferPaths: hiddenDiffer.sorted(),
            unreadablePaths: unreadable.sorted()
        )
    }

    // MARK: - Private Helpers

    private static func isExtendedRecord(_ source: FileEntry, _ destination: FileEntry) throws -> Bool {
        let left = try FileHandle(forReadingFrom: source.url)
        defer { try? left.close() }
        guard let card = try ASCMHLExtension.bytes(left, size: source.size) else { return false }
        return try ASCMHLExtension.isIntact(at: destination.url, relativePath: "ascmhl/ascmhl_chain.xml", size: source.size,
                                            sha256: ASCMHLExtension.hex(SHA256.hash(data: card)))
    }

    /// Runs every check in `plan` and stops at the first one that fails.
    /// An empty plan (Quick) reads no contents and reports a match; the
    /// screen labels that "Sizes match, not verified".
    private func contentsMatch(_ source: URL, _ destination: URL, plan: CompareCheckPlan) async throws -> Bool {
        if plan.byteByByte {
            let identical = try await checksum.performByteComparison(
                sourceURL: source,
                destinationURL: destination,
                progressCallback: nil
            )
            if !identical { return false }
            try Task.checkCancellation()
        }
        for type in plan.checksums {
            let result = try await checksum.verifyFileIntegrity(
                sourceURL: source,
                destinationURL: destination,
                type: type,
                progressCallback: nil
            )
            if !result.matches { return false }
        }
        return true
    }

    /// Finder writes these into any folder it displays, so a card and its offload
    /// differ as soon as someone browses one of them (GitHub issue #8). The
    /// AppleDouble `._` sidecar also travels with real footage on FAT-family
    /// media, so a `._` name alone proves nothing: see `isMacMetadata`.
    public static func isFinderMetadata(_ relativePath: String) -> Bool {
        let name = (relativePath as NSString).lastPathComponent
        return name == ".DS_Store" || name == "Icon\r" || name.hasPrefix("._")
    }

    private static func isAppleDoubleName(_ relativePath: String) -> Bool {
        (relativePath as NSString).lastPathComponent.hasPrefix("._")
    }

    /// A Finder view file, or a `._` file proven to hold only what macOS keeps
    /// about the file beside it. Any other `._` file is ordinary data, and so
    /// is one whose resource fork holds something: that is part of the file.
    private static func isMacMetadata(_ file: FileEntry) throws -> Bool {
        guard isFinderMetadata(file.relativePath) else { return false }
        guard isAppleDoubleName(file.relativePath) else { return true }
        // macOS may have rewritten it since the folder was listed.
        var info = stat()
        guard lstat(file.url.path, &info) == 0 else { return false }
        let current = FileEntry(url: file.url, relativePath: file.relativePath, size: Int64(info.st_size))
        do { return try !AppleDoubleSelection.companions(in: [current], allowsResourceFork: false).isEmpty }
        catch is CancellationError { throw CancellationError() }
        catch { return false }
    }

    /// Checksum records BitMatch wrote at the root of a backup: its own ASC MHL
    /// entries, and the `.mhl` with its `.mhl.md5` from BitMatch 0.1.4. A record
    /// from a camera or another tool is not one of them.
    static func bitMatchRecords(in paths: Set<String>) -> Set<String> {
        var own = Set<String>(), chains = Set<String>()
        var hasOwnManifest = false, hasOtherManifest = false
        for path in paths {
            let parts = path.split(separator: "/").map(String.init)
            if parts.count == 2, parts[0].lowercased() == "ascmhl" {
                let name = parts[1]
                if name.range(of: #"^[0-9]{4}_BitMatch_.*\.mhl$"#, options: .regularExpression) != nil {
                    own.insert(path)
                    hasOwnManifest = true
                } else if name == ASCMHLGenerator.publicationStatusName || name.hasPrefix(".bitmatch-") {
                    own.insert(path)
                } else if name == "ascmhl_chain.xml" {
                    chains.insert(path)
                } else if name.lowercased().hasSuffix(".mhl"), !name.hasPrefix("._") {
                    hasOtherManifest = true
                }
            } else if parts.count == 1, paths.contains(path + ".md5"),
                      path.range(of: #"_[0-9]{8}_[0-9]{6}[^/]*\.mhl$"#, options: .regularExpression) != nil {
                own.formUnion([path, path + ".md5"])
            }
        }
        // The chain is BitMatch's only when it lists nobody else's entries.
        return hasOwnManifest && !hasOtherManifest ? own.union(chains) : own
    }

    /// A checksum record at the top of a folder, whichever tool wrote it.
    public static func isRootChecksumRecord(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/")
        guard let name = parts.last, !name.hasPrefix("._") else { return false }
        if parts.count == 2, parts[0] == "ascmhl" { return name.hasSuffix(".mhl") || name == "ascmhl_chain.xml" }
        return parts.count == 1 && (name.hasSuffix(".mhl") || name.hasSuffix(".mhl.md5"))
    }

    private struct FoldersChanged: LocalizedError {
        var errorDescription: String? {
            "A folder changed during comparison. Wait for changes to finish and compare again."
        }
    }

    private struct Inventory {
        let source: [String: FileEntry]
        let destination: [String: FileEntry]
        let common: Set<String>
        let onlyInSource: Set<String>
        let onlyInDest: Set<String>
        let notCompared: Set<String>
        let hiddenOnlyInSource: Set<String>
        let hiddenOnlyInDest: Set<String>
        /// The `._` files in `common` that were macOS's own on both sides.
        let commonMetadata: Set<String>

        /// True for the same paths too.
        var differsOnlyInRecords: Bool {
            notCompared.isEmpty && onlyInSource.union(onlyInDest).allSatisfy(FolderComparer.isRootChecksumRecord)
        }

        /// True for a `._` file that was macOS's own on both sides and is gone
        /// from one of them since it was listed.
        func hasLostMetadata(_ path: String) -> Bool {
            guard commonMetadata.contains(path) else { return false }
            return [source[path], destination[path]].contains { file in
                var info = stat()
                guard let file else { return false }
                return lstat(file.url.path, &info) != 0 && errno == ENOENT
            }
        }

        /// Nil if anything changed since `earlier`, which differed only in
        /// records. Another tool may add or remove one at the top of a folder.
        /// macOS may also rewrite, add or remove its own `._` files at any time,
        /// so the compared ones that changed are returned instead.
        func rewrittenMetadata(since earlier: Self) throws -> Set<String>? {
            guard differsOnlyInRecords else { return nil }
            var rewritten = Set<String>()
            for path in common.union(earlier.common) {
                try Task.checkCancellation()
                if unchanged(source[path], earlier.source[path]),
                   unchanged(destination[path], earlier.destination[path]) { continue }
                guard !common.contains(path) || commonMetadata.contains(path),
                      !earlier.common.contains(path) || earlier.commonMetadata.contains(path) else { return nil }
                if earlier.common.contains(path) { rewritten.insert(path) }
            }
            return rewritten
        }

        private func unchanged(_ current: FileEntry?, _ old: FileEntry?) -> Bool {
            guard let current, let old else { return false }
            return current.relativePath.utf8.elementsEqual(old.relativePath.utf8)
                && current.size == old.size
                && (current.identity == old.identity || isSameEmptyFile(current.identity, old.identity))
        }

        /// See `VerifiedFileIdentity.isSameEmptyFile`.
        private func isSameEmptyFile(_ current: VerifiedFileIdentity?, _ old: VerifiedFileIdentity?) -> Bool {
            guard let current, let old else { return false }
            return current.isSameEmptyFile(as: old)
        }
    }

    private func inventory(left: URL, right: URL, run: UUID?) async throws -> Inventory {
        if let run { SharedLogger.comparisonEvent(.comparePhase, run: run, phase: .listingSource) }
        let (sourceMap, sourceUnsupported) = try await scan(left)
        try Task.checkCancellation()
        if let run { SharedLogger.comparisonEvent(.comparePhase, run: run, phase: .listingDestination) }
        let (destMap, destUnsupported) = try await scan(right)
        try Task.checkCancellation()
        let notCompared = Set(sourceUnsupported).union(destUnsupported)

        let sourceSet = Set(sourceMap.keys)
        let destSet = Set(destMap.keys)

        // Either box can hold the card, so both sides follow the same rules.
        var workingEntries = WorkingReportEntry(records: stagingRecords, markerRead: stagingMarkerRead)
        let (onlyInSource, hiddenOnlyInSource) = try extras(in: sourceMap, root: left, notIn: destSet, otherRoot: right,
                                                            workingEntries: &workingEntries)
        let (onlyInDest, hiddenOnlyInDest) = try extras(in: destMap, root: right, notIn: sourceSet, otherRoot: left,
                                                        workingEntries: &workingEntries)
        // Finder's view settings say nothing about the footage.
        let common = sourceSet.intersection(destSet).filter { !Self.isFinderMetadata($0) || Self.isAppleDoubleName($0) }

        let commonMetadata = try common.filter { path in
            try Task.checkCancellation()
            guard Self.isAppleDoubleName(path), let source = sourceMap[path], let destination = destMap[path] else { return false }
            return try Self.isMacMetadata(source) && Self.isMacMetadata(destination)
        }

        return Inventory(source: sourceMap, destination: destMap, common: common,
                         onlyInSource: onlyInSource, onlyInDest: onlyInDest, notCompared: notCompared,
                         hiddenOnlyInSource: hiddenOnlyInSource, hiddenOnlyInDest: hiddenOnlyInDest,
                         commonMetadata: commonMetadata)
    }

    /// The files only one folder has. macOS writes metadata into folders it
    /// shows (GitHub issue #8), and BitMatch adds records to a backup, so
    /// `hidden` ones are not a difference. The card may have held them too, so
    /// they are named. BitMatch's proven working files are in neither list.
    private func extras(in files: [String: FileEntry], root: URL, notIn others: Set<String>, otherRoot: URL,
                        workingEntries: inout WorkingReportEntry) throws -> (differences: Set<String>, hidden: Set<String>) {
        var differences = Set<String>(), hidden = Set<String>()
        let ownRecords = Self.bitMatchRecords(in: Set(files.keys))
        for (path, file) in files where !others.contains(path) {
            try Task.checkCancellation()
            let insideStaging = workingEntries.isOwnedStagingDescendant(path: path, root: root)
            if workingEntries.isWorkingFile(path: path, root: root) { continue }
            #if canImport(Darwin)
            if !insideStaging, TransferStatusMarker.validatedStatus(at: file.url, relativePath: path) != nil { continue }
            #endif
            if try Self.isMacMetadata(file) || (!insideStaging && ownRecords.contains(path)) { hidden.insert(path) }
            else { differences.insert(path) }
        }
        for (path, isDirectory) in try workingEntries.nonFileStagingEntries(files: files.values.map(\.url), root: root) {
            var otherInfo = stat()
            if isDirectory, lstat(otherRoot.appendingPathComponent(path).path, &otherInfo) == 0,
               (otherInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) { continue }
            differences.insert(path)
        }
        return (differences, hidden)
    }

    private func scan(_ base: URL) async throws -> ([String: FileEntry], [String]) {
        let files: [FileEntry]
        let unsupported: [String]
        if let inventory = try await fileAccess.comparisonInventory(from: base) {
            files = inventory.files
            unsupported = inventory.unsupported.map(\.relativePath)
        } else {
            let resolver = RelativePathResolver(base: base)
            files = try await fileAccess.getFileList(from: base).map { file in
                try Task.checkCancellation()
                return try FileEntry(url: file, relativePath: resolver.resolve(file), size: fileAccess.getFileSize(for: file))
            }
            unsupported = try await fileAccess.getUnsupportedEntries(from: base)
        }
        var map = [String: FileEntry]()
        map.reserveCapacity(files.count)
        for file in files {
            try Task.checkCancellation()
            // Different Unicode spellings can collapse to a single Swift key.
            guard map.updateValue(file, forKey: file.relativePath) == nil else {
                throw FileOperationError.unsafeOperation("Multiple entries compare as the same filename: " + file.relativePath)
            }
        }
        return (map, unsupported)
    }
}

/// Working reports are ignored only when one folder alone has them. A name alone never
/// establishes ownership of a staging directory. Without History records, only
/// the validated owner marker is suppressed inside staging.
struct WorkingReportEntry {
    private var ownership: [URL: Bool] = [:]
    private var withdrawnOwnership: [String: Bool] = [:]
    private let markerRead: (URL) throws -> Data
    private let records: [LocalTransferRecord]

    init(records: [LocalTransferRecord] = [], markerRead: @escaping (URL) throws -> Data = { try PinnedReportFile.readContents($0, maximumSize: 16 * 1024 * 1024) }) {
        self.markerRead = markerRead
        self.records = records
    }

    static func isWorkingFile(path: String, root: URL) -> Bool {
        var entries = WorkingReportEntry()
        return entries.isWorkingFile(path: path, root: root)
    }

    mutating func isWorkingFile(path: String, root: URL) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return false }
        let name = parts[parts.count - 1]
        if parts[parts.count - 2] == "Reports", ReportName.withdrawnReport(name) != nil {
            let idText = String(name.dropFirst(".unsettled-".count).prefix(36))
            guard let id = UUID(uuidString: idText) else { return false }
            let folder = parts.dropLast().reduce(root) { $0.appendingPathComponent($1) }.standardizedFileURL
            guard let report = ReportName.withdrawnReport(name) else { return false }
            let stem: String
            if report.hasSuffix(".txt"), let dot = report.dropLast(4).lastIndex(of: ".") {
                stem = String(report[..<dot])
            } else {
                stem = (report as NSString).deletingPathExtension
            }
            let key = folder.path + "/" + id.uuidString + "/" + stem
            if let cached = withdrawnOwnership[key] { return cached }
            let prefix = ".unsettled-" + id.uuidString + "-"
            let owned = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { candidate in
                guard candidate.hasPrefix(prefix),
                      let json = ReportName.withdrawnReport(candidate), json == stem + ".json" else { return false }
                let url = folder.appendingPathComponent(candidate)
                var info = stat()
                guard lstat(url.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                      let data = try? markerRead(url),
                      let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let raw = object["jobId"] as? String, UUID(uuidString: raw) == id else { return false }
                return true
            }
            withdrawnOwnership[key] = owned
            return owned
        }
        // Only immediate reports with a matching recorded digest and the marker are ours.
        guard let index = ownedStagingIndex(path: path, root: root), index + 2 == parts.count else { return false }
        let directoryName = parts[index]
        let text = String(directoryName.dropFirst(".bitmatch-staging-".count).prefix(36))
        guard let id = UUID(uuidString: text) else { return false }
        let entry = parts[index + 1]
        if entry == TransferJournal.stagingOwnerMarker { return true }
        let report = entry.hasPrefix("backup-") ? String(entry.dropFirst(7)) : entry
        guard ReportName.withdrawnReport(ReportName.withdrawnName(report: report, recordID: id)) == report,
              let record = records.first(where: { $0.id == id }) else { return false }
        let directory = parts[...index].reduce(root) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard let stageRelative = TransferJournal.reportRelativePath(directory.path, root: root),
              let pinned = try? PinnedReportFile(url: directory.appendingPathComponent(entry)) else { return false }
        let publicURL = directory.deletingLastPathComponent().appendingPathComponent(report).standardizedFileURL
        guard let reportRelative = TransferJournal.reportRelativePath(publicURL.path, root: root) else { return false }
        let facts = (record.intendedReportFileFacts ?? []) + (record.reportFileFacts ?? [])
        if (record.reportStagingPaths ?? []).contains(where: { URL(fileURLWithPath: $0).standardizedFileURL == directory }),
           facts.contains(where: { URL(fileURLWithPath: $0.path).standardizedFileURL == publicURL && $0.sha256 == pinned.sha256 }) {
            return true
        }
        let roots = (record.runDestinationURLs ?? []) + record.destinations.map(\.url)
        return roots.contains { recordedRoot in
            (record.reportStagingPaths ?? []).contains {
                TransferJournal.reportRelativePath($0, root: recordedRoot) == stageRelative
            } && facts.contains {
                TransferJournal.reportRelativePath($0.path, root: recordedRoot) == reportRelative && $0.sha256 == pinned.sha256
            }
        }
    }

    /// The usual file listing omits directories and special entries. They
    /// remain visible when they occur inside an owned staging directory.
    mutating func nonFileStagingEntries(files: [URL], root: URL) throws -> [String: Bool] {
        let resolver = RelativePathResolver(base: root)
        var result: [String: Bool] = [:]
        for file in files where file.lastPathComponent == TransferJournal.stagingOwnerMarker {
            let markerPath = try resolver.resolve(file)
            guard isWorkingFile(path: markerPath, root: root) else { continue }
            let directory = file.deletingLastPathComponent()
            let prefix = String(markerPath.dropLast(TransferJournal.stagingOwnerMarker.count + 1))
            for entry in try CardSource.enumerateTree(base: directory, includeVolumeMetadataDirectories: true) {
                switch entry.kind {
                case .directory: result[prefix + "/" + entry.relativePath] = true
                case .unsupported: result[prefix + "/" + entry.relativePath] = false
                case .regularFile: break
                }
            }
        }
        return result
    }

    mutating func isOwnedStagingDescendant(path: String, root: URL) -> Bool {
        ownedStagingIndex(path: path, root: root) != nil
    }

    private mutating func ownedStagingIndex(path: String, root: URL) -> Int? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3 else { return nil }
        for index in 1..<(parts.count - 1) where parts[index - 1] == "Reports" {
            let prefix = ".bitmatch-staging-"
            let name = parts[index]
            guard name.hasPrefix(prefix) else { continue }
            let remainder = String(name.dropFirst(prefix.count))
            guard remainder.count >= 36 else { continue }
            let text = String(remainder.prefix(36))
            guard let id = UUID(uuidString: text), id.uuidString == text,
                  TransferJournal.isStagingName(name, recordID: id) else { continue }
            let directory = parts[...index].reduce(root) { $0.appendingPathComponent($1) }.standardizedFileURL
            let owned: Bool
            if let cached = ownership[directory] { owned = cached }
            else {
                owned = TransferJournal.ownsStagingDirectory(directory, recordID: id, markerRead: markerRead)
                ownership[directory] = owned
            }
            if owned { return index }
        }
        return nil
    }
}

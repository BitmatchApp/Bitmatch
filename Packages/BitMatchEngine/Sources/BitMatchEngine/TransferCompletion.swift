// TransferCompletion.swift - What a finished copy run means.
import Foundation
import Synchronization

/// The engine's decisions once the pipeline returns: one result row per file
/// per backup, which backups get an ASC MHL history, and the verdict. The
/// app's `CopyVerifyExecutor` runs these and owns progress, timing and the
/// project lifecycle.
public enum TransferCompletion: Sendable {
    // MARK: - Rows

    public static func row(from result: FileOperationResult, destinationRoots: [URL]) -> ResultRow {
        var row = ResultRow(
            path: result.sourceURL.path,
            status: result.statusDescription,
            size: result.fileSize,
            checksum: result.skippedFinderMetadata || result.verificationResult?.sourceChecksum.isEmpty == true
                ? nil : result.verificationResult?.sourceChecksum,
            destination: destinationLabel(for: result.destinationURL, roots: destinationRoots),
            destinationPath: result.destinationURL.path,
            clipIntegrity: result.clipIntegrity,
            wasReused: result.wasReused,
            failedOutputMarking: result.failedOutputMarking,
            recopyOutcome: result.recopyOutcome,
            failureReason: result.failureReason,
            failureDetail: result.failureDetail,
            recordedChecksumBeforeFailure: result.success ? nil : result.recordedChecksumBeforeFailure
        )
        row.published = result.verificationResult?.published
        return row
    }

    public static func rows(from operation: FileOperation) -> [ResultRow] {
        operation.results.map { row(from: $0, destinationRoots: operation.destinationURLs) }
    }

    /// The backup a written file belongs to, as reports name it: the drive
    /// under /Volumes, otherwise the chosen backup folder. `/var` and
    /// `/private/var` spellings agree (see `ResultPathMatch`).
    public static func destinationLabel(for file: URL, roots: [URL]) -> String {
        let filePath = ResultPathMatch.comparablePath(file.path)
        let root = roots
            .map { URL(fileURLWithPath: ResultPathMatch.comparablePath($0.path)) }
            .filter { filePath == $0.path || ResultPathMatch.relativePath(filePath, under: $0.path) != nil }
            .max { $0.path.count < $1.path.count }
        let comps = (root ?? file).pathComponents
        if comps.count >= 3, comps[1] == "Volumes" { return comps[2] }
        return root?.lastPathComponent ?? file.deletingLastPathComponent().lastPathComponent
    }

    /// One label per destination, each distinct within the list. A backup
    /// whose `destinationLabel` (its volume) no other shares keeps it; a
    /// group that shares one adds its trailing path components, one at a
    /// time, until no two read alike: "RAID/ProjectA/Backup", "RAID/ProjectB/Backup".
    static func distinctDestinationLabels(for destinations: [URL]) -> [String] {
        let bases = destinations.map { destinationLabel(for: $0, roots: [$0]) }
        var labels = bases
        for base in Set(bases) {
            let group = bases.indices.filter { bases[$0] == base }
            guard group.count > 1 else { continue }
            // The components after the base: below the volume for /Volumes
            // paths, otherwise the folders above the named last component.
            let tails: [[String]] = group.map { index in
                let comps = destinations[index].standardizedFileURL.pathComponents
                if comps.count >= 3, comps[1] == "Volumes", comps[2] == base {
                    return Array(comps.dropFirst(3))
                }
                return Array(comps.dropFirst().dropLast())
            }
            let isVolume = group.map { index -> Bool in
                let comps = destinations[index].standardizedFileURL.pathComponents
                return comps.count >= 3 && comps[1] == "Volumes" && comps[2] == base
            }
            let longest = tails.map(\.count).max() ?? 0
            for depth in 1...max(1, longest) {
                let candidates = group.indices.map { position -> String in
                    let part = tails[position].suffix(depth)
                    guard !part.isEmpty else { return base }
                    return isVolume[position]
                        ? ([base] + part).joined(separator: "/")
                        : (part + [base]).joined(separator: "/")
                }
                for (position, index) in group.enumerated() { labels[index] = candidates[position] }
                if Set(candidates).count == candidates.count { break }
            }
        }
        return labels
    }

    // MARK: - Finder view files

    /// The one rule for skipped Finder view files (`.DS_Store`): every site
    /// that lets a skip stand in for a copy asks this. True only when every
    /// skipped row's path is in the engine-proven set (relative to `source`),
    /// each proven path has exactly one skipped row on every destination, at
    /// its own place under that backup's root, and no skipped row falls
    /// outside the set. Status text alone never counts: a skipped row with no
    /// proof, a missing or duplicate row, or a proven path whose rows the
    /// final gate turned into failures all answer false. Every proven path
    /// must also be in `sourceFiles`, the card's complete manifest; a caller
    /// with no manifest (nil) cannot prove any skip. With no proven set and
    /// no skipped row there is nothing to prove, so true.
    ///
    /// Paths are compared in the symlink-resolved form coverage uses: the
    /// engine's rows and manifest carry the resolved card path, while
    /// `source` may be spelled through a symlinked folder.
    public static func finderMetadataSkipsProven(
        rows: [ResultRow], provenPaths: [String]?, sourceFiles: [URL]?,
        destinations: [URL], source: URL, settings: CameraLabelSettings,
        savedRowSource: URL? = nil
    ) -> Bool {
        let skipped = rows.filter(\.isSkippedFinderMetadata)
        guard let provenPaths, !provenPaths.isEmpty else { return skipped.isEmpty }
        guard !destinations.isEmpty, let sourceFiles else { return false }
        // Only `.DS_Store` and `._.DS_Store` entries can be proven, so only they are resolved.
        var folders = CanonicalFolders()
        let sourcePath = savedRowSource.map { PathContainment.comparablePath($0.path) } ?? canonicalPath(source)
        // Allow equivalent spellings of the card root. Below it, keep Swift's
        // canonical duplicate check AND require the recorded bytes to agree.
        var manifest = Set<String>()
        for file in sourceFiles where FinderMetadataSelection.isFinderName(file.lastPathComponent) {
            let path = savedRowSource == nil ? folders.canonicalPath(file) : PathContainment.comparablePath(file.path)
            guard let relative = PathContainment.relativePath(path, under: sourcePath) else { continue }
            let entry = manifest.insert(relative)
            guard entry.inserted || entry.memberAfterInsert.utf8.elementsEqual(relative.utf8) else { return false }
        }
        var proven = Set<String>()
        for relative in provenPaths {
            guard let name = PathContainment.validatedRelativeComponents(relative)?.last,
                  FinderMetadataSelection.isFinderName(name),
                  let index = manifest.firstIndex(of: relative), manifest[index].utf8.elementsEqual(relative.utf8),
                  proven.insert(relative).inserted else { return false }
        }
        let components = SafetyValidator.destinationRootComponents(source: source, settings: settings)
        let roots = destinations.map {
            PathContainment.comparablePath(
                ([PathContainment.comparablePath($0.path)] + components).joined(separator: "/")
            )
        }
        guard Set(roots).count == roots.count else { return false }
        for first in roots.indices {
            for second in roots.indices where second > first {
                guard !PathContainment.isWithin(roots[first], root: roots[second]),
                      !PathContainment.isWithin(roots[second], root: roots[first]) else { return false }
            }
        }
        // Backup paths are compared as written: they are spelled from the
        // same destination URLs as `roots`.
        var skippedByDestination = Array(repeating: Set<String>(), count: roots.count)
        for row in skipped {
            let path = savedRowSource == nil
                ? folders.canonicalPath(URL(fileURLWithPath: row.path, isDirectory: false))
                : PathContainment.comparablePath(row.path)
            // File URL construction can decompose a name. Also compare the
            // row as recorded so URL conversion cannot repair a mismatch.
            guard let relative = PathContainment.relativePath(path, under: sourcePath),
                  PathContainment.hasRelativeSuffix(row.path, relative: relative),
                  let proof = proven.firstIndex(of: relative), proven[proof].utf8.elementsEqual(relative.utf8),
                  let destinationPath = row.destinationPath else { return false }
            let destination = PathContainment.comparablePath(destinationPath)
            let matching = roots.indices.filter {
                PathContainment.relativePath(destination, under: roots[$0])?.utf8.elementsEqual(relative.utf8) == true
            }
            guard matching.count == 1, let index = matching.first,
                  skippedByDestination[index].insert(relative).inserted else { return false }
        }
        return skippedByDestination.allSatisfy { $0 == proven }
    }

    /// Source paths (as rows spell them) of the Finder view files `operation`
    /// skipped at Start, including one the final gate later failed because
    /// it no longer was a Finder view file. None of them is a planned file:
    /// the plan was counted without them.
    public static func skippedAtStartSourcePaths(_ operation: FileOperation) -> Set<String> {
        guard let proven = operation.skippedFinderMetadataPaths, !proven.isEmpty else { return [] }
        let sourcePath = canonicalPath(operation.sourceURL)
        let paths = Set(proven.map { Data($0.utf8) })
        return Set(operation.results.lazy
            .filter { FinderMetadataSelection.isFinderName($0.sourceURL.lastPathComponent) && !$0.excludedAppleDouble }
            .filter {
                guard let relative = PathContainment.relativePath(canonicalPath($0.sourceURL), under: sourcePath) else { return false }
                return paths.contains(Data(relative.utf8))
            }
            .map(\.sourceURL.path))
    }

    /// "1 Finder view file (.DS_Store) skipped", "2 Finder view files (.DS_Store) skipped".
    private static func finderMetadataSkipDescription(_ count: Int) -> String {
        "\(count) Finder view \(count == 1 ? "file" : "files") (.DS_Store) skipped"
    }

    /// Only a proven skip can be described as Finder view state. For an
    /// unproven skip, count the rows and preserve the verdict's warning.
    public static func finderMetadataSkipSummary(results: [ResultRow], skipsProven: Bool) -> String? {
        let skipped = results.filter(\.isSkippedFinderMetadata)
        guard !skipped.isEmpty else { return nil }
        if skipsProven {
            return finderMetadataSkipSummary(Set(skipped.map(\.path)).count)
        }
        let count = skipped.count
        return "\(count) skipped \(count == 1 ? "row" : "rows") that did not reconcile with this run; \(finderMetadataSkipMismatch)"
    }

    static func finderMetadataSkipSummary(_ count: Int) -> String {
        finderMetadataSkipDescription(count) + ": not card content; Finder recreates them"
    }

    // MARK: - ASC MHL

    private struct CoverageEntry: Sendable {
        let source: URL
        let destination: URL?
        var failureReason: String? = nil
    }

    private struct DestinationCoverage: Sendable {
        let destination: URL
        let root: URL
        let entryIndices: [Int]
        /// Expected files with no counted row, including `notVerifiedCount`.
        let missingCount: Int
        /// Of `missingCount`, files that do have a row on this backup, one
        /// that did not verify (or, in Quick, did not copy).
        var notVerifiedCount = 0
        /// The one reason every such row gives, when they all give the same.
        var notVerifiedReason: ResultFailureReason? = nil
        let duplicateCount: Int
        let unexpectedCount: Int

        var isExact: Bool {
            missingCount == 0 && duplicateCount == 0 && unexpectedCount == 0
        }
    }

    private struct CoverageAnalysis: Sendable {
        let destinations: [DestinationCoverage]
        let issues: [String]

        var isExact: Bool {
            !destinations.isEmpty && destinations.allSatisfy(\.isExact) && issues.isEmpty
        }
    }

    private static func coverageAnalysis(
        entries: [CoverageEntry],
        sourceFiles: [URL]?,
        destinations: [URL],
        source: URL,
        settings: CameraLabelSettings,
        notVerifiedEntries: [CoverageEntry] = []
    ) -> CoverageAnalysis {
        var destinationCoverage: [DestinationCoverage] = []
        var issues: [String] = []
        var assignedIndices = Set<Int>()
        // Resolving touches the file system and a card can hold 100k files,
        // so each folder is resolved once and each path once.
        var folders = CanonicalFolders()
        let expectedPaths = Set((sourceFiles ?? []).map { folders.canonicalPath($0) })
        let canonicalSources = entries.map { folders.canonicalPath($0.source) }
        let canonicalDestinations = entries.map { $0.destination.map { folders.canonicalPath($0) } }
        let notVerifiedSources = notVerifiedEntries.map { folders.canonicalPath($0.source) }
        let notVerifiedDestinations = notVerifiedEntries.map { $0.destination.map { folders.canonicalPath($0) } }
        // A file's place on a backup is the backup root plus its own path
        // inside the card, so each result is checked against exactly that.
        let sourcePath = canonicalPath(source)
        func relativeToSource(_ path: String) -> String? {
            PathContainment.relativePath(path, under: sourcePath)
        }
        let expectedRelativePaths = Set(expectedPaths.compactMap(relativeToSource))
        var rootsByIndex: [Int: Int] = [:]

        for destination in destinations {
            let root: URL
            do {
                root = try SafetyValidator.resolvedDestinationRootChecked(
                    source: source, destination: destination, settings: settings
                )
            } catch {
                issues.append("\(destination.lastPathComponent): result coverage could not be checked — \(error.localizedDescription)")
                continue
            }
            // Both sides are already comparable strings, so a prefix test on
            // whole components ("/Volumes/T7/" never matches "/Volumes/T70")
            // replaces isAncestor, which would resolve them again.
            let rootPath = canonicalPath(root)
            var indices: [Int] = []
            // A row counts for this backup only when its source is in the
            // manifest and its copy sits at the matching path under the root.
            var matchedCounts: [String: Int] = [:]
            var unexpectedCount = 0
            for index in entries.indices {
                guard let destinationPath = canonicalDestinations[index],
                      let output = PathContainment.relativePath(destinationPath, under: rootPath) else { continue }
                indices.append(index)
                assignedIndices.insert(index)
                rootsByIndex[index, default: 0] += 1
                guard expectedPaths.contains(canonicalSources[index]),
                      let relativeSource = relativeToSource(canonicalSources[index]),
                      output == relativeSource else {
                    unexpectedCount += 1
                    continue
                }
                matchedCounts[relativeSource, default: 0] += 1
            }
            let missingPaths = expectedRelativePaths.subtracting(matchedCounts.keys)
            let missingCount = missingPaths.count
                + (expectedPaths.count - expectedRelativePaths.count)
            let duplicateCount = matchedCounts.values.reduce(0) { $0 + max(0, $1 - 1) }
            // A missing file that has a row here, one that did not count, is
            // "not verified"; only a file with no row at all "has no result".
            var notVerifiedReasons: [String: [String?]] = [:]
            if !missingPaths.isEmpty {
                for index in notVerifiedEntries.indices {
                    guard let destinationPath = notVerifiedDestinations[index],
                          let relativeSource = relativeToSource(notVerifiedSources[index]),
                          missingPaths.contains(relativeSource),
                          PathContainment.relativePath(destinationPath, under: rootPath) == relativeSource else { continue }
                    notVerifiedReasons[relativeSource, default: []].append(notVerifiedEntries[index].failureReason)
                }
            }
            var item = DestinationCoverage(
                destination: destination,
                root: root,
                entryIndices: indices,
                missingCount: missingCount,
                duplicateCount: duplicateCount,
                unexpectedCount: unexpectedCount
            )
            item.notVerifiedCount = notVerifiedReasons.count
            let reasons = notVerifiedReasons.values.flatMap { $0 }
            if let first = reasons.first ?? nil, reasons.allSatisfy({ $0 == first }) {
                item.notVerifiedReason = ResultFailureReason(rawValue: first)
            }
            destinationCoverage.append(item)
        }

        if sourceFiles == nil {
            issues.append("The source manifest is unavailable")
        }
        // Backups are never nested (setup refuses it); if two roots still
        // claim the same result, the coverage cannot be trusted.
        if rootsByIndex.values.contains(where: { $0 > 1 }) {
            issues.append("Some results belong to more than one selected destination")
        }
        let unassignedCount = entries.indices.filter { !assignedIndices.contains($0) }.count
        if unassignedCount > 0 {
            issues.append(unassignedCount == 1
                ? "1 result does not belong to a selected destination"
                : "\(unassignedCount) results do not belong to a selected destination")
        }
        return CoverageAnalysis(destinations: destinationCoverage, issues: issues)
    }

    private static func canonicalPath(_ url: URL) -> String {
        ResultPathMatch.comparablePath(url.standardizedFileURL.resolvingSymlinksKeepingCase().path)
    }

    /// Resolves each folder once. Only the folder can hold a symlink here:
    /// the card manifest refuses symlinked files and copies are written as
    /// regular files, so the file name is appended as is.
    private struct CanonicalFolders {
        private var resolved: [String: (spelling: String, path: String)] = [:]

        /// The folder's comparable form is cached too: making a path
        /// comparable standardizes it, which checks the disk.
        mutating func canonicalPath(_ url: URL) -> String {
            let folder = url.deletingLastPathComponent().path
            let comparableFolder: String
            if let cached = resolved[folder], cached.spelling.utf8.elementsEqual(folder.utf8) {
                comparableFolder = cached.path
            } else {
                comparableFolder = ResultPathMatch.comparablePath(
                    URL(fileURLWithPath: folder).standardizedFileURL.resolvingSymlinksKeepingCase().path
                )
                resolved[folder] = (folder, comparableFolder)
            }
            let name = url.lastPathComponent
            return comparableFolder.hasSuffix("/") ? comparableFolder + name : comparableFolder + "/" + name
        }
    }

    /// `explainReasons` adds a backup's one shared reason in parentheses;
    /// the caller turns it off when its headline already says that reason.
    /// `skippedFinderMetadataCount` adds one line for proven skips, which are
    /// not issues; the caller passes it only when its headline does not
    /// already name them.
    private static func coverageIssues(_ coverage: CoverageAnalysis, notVerifiedWord: String = "not verified",
                                       explainReasons: Bool = true, skippedFinderMetadataCount: Int = 0) -> [String] {
        var issues = coverage.issues
        // The same distinct names the ASC MHL lines use: two backups on one
        // volume never both read as the volume.
        let labels = distinctDestinationLabels(for: coverage.destinations.map(\.destination))
        for (position, item) in coverage.destinations.enumerated() {
            let name = labels[position]
            if item.notVerifiedCount > 0 {
                var line = item.notVerifiedCount == 1
                    ? "\(name): 1 file \(notVerifiedWord)"
                    : "\(name): \(item.notVerifiedCount) files \(notVerifiedWord)"
                if explainReasons, let reason = item.notVerifiedReason {
                    line += " (\(reason.rowNote))"
                }
                issues.append(line)
            }
            let absentCount = item.missingCount - item.notVerifiedCount
            if absentCount > 0 {
                issues.append(absentCount == 1
                    ? "\(name): 1 file has no result"
                    : "\(name): \(absentCount) files have no result")
            }
            if item.duplicateCount > 0 {
                issues.append(item.duplicateCount == 1
                    ? "\(name): 1 file has duplicate results"
                    : "\(name): \(item.duplicateCount) files have duplicate results")
            }
            if item.unexpectedCount > 0 {
                issues.append(item.unexpectedCount == 1
                    ? "\(name): 1 result is not in the source manifest"
                    : "\(name): \(item.unexpectedCount) results are not in the source manifest")
            }
        }
        if skippedFinderMetadataCount > 0 {
            issues.append(finderMetadataSkipSummary(skippedFinderMetadataCount))
        }
        return issues
    }

    public struct ASCMHLJob: Sendable {
        public let root: URL
        public let files: [ASCMHLGenerator.VerifiedFile]
        /// The backup as summaries name it (its volume), from the selected destination.
        public let label: String
        /// Finder's own files this run was proved to have left on the card.
        var skippedFinderFiles: Set<String> = []

        /// The files the history lists, for progress.
        public var listedFiles: [ASCMHLGenerator.VerifiedFile] { ASCMHLGenerator.listed(files) }

        public init(root: URL, files: [ASCMHLGenerator.VerifiedFile], label: String? = nil) {
            self.root = root
            self.files = files
            self.label = label ?? TransferCompletion.destinationLabel(for: root, roots: [root])
        }
    }

    /// A history is written only for a backup whose every file verified
    /// with SHA-256; each other backup gets an issue saying why not.
    public static func ascmhlPlan(
        results: [FileOperationResult],
        sourceFiles: [URL]?,
        destinations: [URL],
        source: URL,
        settings: CameraLabelSettings,
        skippedFinderMetadataPaths: [String]? = nil
    ) -> (jobs: [ASCMHLJob], issues: [String]) {
        // A filtered inventory describes only selected, verified destination
        // contents. The report/history retain excluded rows and an unsafe
        // whole-card verdict; the history is never a whole-source assertion.
        // Entries BitMatch does not copy are failures for the verdict, not files
        // the history could describe.
        // Skipped Finder view files were never written, so they are left out
        // of the hashes too (no `<ignore>` element: the reference verifier
        // already ignores `.DS_Store`). Proven paths leave the expected files
        // only when the one predicate holds for the whole run; otherwise the
        // skipped files stay expected with no counted row, so no history is
        // written (a path the final gate failed answers false too).
        let skipsProven = finderMetadataSkipsProven(
            rows: results.map { row(from: $0, destinationRoots: destinations) },
            provenPaths: skippedFinderMetadataPaths, sourceFiles: sourceFiles,
            destinations: destinations, source: source, settings: settings
        )
        let skippedPaths = skipsProven ? Set(skippedFinderMetadataPaths ?? []) : []
        let results = results.filter {
            !$0.excludedAppleDouble && !$0.skippedFinderMetadata
                && $0.failureReason != ResultFailureReason.unsupportedSourceEntry.rawValue
        }
        let excludedPaths = Set(settings.excludedAppleDoublePaths ?? []).union(skippedPaths)
        let sourceFiles = sourceFiles.map { files in files.filter { !excludedPaths.contains($0.relativePath(to: source)) } }
        let entries = results.map { CoverageEntry(source: $0.sourceURL, destination: $0.destinationURL) }
        let coverage = coverageAnalysis(
            entries: entries, sourceFiles: sourceFiles, destinations: destinations,
            source: source, settings: settings
        )
        var jobs: [ASCMHLJob] = []
        var issues = coverage.issues.map { "ASC MHL not created — \($0)" }
        // Name the volume, not the folder two backups often share; backups
        // that would still read alike get just enough of their path.
        let labels = distinctDestinationLabels(for: coverage.destinations.map(\.destination))
        for (position, item) in coverage.destinations.enumerated() {
            let rows = item.entryIndices.map { results[$0] }
            let name = labels[position]
            guard sourceFiles != nil, item.isExact else {
                issues.append("ASC MHL not created on \(name) because verification is incomplete")
                continue
            }
            let notVerified = rows.filter { !($0.success && $0.verificationResult?.isValid == true) }.count
            let notSHA256 = rows.filter { $0.verificationResult?.checksumType != .sha256 }.count
            guard notVerified == 0, notSHA256 == 0 else {
                let count = notVerified > 0 ? notVerified : notSHA256
                let files = count == 1 ? "1 file" : "\(count) files"
                issues.append("ASC MHL not created on \(name): \(files) not verified\(notVerified > 0 ? "" : " with SHA-256")")
                continue
            }
            let canonicalRoot = item.root.standardizedFileURL.resolvingSymlinksKeepingCase()
            var job = ASCMHLJob(root: item.root, files: rows.map {
                let verification = $0.verificationResult
                return ASCMHLGenerator.VerifiedFile(
                    relativePath: $0.destinationURL.standardizedFileURL.resolvingSymlinksKeepingCase().relativePath(to: canonicalRoot),
                    size: $0.fileSize,
                    expectedSHA256: verification?.sourceDigests?.sha256
                        ?? verification?.sourceChecksum
                        ?? "",
                    verifiedSHA256: verification?.destinationDigests?.sha256,
                    verifiedMD5: verification?.destinationDigests?.md5,
                    destinationReadIdentity: verification?.destinationReadIdentity
                )
            }, label: name)
            job.skippedFinderFiles = skippedPaths
            jobs.append(job)
        }
        return (jobs, issues)
    }

    /// Writes each planned history and returns every issue: the plan's and
    /// any write failures. When there is any issue, the list starts with the
    /// backups that did get a history ("ASC MHL saved on B"), so a partial
    /// handoff is never read as none; with no issue the list stays empty.
    /// `changedCopy` names each verified copy that no longer matches when it is
    /// read again here; the caller must fail that row.
    /// Blocking file I/O; run it off the main actor.
    public static func writeASCMHL(
        _ jobs: [ASCMHLJob],
        planIssues: [String],
        startTime: Date,
        source: URL,
        toolVersion: String, progress: ASCMHLGenerator.ProgressHandler? = nil, diagnosticRun: UUID? = nil,
        operatorName: String = "", notes: String = "",
        chainExtended: ((ASCMHLChainExtension) -> Void)? = nil, cardConcern: ((String) -> Void)? = nil,
        changedCopy: ((URL) -> Void)? = nil
    ) throws -> [String] {
        var failures = planIssues
        let totalBytes = jobs.flatMap(\.listedFiles).reduce(Int64(0)) { $0 + max(0, $1.size) }
        let totalFiles = jobs.reduce(0) { $0 + $1.listedFiles.count }
        var precedingBytes: Int64 = 0
        var precedingFiles = 0
        var saved: [String] = []
        for job in jobs {
            let byteOffset = precedingBytes
            let fileOffset = precedingFiles
            let precedingJobsSucceeded = failures.isEmpty
            let observed = Mutex<(bytes: Int64, files: Int)>((0, 0))
            try Task.checkCancellation()
            do {
                _ = try ASCMHLGenerator.generateHistory(
                    destinationURL: job.root, files: job.files, startTime: startTime,
                    sourceURL: source, toolVersion: toolVersion,
                    progress: { update in
                        observed.withLock { $0 = (update.bytesProcessed, update.filesProcessed) }
                        progress?(ASCMHLGenerator.Progress(
                            bytesProcessed: byteOffset + update.bytesProcessed, totalBytes: totalBytes,
                            filesProcessed: fileOffset + update.filesProcessed, totalFiles: totalFiles,
                            published: precedingJobsSucceeded && update.published && fileOffset + update.filesProcessed == totalFiles))
                    }, diagnosticRun: diagnosticRun, operatorName: operatorName, notes: notes,
                    skippedFinderFiles: job.skippedFinderFiles, chainExtended: chainExtended, cardConcern: cardConcern
                )
                saved.append(job.label)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                SharedLogger.transferError(error, run: diagnosticRun)
                failures.append("\(job.label): ASC MHL — \(error.localizedDescription)")
                if let concern = (error as? ASCMHLGenerator.GenerationError)?.cardConcern { cardConcern?(concern) }
                // The same error can also name the backup folder itself.
                if case ASCMHLGenerator.GenerationError.changedFile(let path) = error,
                   job.files.contains(where: { $0.relativePath == path }) {
                    changedCopy?(job.root.appendingPathComponent(path))
                    #if canImport(Darwin)
                    do {
                        try TransferStatusMarker.withdrawVerified(in: job.root, copiedPaths: job.files.map(\.relativePath))
                    } catch {
                        failures.append("\(job.label): \(error.localizedDescription)")
                    }
                    #endif
                }
            }
            let last = observed.withLock { $0 }
            precedingBytes += last.bytes
            precedingFiles += last.files
        }
        guard !failures.isEmpty, !saved.isEmpty else { return failures }
        return ["ASC MHL saved on \(saved.joined(separator: ", "))"] + failures
    }

    /// Every claimed readback of a source file must describe the same
    /// bytes. The pipeline supplies the source checksum on each verified
    /// row. This cross-check cannot replace destination coverage or proof
    /// of omitted files, which the caller must establish separately.
    public static func verifiedEvidenceAgrees(_ rows: [ResultRow]) -> Bool {
        var files: [String: (size: Int64, digest: String)] = [:]
        var total: Int64 = 0
        for row in rows where !row.isOmittedBySelection {
            guard row.hasVerifiedCopyEvidence, let digest = row.checksum else { return false }
            if let first = files[row.path] {
                guard row.size == first.size,
                      digest == first.digest || digest.lowercased() == first.digest.lowercased() else { return false }
            } else {
                let sum = total.addingReportingOverflow(row.size)
                guard !sum.overflow else { return false }
                total = sum.partialValue
                files[row.path] = (row.size, digest)
            }
        }
        return !files.isEmpty
    }

    // MARK: - Verdict

    /// What a project (photographer job) contributed to the outcome.
    public struct ProjectGate: Sendable {
        /// The project's records were saved.
        public let didPersist: Bool
        /// `nil` when no project finalizer ran (an ordinary copy).
        public let locallySafe: Bool?
        /// Positive queue-only evidence, supplied for a known ordinary run or
        /// a separately proven project selection. Unknown project state is not enough.
        public let allowsQueueContinuationForExpectedExclusions: Bool
        public let expectedExclusionQueueIdentity: ExpectedExclusionQueueQualification?

        public init(didPersist: Bool, locallySafe: Bool?, allowsQueueContinuationForExpectedExclusions: Bool = false, expectedExclusionQueueIdentity: ExpectedExclusionQueueQualification? = nil) {
            self.didPersist = didPersist
            self.locallySafe = locallySafe
            self.allowsQueueContinuationForExpectedExclusions = allowsQueueContinuationForExpectedExclusions
            self.expectedExclusionQueueIdentity = expectedExclusionQueueIdentity
        }

        public var permitsExpectedExclusionQueueContinuation: Bool {
            guard didPersist, allowsQueueContinuationForExpectedExclusions,
                  let identity = expectedExclusionQueueIdentity else { return false }
            switch identity {
            case .ordinaryTransfer: return locallySafe == nil
            case .projectTransfer: return locallySafe != nil
            }
        }

        public var permitsSuccess: Bool { didPersist && (locallySafe ?? true) }
    }

    /// What every Quick-mode message says, wherever it appears (verdict text
    /// or the journal's own safety net in `TransferJournal.finish`). One
    /// spelling, so the two never say it twice or say it differently.
    public static let quickModeNote = "Not verified: Quick mode only compares file sizes."

    /// The verdict's words when skipped Finder view files are not proven by
    /// `finderMetadataSkipsProven`. Reports quote the verdict through this
    /// one spelling instead of re-deriving the rule.
    public static let finderMetadataSkipMismatch = "Skipped-file records do not match this run; keep the card"

    public struct Verdict: Equatable, Sendable {
        public let success: Bool
        public let message: String
        /// Everything that success needs held except a checksum: Quick mode
        /// copied every file and nothing else went wrong. Never a success;
        /// it lets the app say "copied, not verified" instead of "needs
        /// attention" without hiding a report, handoff or project failure.
        public let copiedNotVerified: Bool

        public init(success: Bool, message: String, copiedNotVerified: Bool = false) {
            self.success = success
            self.message = message
            self.copiedNotVerified = copiedNotVerified
        }
    }

    /// Success needs every file on every backup to succeed, a checksum mode
    /// (never Quick), every requested ASC MHL written, the requested report
    /// saved, and the project (if any) saved and locally safe (Promise 2).
    public static func verdict(
        rows: [ResultRow],
        sourceFiles: [URL]?,
        destinations: [URL],
        source: URL,
        settings: CameraLabelSettings,
        mode: VerificationMode,
        generateASCMHL: Bool,
        handoffIssues: [String],
        reportIssue: String?,
        project: ProjectGate,
        skippedFinderMetadataPaths: [String]? = nil
    ) -> Verdict {
        // Skipped Finder view files are neither issues nor selected files:
        // they leave the expected files and every count below, and the run
        // is safe only when the one predicate proves them.
        let skipped = rows.filter(\.isSkippedFinderMetadata)
        let skippedSourcePaths = Set(skipped.map(\.path))
        let skipsProven = finderMetadataSkipsProven(
            rows: rows, provenPaths: skippedFinderMetadataPaths, sourceFiles: sourceFiles,
            destinations: destinations, source: source, settings: settings
        )
        // For wording only, check whether the missing skip rows are exactly
        // the paths the final source gate failed. The real predicate above
        // remains false and therefore can never grant a safe verdict.
        let gateFailures = rows.filter {
            !$0.isSuccessStatus && !$0.isOmittedBySelection
                && FinderMetadataSelection.isFinderName($0.fileName) && $0.failureReason == ResultFailureReason.sourceUnstable.rawValue
        }
        let proofRows = rows + gateFailures.map {
            ResultRow(path: $0.path, status: ResultOutcome.skippedFinderMetadata.statusText,
                      size: $0.size, checksum: nil, destination: $0.destination, destinationPath: $0.destinationPath)
        }
        let survivingSkipsProven = !skipsProven && !gateFailures.isEmpty && finderMetadataSkipsProven(
            rows: proofRows, provenPaths: skippedFinderMetadataPaths, sourceFiles: sourceFiles,
            destinations: destinations, source: source, settings: settings
        )
        let displaySkipsProven = skipsProven || survivingSkipsProven
        let skippedCount = skippedSourcePaths.count
        // With no skipped row this is `rows` and `sourceFiles` unchanged.
        let rowsWithoutSkips = skipped.isEmpty ? rows : rows.filter { !$0.isSkippedFinderMetadata }
        // Only proven skips leave the expected files (as in `ascmhlPlan`).
        // Unproven, each stays expected and its row reads "not verified".
        let sourceFiles = skipped.isEmpty || !displaySkipsProven ? sourceFiles
            : sourceFiles.map { files in files.filter { !skippedSourcePaths.contains($0.path) } }
        let unprovenSkips = !displaySkipsProven && !skipped.isEmpty
        // Safe-to-erase modes count only independently verified readback rows.
        // Quick has no safe verdict; its copied rows remain eligible only for
        // the separate amber "copied, not verified" outcome.
        let counts: (ResultRow) -> Bool = mode == .quick ? \.isSuccessStatus : \.isVerifiedStatus
        let coverageRows = rows.filter(counts)
        // Rows that exist but do not count, so coverage can say "not
        // verified" for them and "has no result" only for absent files.
        let notVerifiedEntries = rows
            .filter { !counts($0) && (!$0.isOmittedBySelection || (unprovenSkips && $0.isSkippedFinderMetadata)) }
            .map {
                CoverageEntry(source: URL(fileURLWithPath: $0.path),
                              destination: $0.destinationPath.map { URL(fileURLWithPath: $0) },
                              failureReason: $0.isSuccessStatus ? nil : $0.failureReason)
            }
        let coverage = coverageAnalysis(
            entries: coverageRows.map {
                CoverageEntry(
                    source: URL(fileURLWithPath: $0.path),
                    destination: $0.destinationPath.map { URL(fileURLWithPath: $0) }
                )
            },
            sourceFiles: sourceFiles,
            destinations: destinations,
            source: source,
            settings: settings,
            notVerifiedEntries: notVerifiedEntries
        )
        let excluded = rows.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }
        let excludedCount = Set(excluded.map(\.path)).count
        let selectedCoverage: CoverageAnalysis
        if excluded.isEmpty {
            selectedCoverage = coverage
        } else {
            let excludedSourcePaths = Set(excluded.map(\.path))
            let selectedSources = sourceFiles.map { files in files.filter { !excludedSourcePaths.contains($0.path) } }
            selectedCoverage = coverageAnalysis(entries: coverageRows.map {
                CoverageEntry(source: URL(fileURLWithPath: $0.path),
                              destination: $0.destinationPath.map { URL(fileURLWithPath: $0) })
            }, sourceFiles: selectedSources, destinations: destinations, source: source, settings: settings,
               notVerifiedEntries: notVerifiedEntries)
        }
        // Set when the headline below already names the one failure reason.
        var headlineGivesReason = false
        // Set when the headline below already names the proven skips.
        var headlineGivesSkips = false
        let excludedDescription = "\(excludedCount) AppleDouble \(excludedCount == 1 ? "file" : "files") intentionally excluded"
        let skipMismatch = finderMetadataSkipMismatch
        let actualIssueCount = rows.filter { !$0.isSuccessStatus && !$0.isOmittedBySelection }.count
        // An AppleDouble exclusion stays an issue here, so it is never safe.
        let issueCount = rowsWithoutSkips.filter { !$0.isSuccessStatus }.count
        let fileResultsSucceeded = !rowsWithoutSkips.isEmpty && issueCount == 0
        // Outside Quick, a row that was copied but not verified keeps the
        // run from success here too, not only in the app's own verdict: the
        // Dock tile and the finish notification read this success.
        let evidenceAgrees = mode != .quick && verifiedEvidenceAgrees(rowsWithoutSkips)
        let everyRowVerified = evidenceAgrees && excludedCount == 0
        let allFilesReused = mode != .quick
            && !rowsWithoutSkips.isEmpty
            && everyRowVerified
            && rowsWithoutSkips.allSatisfy(\.wasReused)
        var fileResultsMessage: String
        if rowsWithoutSkips.isEmpty {
            fileResultsMessage = "No files were copied"
            if !skipsProven {
                fileResultsMessage += "; " + skipMismatch
            } else if skippedCount > 0 {
                fileResultsMessage += "; " + finderMetadataSkipDescription(skippedCount)
                headlineGivesSkips = true
            }
        } else if !skipsProven && actualIssueCount == 0 {
            // Every copied file is fine but the skips are not proven: say that,
            // never "All files copied and verified". With an AppleDouble
            // exclusion too, still say the whole card is not backed up.
            fileResultsMessage = excludedCount > 0
                ? "\(skipMismatch); \(excludedDescription). Keep the source: the whole card is not backed up"
                : skipMismatch
        } else if fileResultsSucceeded && mode != .quick && !evidenceAgrees
                    && rowsWithoutSkips.allSatisfy(\.isVerifiedStatus) {
            fileResultsMessage = "Verification evidence is missing or inconsistent. Keep the source"
        } else if fileResultsSucceeded {
            if allFilesReused {
                fileResultsMessage = "All files already existed and were verified; nothing new copied"
            } else {
                fileResultsMessage = mode == .quick || !everyRowVerified ? "All files copied" : "All files copied and verified"
            }
            if skippedCount > 0 {
                fileResultsMessage += "; " + finderMetadataSkipDescription(skippedCount)
                headlineGivesSkips = true
            }
        } else if excludedCount > 0 {
            let selected = rows.filter { !$0.isOmittedBySelection }
            let selectedFailures = selected.filter { !$0.isSuccessStatus }
            let onlyUnsupportedFailed = !selectedFailures.isEmpty && selectedFailures.allSatisfy(\.isUnsupportedSourceEntry)
            fileResultsMessage = !selected.isEmpty && selectedCoverage.isExact && evidenceAgrees
                ? "Selected files verified; \(excludedDescription). Keep the source: the whole card is not backed up"
                : (mode == .quick && actualIssueCount == 0 && selectedCoverage.isExact
                    ? "Selected files copied without verification; \(excludedDescription). Keep the source"
                    : (onlyUnsupportedFailed
                        ? "\(excludedDescription); the card holds \(Set(selectedFailures.map(\.path)).count == 1 ? "an item" : "items") BitMatch does not copy (a link, pipe, socket, device or resource fork). Keep the card"
                        : "\(excludedDescription); selected file results need review. Keep the source"))
        } else {
            var failedMessage = issueCount == 1 ? "1 file failed" : "\(issueCount) files failed"
            let reasons = Set(rowsWithoutSkips.filter { !$0.isSuccessStatus }.map(\.failureReason))
            if reasons.count == 1, let token = reasons.first ?? nil, let reason = ResultFailureReason(rawValue: token) {
                headlineGivesReason = true
                switch reason {
                case .outOfSpace:
                    failedMessage += "; a backup ran out of space"
                case .companionConflict:
                    failedMessage += "; the backup keeps its own hidden companion files, so the card's “._” companion files could not be copied there. Keep the card. To get it called safe to erase, copy it to APFS or Mac OS Extended backups with Leave out “._” companion files turned off in Settings"
                case .sourceUnstable:
                    failedMessage += "; the card changed or could not be read consistently. Keep the card"
                case .sourceReadFailed:
                    failedMessage += "; the card could not be read. Keep the card"
                case .sourceNotConnected:
                    failedMessage += "; the card was not connected"
                case .backupRefused:
                    failedMessage += "; a backup was refused before copying started"
                case .unsupportedSourceEntry:
                    let distinctItems = Set(rows.filter(\.isUnsupportedSourceEntry).map(\.path)).count
                    failedMessage += "; the card holds \(distinctItems == 1 ? "an item" : "items") BitMatch does not copy (a link, pipe, socket, device or resource fork). Keep the card"
                case .destinationChangedAfterCheck:
                    failedMessage += "; a backup's copy changed after BitMatch checked it (something else wrote to it, for example Finder). Keep the source"
                case .destinationMissingAfterCheck:
                    failedMessage += "; a backup's copy was gone when BitMatch checked it again. Keep the source"
                case .destinationSizeChangedAfterCheck:
                    failedMessage += "; a backup's copy changed size after BitMatch checked it. Keep the source"
                case .existingDestinationConflict:
                    failedMessage += "; a different file was already at that name on a backup and was not overwritten. Keep the source"
                case .existingDestinationContentDiffers:
                    failedMessage += "; a file already at that name on a backup has different contents and was not overwritten. Keep the card: it is not proven"
                case .destinationCheckFailed:
                    failedMessage += "; a backup could not be checked at the end of the run. Keep the source"
                case .destinationReadbackFailed:
                    failedMessage += "; a backup file could not be read during verification. Keep the source"
                case .destinationUnavailable:
                    failedMessage += "; a backup could not be opened or written. Keep the source"
                case .fileTooLargeForBackup:
                    failedMessage += "; too large for a backup's format (FAT32 holds files up to 4 GB). Keep the source"
                case .earlierCopyUnusable:
                    failedMessage += "; the saved part of an earlier copy could not be used. Keep the source"
                }
            }
            fileResultsMessage = failedMessage
        }
        // Skipped rows the rule does not prove are named whatever else
        // failed. (A proven path the final gate failed has no skipped row
        // left; its failure headline already says the card changed.)
        if unprovenSkips && !fileResultsMessage.contains(skipMismatch) {
            fileResultsMessage += "; " + skipMismatch
        }
        let incompleteCoverageIssues = coverageIssues(
            excludedCount > 0 ? selectedCoverage : coverage,
            notVerifiedWord: mode == .quick ? "failed" : "not verified",
            explainReasons: !headlineGivesReason,
            skippedFinderMetadataCount: displaySkipsProven && !headlineGivesSkips ? skippedCount : 0
        )

        let everythingElseHeld = fileResultsSucceeded && skipsProven && coverage.isExact
            && project.permitsSuccess && handoffIssues.isEmpty && reportIssue == nil
        let succeeded = everythingElseHeld && mode != .quick && everyRowVerified
        var completionMessage = fileResultsMessage
        if !incompleteCoverageIssues.isEmpty {
            completionMessage += "; " + incompleteCoverageIssues.joined(separator: "; ")
        }
        if !project.didPersist {
            completionMessage += "; the project record was not saved"
        } else if project.locallySafe == false {
            completionMessage += "; the card is not yet verified on all the project's destinations"
        }
        if !handoffIssues.isEmpty {
            completionMessage += "; " + handoffIssues.joined(separator: "; ")
        } else if generateASCMHL && mode != .quick {
            completionMessage += "; ASC MHL handoff records saved"
        }
        if mode == .quick {
            completionMessage += ". \(quickModeNote)"
        }
        if let reportIssue {
            completionMessage += "; the report could not be saved: \(reportIssue)"
        }
        return Verdict(success: succeeded, message: completionMessage,
                       copiedNotVerified: everythingElseHeld && mode == .quick)
    }
}

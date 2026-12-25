// SavedChecksumCheck.swift - Re-checks a folder against recorded evidence.
import Foundation
import CryptoKit
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(Darwin)
import Darwin
#endif

/// Discovers checksum records below a chosen root and checks the files they
/// describe. A BitMatch report decides for the files it lists, and an ASC or
/// classic MHL for the rest. Without a report, ASC MHL takes precedence over
/// standalone classic MHL, and a classic MHL that lists other files is named.
/// Classic inventories must agree on overlapping file records;
/// existing report and ASC history selection keeps its newest-record policy.
public struct SavedChecksumCheck: Sendable {
    public enum Algorithm: String, Codable, Equatable, Sendable {
        case sha256 = "SHA-256"
        case md5 = "MD5"
        case sha1 = "SHA-1"
        case xxh64 = "XXH64"
        case xxh3 = "XXH3"
        case xxh128 = "XXH128"
        case c4 = "C4"
    }

    public enum RecordKind: String, Codable, Equatable, Sendable {
        case bitMatchReport = "BitMatch report"
        case ascMHL = "ASC MHL"
        case classicMHL = "Classic MHL"
        case checksumList = "Checksum list"
    }

    public struct Record: Equatable, Sendable {
        public let url: URL
        public let date: Date
        public let kind: RecordKind
        public let generation: Int?

        /// Unverified or failed rows have no trustworthy digest to compare.
        /// Retain their presence even when every usable digest matches.
        public let incompleteReport: Bool

        public init(url: URL, date: Date, kind: RecordKind, generation: Int? = nil,
                    incompleteReport: Bool = false) {
            self.incompleteReport = incompleteReport
            self.url = url
            self.date = date
            self.kind = kind
            self.generation = generation
        }
    }

    public struct Digest: Equatable, Sendable {
        public let algorithm: Algorithm
        public let value: String

        public init(algorithm: Algorithm, value: String) {
            self.algorithm = algorithm
            self.value = value
        }
    }

    public struct ExpectedFile: Equatable, Sendable {
        public let relativePath: String
        public let checksum: String
        public let algorithm: Algorithm
        public let record: Record
        /// Every supported digest retained from an inventory is required.
        public let requiredDigests: [Digest]
        public let expectedSize: Int64?
        /// The report says BitMatch added an entry to this ASC MHL chain, so
        /// the whole history has to be intact, not just this one file.
        var isExtendedChain = false

        public init(relativePath: String, checksum: String, algorithm: Algorithm, record: Record,
                    requiredDigests: [Digest] = [], expectedSize: Int64? = nil) {
            self.relativePath = relativePath
            self.checksum = checksum
            self.algorithm = algorithm
            self.record = record
            let primary = Digest(algorithm: algorithm, value: checksum)
            self.requiredDigests = [primary] + requiredDigests.filter { $0 != primary }
            self.expectedSize = expectedSize
        }
    }

    public struct Discovery: Equatable, Sendable {
        public let root: URL
        public let expectedFiles: [String: ExpectedFile]
        public fileprivate(set) var records: [Record]
        public let publicationStatuses: [URL]
        var chainEvidence: [ASCMHLChainValidator.Snapshot] = []
        var classicEvidence: [ClassicMHLReader.Snapshot] = []
        var ascEvidence: [ASCInventoryEvidence] = []
        // Present only for disk discovery. An empty snapshot also matters
        // when an ASC or classic inventory was chosen in the absence of reports.
        var reportEvidence: ReportEvidence?
        var listEvidence: ASCInventoryEvidence?
        /// Records BitMatch found but could not use. They may list files that
        /// this check does not cover, so the result is never intact.
        var unreadRecords: [URL] = []
        /// `ascmhl` folders BitMatch did not finish writing. They are in
        /// `unreadRecords` too, unless every file they name is checked.
        var interruptedHistories: [URL] = []
        /// Every record beside a report that adds nothing to this check, so it
        /// does not have to stay the same.
        var recordsSetAside: Set<URL> = []

        public init(root: URL, expectedFiles: [String: ExpectedFile], records: [Record], publicationStatuses: [URL] = []) {
            self.root = root
            self.expectedFiles = expectedFiles
            self.records = records
            self.publicationStatuses = publicationStatuses
        }

        public var newestRecordDate: Date { records.map(\.date).max() ?? .distantPast }
    }

    struct ReportEvidence: Equatable, Sendable {
        var reports: [URL: Data] = [:]
        // Keep the positions of absent companions too. A newly added
        // manifest can change which checksum the operator is checking.
        enum Companion: Equatable, Sendable {
            case missing
            case sha256(Data)

            init(_ data: Data?) {
                self = data.map { .sha256(Data(SHA256.hash(data: $0))) } ?? .missing
            }
        }
        var companions: [URL: Companion] = [:]
    }

    struct ASCInventoryEvidence: Equatable, Sendable {
        let url: URL
        let identity: ClassicMHLFile.Identity
        let sha256: String
    }

    public struct Result: Equatable, Sendable {
        public let root: URL
        public let matchingPaths: [String]
        public let changedPaths: [String]
        public let missingPaths: [String]
        /// Files that are here but could not be read, so nobody knows whether
        /// they still match.
        public let unreadablePaths: [String]
        public let newPaths: [String]
        /// Informational only. A moved file still fails its recorded path.
        public let possibleMoves: [String: String]
        public let records: [Record]
        /// Validated inventory-byte chains only; no authenticity or directory/root hashes.
        public let validatedHistoryDirectories: [URL]
        /// Algorithms required across the selected inventory. A missing file
        /// still has a recorded algorithm, even though it could not be read.
        public let recordedAlgorithms: [Algorithm]
        /// Other checksum records here that BitMatch could not read. They may
        /// list files that this result does not mention.
        public let unreadRecords: [URL]

        public init(
            root: URL,
            matchingPaths: [String],
            changedPaths: [String],
            missingPaths: [String],
            newPaths: [String],
            possibleMoves: [String: String] = [:],
            records: [Record],
            validatedHistoryDirectories: [URL] = [],
            recordedAlgorithms: [Algorithm] = [],
            unreadRecords: [URL] = [],
            unreadablePaths: [String] = []
        ) {
            self.root = root
            self.matchingPaths = matchingPaths
            self.changedPaths = changedPaths
            self.missingPaths = missingPaths
            self.newPaths = newPaths
            self.possibleMoves = possibleMoves
            self.records = records
            self.validatedHistoryDirectories = validatedHistoryDirectories
            self.recordedAlgorithms = recordedAlgorithms
            self.unreadRecords = unreadRecords
            self.unreadablePaths = unreadablePaths
        }

        /// `unreadRecords` as paths below the checked folder.
        public var unreadRecordPaths: [String] {
            let resolver = RelativePathResolver(base: root)
            return unreadRecords.map { (try? resolver.resolve($0)) ?? $0.lastPathComponent }
        }

        public var hasIncompleteReport: Bool { records.contains(where: \.incompleteReport) }
        public var isIntact: Bool { !hasIncompleteReport && unreadRecords.isEmpty && !hasProblemFiles }
        /// A recorded file is changed, missing or unreadable.
        public var hasProblemFiles: Bool { !(changedPaths.isEmpty && missingPaths.isEmpty && unreadablePaths.isEmpty) }
        public var recordedFileCount: Int {
            matchingPaths.count + changedPaths.count + missingPaths.count + unreadablePaths.count
        }
        public var newestRecordDate: Date { records.map(\.date).max() ?? .distantPast }
    }

    public enum CheckError: LocalizedError, Equatable, Sendable {
        case notFound
        case unreadableEvidence
        case unreadableMedia(String)
        case unsupportedEvidence
        case changedDuringCheck
        case invalidList

        public var errorDescription: String? {
            switch self {
            case .invalidList: "Choose a readable .md5 or .sha256 list with one checksum and a unique relative path per line."
            case .notFound: "No saved checksums found here."
            case .unreadableMedia(let path): "Couldn’t read “\(path)”. Check that the drive is connected and the file is available, then run Check again."
            case .unreadableEvidence: "Some saved checksums are damaged or inconsistent. Compare with another folder instead."
            case .changedDuringCheck: "The backup or its saved checksums changed. Select the folder again and run Check."
            case .unsupportedEvidence: "Some saved checksums use a format or history detail BitMatch can't check yet. Compare with another folder instead."
            }
        }
    }

    private let fileAccess: any FileAccess
    private let checksum: any ChecksumService
    private let stagingRecords: [LocalTransferRecord]
    private let inventoryChunkRead: (@Sendable (URL, Int64) async throws -> Void)?

    public init(fileAccess: any FileAccess, checksum: any ChecksumService, stagingRecords: [LocalTransferRecord] = []) {
        self.fileAccess = fileAccess
        self.checksum = checksum
        self.stagingRecords = stagingRecords
        self.inventoryChunkRead = nil
    }

    /// Test-only interruption seam on the real inventory read loop; production
    /// callers use the public initializer, with no callback or global hook.
    init(fileAccess: any FileAccess, checksum: any ChecksumService,
         inventoryChunkRead: @escaping @Sendable (URL, Int64) async throws -> Void) {
        self.fileAccess = fileAccess
        self.checksum = checksum
        self.stagingRecords = []
        self.inventoryChunkRead = inventoryChunkRead
    }

    /// Finds and parses records without hashing the recorded files.
    public func discover(under root: URL) async throws -> Discovery {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksKeepingCase()
        let scoped = fileAccess.startAccessing(url: root)
        defer { if scoped { fileAccess.stopAccessing(url: root) } }

        let files = try await fileAccess.getFileList(from: root)
        try Task.checkCancellation()
        let publications = try Self.publications(in: files, under: canonicalRoot)
        let statuses = publications.statuses
        let reports = files.filter { Self.isBitMatchReport($0, under: canonicalRoot) }
        var reportEntries: [ExpectedFile] = []
        var reportEvidence = ReportEvidence()
        var coverage = ReportCoverage()
        coverage.interruptedHistories = publications.interrupted
        for reportURL in reports {
            try Task.checkCancellation()
            reportEntries.append(contentsOf: try Self.readReport(
                reportURL, root: canonicalRoot, evidence: &reportEvidence, coverage: &coverage
            ))
        }
        if !reportEntries.isEmpty {
            var discovery = try Self.discover(reported: reportEntries, files: publications.evidence, under: canonicalRoot,
                                              publicationStatuses: statuses)
            discovery.reportEvidence = reportEvidence
            // After a good retry without ASC MHL the unfinished folder stays
            // on the drive, but every file it lists can be checked by now.
            let interrupted = try Self.unfinishedThatMatter(publications.interrupted, files: files,
                                                            expected: discovery.expectedFiles, root: canonicalRoot)
            try coverage.includeWarnings(in: &discovery, interrupted: interrupted)
            return discovery
        }

        let history = try Self.readHistories(in: publications.evidence, under: canonicalRoot)
        if history.entries.isEmpty {
            // Empty/unsupported ASC evidence must not be silently bypassed in
            // favour of a standalone inventory with a narrower selection.
            // Records that could not be read are not the same as no records.
            let nothingUsable = coverage.unusable.isEmpty ? CheckError.notFound : .unreadableEvidence
            guard !history.wasFound else { throw nothingUsable }
            var discovery: Discovery
            do {
                discovery = try Self.discoverClassic(in: publications.evidence, under: canonicalRoot, publicationStatuses: statuses)
            } catch CheckError.notFound {
                throw nothingUsable
            }
            // A report without usable entries must not turn an XXH64BE
            // inventory into an apparently complete substitute for that report.
            // One set aside is named instead, unless every file it lists is checked.
            if reports.count > coverage.damaged.count + coverage.withoutChecksums.count, discovery.expectedFiles.values.contains(where: {
                $0.requiredDigests.contains { $0.algorithm == .xxh64 }
            }) { throw CheckError.unsupportedEvidence }
            discovery.reportEvidence = reportEvidence
            try coverage.includeWarnings(in: &discovery)
            return discovery
        }
        var discovery = Self.makeDiscovery(root: canonicalRoot, entries: history.entries, publicationStatuses: statuses)
        discovery.reportEvidence = reportEvidence
        // A classic MHL is not read beside ASC MHL, but it can be all that is
        // left of another card. One the history lists was copied with its card.
        let checked = Set(discovery.expectedFiles.keys)
        let resolver = RelativePathResolver(base: canonicalRoot)
        let classics = try Self.standaloneRecords(in: publications.evidence, under: canonicalRoot)
            .filter { try !checked.contains(resolver.resolve($0)) }
        discovery.unreadRecords = try Self.recordsThatMatter(classics, files: files, covered: checked, root: canonicalRoot)
        try coverage.includeWarnings(in: &discovery)
        discovery.chainEvidence = history.chains
        discovery.ascEvidence = history.evidence
        return discovery
    }

    private struct Histories {
        var entries: [ExpectedFile] = []
        var chains: [ASCMHLChainValidator.Snapshot] = []
        var evidence: [ASCInventoryEvidence] = []
        var wasFound = false
    }

    private static func readHistories(in files: [URL], under root: URL) throws -> Histories {
        let histories = files.filter { isMHLHistory($0, under: root) }
        let chains = try validateHistoryChains(in: chainCandidates(in: files, under: root))
        let ranks = Dictionary(uniqueKeysWithValues: chains.flatMap { chain in
            chain.names.enumerated().map { (chain.directory.appendingPathComponent($0.element), $0.offset + 1) }
        })
        var mhlEntries: [ExpectedFile] = []
        var ascEvidence: [ASCInventoryEvidence] = []
        for historyURL in histories {
            try Task.checkCancellation()
            // macOS may materialize extended attributes as ._manifest.mhl on
            // exFAT. Prove it is metadata; a ._ name alone is not enough.
            if try isMHLMetadataCompanion(historyURL) { continue }
            let chain = chains.first { $0.directory == historyURL.deletingLastPathComponent() }
            let inventory = try readMHL(historyURL, root: root, generation: ranks[historyURL], expectedDigest: chain?.evidence[historyURL.lastPathComponent]?.sha256)
            mhlEntries.append(contentsOf: inventory.entries)
            ascEvidence.append(inventory.evidence)
        }
        // A history may add algorithms in later generations, and a nested
        // history may describe the same file as its parent, but two values
        // for the same algorithm and path cannot both describe unchanged
        // data. Whichever generation or history wrote them, that is a
        // conflict in the evidence, never "latest wins".
        var recordedDigests: [String: [String: String]] = [:]
        var recordedSizes: [String: Int64] = [:]
        for entry in mhlEntries {
            if let size = entry.expectedSize {
                if let previous = recordedSizes[entry.relativePath], previous != size {
                    throw CheckError.unreadableEvidence
                }
                recordedSizes[entry.relativePath] = size
            }
            for digest in entry.requiredDigests {
                if let previous = recordedDigests[entry.relativePath]?[digest.algorithm.rawValue],
                   previous != digest.value {
                    throw CheckError.unreadableEvidence
                }
                recordedDigests[entry.relativePath, default: [:]][digest.algorithm.rawValue] = digest.value
            }
        }
        return Histories(entries: mhlEntries, chains: chains, evidence: ascEvidence,
                         wasFound: !histories.isEmpty || !chains.isEmpty)
    }

    /// One `ascmhl` folder or one classic MHL, with the files only it can vouch for.
    private struct RecordGroup {
        let urls: [URL]
        var entries: [ExpectedFile]
        var history = Histories()
        var classic: [ClassicMHLReader.Snapshot] = []
    }

    /// A drive often holds several cards, and a report describes only the ones
    /// in its own transfer. The report decides for every file it lists. Any
    /// other file named in an ASC or classic MHL is checked against that.
    /// Each record is read on its own, so a bad one does not hide the others.
    /// A record the report lists was copied with its card. The report already
    /// says what was on that card, so the record adds nothing.
    private static func discover(reported: [ExpectedFile], files: [URL], under root: URL,
                                 publicationStatuses: [URL]) throws -> Discovery {
        let covered = Set(reported.map(\.relativePath))
        let resolver = RelativePathResolver(base: root)
        var unread: [URL] = []

        var histories: [RecordGroup] = []
        let chainFiles = chainCandidates(in: files, under: root)
        let folders = Dictionary(grouping: chainFiles) { $0.deletingLastPathComponent() }
        for (_, urls) in folders.sorted(by: { $0.key.path < $1.key.path }) {
            try Task.checkCancellation()
            let copied = try Set(urls.filter { try covered.contains(resolver.resolve($0)) })
            if urls.allSatisfy({ copied.contains($0) || $0.lastPathComponent.hasPrefix("._") }) { continue }
            do {
                let history = try readHistories(in: urls, under: root)
                let entries = try history.entries.filter { entry in
                    guard !covered.contains(entry.relativePath), !copied.contains(entry.record.url) else { return false }
                    return try !isSystemEntry(entry, root: root)
                }
                if !entries.isEmpty { histories.append(RecordGroup(urls: urls, entries: entries, history: history)) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unread += urls
            }
        }
        var disputed = removeDisagreeing(&histories)

        var classics: [RecordGroup] = []
        let known = covered.union(histories.flatMap(\.entries).map(\.relativePath))
        var candidates: [URL] = []
        do {
            candidates = try classicCandidates(in: files, under: root)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            unread += standaloneRecords(in: files, under: root)
        }
        var evidenceBytes: Int64 = 0
        for url in candidates {
            try Task.checkCancellation()
            if covered.contains(try resolver.resolve(url)) { continue }
            do {
                let classic = try discoverClassic(in: [url], under: root, publicationStatuses: publicationStatuses)
                for snapshot in classic.classicEvidence { evidenceBytes += snapshot.identity.size }
                guard evidenceBytes <= EvidenceReader.maxReportBytes else { throw CheckError.unsupportedEvidence }
                let entries = try classic.expectedFiles.values.filter { entry in
                    guard !known.contains(entry.relativePath) else { return false }
                    return try !isSystemEntry(entry, root: root)
                }
                if !entries.isEmpty {
                    classics.append(RecordGroup(urls: [url], entries: entries, classic: classic.classicEvidence))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unread.append(url)
            }
        }
        disputed += removeDisagreeing(&classics)

        let used = histories + classics
        var discovery = makeDiscovery(root: root, entries: reported + used.flatMap(\.entries),
                                      publicationStatuses: publicationStatuses)
        discovery.chainEvidence = histories.flatMap(\.history.chains)
        discovery.ascEvidence = histories.flatMap(\.history.evidence)
        discovery.classicEvidence = classics.flatMap(\.classic)
        let checked = Set(discovery.expectedFiles.keys)
        discovery.unreadRecords = (try recordsThatMatter(unread, files: files, covered: checked, root: root) + disputed)
            .sorted { $0.path < $1.path }
        let records = chainFiles + files.filter { $0.pathExtension.caseInsensitiveCompare("mhl") == .orderedSame }
        discovery.recordsSetAside = Set(records.map(\.standardizedFileURL))
            .subtracting(used.flatMap(\.urls).map(\.standardizedFileURL))
        return discovery
    }

    /// Two records that disagree about a file cannot both be right, and nothing
    /// says which one is. Takes them out and returns their files.
    private static func removeDisagreeing(_ groups: inout [RecordGroup]) -> [URL] {
        var claims: [String: [(group: Int, entry: ExpectedFile)]] = [:]
        for (index, group) in groups.enumerated() {
            for entry in group.entries { claims[entry.relativePath, default: []].append((index, entry)) }
        }
        var disagreeing = Set<Int>()
        for claim in claims.values where claim.count > 1 {
            let sizes = Set(claim.compactMap { $0.entry.expectedSize })
            let digests = claim.flatMap { $0.entry.requiredDigests }
            let values = Set(digests.map { $0.algorithm.rawValue + " " + $0.value })
            // As in `discoverClassic`, one spelling per file.
            let spellings = Set(claim.filter { $0.entry.record.kind == .classicMHL }.map { Array($0.entry.relativePath.utf8) })
            if sizes.count > 1 || values.count > Set(digests.map(\.algorithm)).count || spellings.count > 1 {
                disagreeing.formUnion(claim.map { $0.group })
            }
        }
        let urls = disagreeing.flatMap { groups[$0].urls }.filter { !$0.lastPathComponent.hasPrefix("._") }
        groups = groups.enumerated().filter { !disagreeing.contains($0.offset) }.map { $0.element }
        return urls
    }

    /// Files a computer makes for itself say nothing about the footage when a
    /// card's record lists them. A `._` file that is still here has to be
    /// proven one of macOS's own. Any other is ordinary data, and so is one
    /// whose resource fork holds something.
    private static func isSystemEntry(_ entry: ExpectedFile, root: URL) throws -> Bool {
        var folder = entry.record.url.deletingLastPathComponent()
        if entry.record.kind == .ascMHL { folder = folder.deletingLastPathComponent() }
        var path = entry.relativePath
        if let prefix = relativePath(folder.path, root: root) {
            path = String(decoding: path.utf8.dropFirst(prefix.utf8.count + 1), as: UTF8.self)
        }
        return try isSystemEntry(path, at: root.appendingPathComponent(entry.relativePath))
    }

    /// `path` as the record writes it, and the file it stands for.
    private static func isSystemEntry(_ path: String, at file: URL) throws -> Bool {
        if ASCMHLGenerator.isVolumeMetadata(path) { return true }
        var info = stat()
        if file.lastPathComponent.hasPrefix("._"), lstat(file.path, &info) == 0 {
            do { return try isMHLMetadataCompanion(file, allowsResourceFork: false) }
            catch is CancellationError { throw CancellationError() }
            catch { return false }
        }
        return ASCMHLGenerator.isSystemFile(path)
    }

    /// A record BitMatch cannot use adds nothing when every file it names is
    /// `covered`: another record or a report has it. The files on the drive cannot show that: a lost clip is
    /// not among them. If the names cannot be read either, the result has to
    /// say that something was not checked.
    private static func recordsThatMatter(_ records: [URL], files: [URL], covered: Set<String>, root: URL) throws -> [URL] {
        guard !records.isEmpty else { return [] }
        let resolver = RelativePathResolver(base: root)
        // A chain or a parent record names other records, each read on its own.
        let histories = try Set(files.filter { isMHLHistory($0, under: root) }.map { try resolver.resolve($0) })
        return try records.filter { url in
            guard !url.lastPathComponent.hasPrefix("._") else { return false }
            guard let named = try NamedPaths.read(url) else { return true }
            var folder = Array(PathContainment.splitComponents(try resolver.resolve(url)).dropLast())
            if !isChain(url), let index = folder.lastIndex(where: {
                $0.caseInsensitiveCompare("ascmhl") == .orderedSame || $0.hasPrefix(ASCMHLGenerator.stagingPrefix)
            }) {
                folder.removeSubrange(index...)
            }
            return try !named.allSatisfy { name in
                guard safeRecordedPath(name) != nil else { return false }
                let path = (folder + [name]).joined(separator: "/")
                if covered.contains(path) || histories.contains(path) { return true }
                return try isSystemEntry(name, at: root.appendingPathComponent(path))
            }
        }
    }

    /// An `ascmhl` folder BitMatch did not finish matters unless its records
    /// are there and add nothing. One whose files the report lists was copied
    /// with its card, so like any other copied record it adds nothing.
    private static func unfinishedThatMatter(_ folders: [URL], files: [URL], expected: [String: ExpectedFile], root: URL) throws -> [URL] {
        guard !folders.isEmpty else { return [] }
        let resolver = RelativePathResolver(base: root)
        let covered = Set(expected.keys)
        let candidates = chainCandidates(in: files, under: root).filter { !$0.lastPathComponent.hasPrefix("._") }
        return try folders.filter { folder in
            let prefix = folder.path + "/"
            let contents = files.filter {
                $0.path.utf8.starts(with: prefix.utf8) && !FolderComparer.isFinderMetadata($0.lastPathComponent)
            }
            let wasCopied = try contents.allSatisfy { try expected[resolver.resolve($0)]?.record.kind == .bitMatchReport }
            if wasCopied, !contents.isEmpty { return false }
            let records = candidates.filter { $0.path.utf8.starts(with: prefix.utf8) }
            if records.allSatisfy(isChain) { return true }
            return try recordsThatMatter(records, files: files, covered: covered, root: root)
                .contains { try !isOwnCutChain($0, beside: records) }
        }
    }

    /// BitMatch starts with an empty folder and writes the chain after its one
    /// record. A cut chain no longer than that can name nothing else.
    private static func isOwnCutChain(_ url: URL, beside records: [URL]) throws -> Bool {
        let manifests = records.filter { !isChain($0) }
        guard isChain(url), manifests.count == 1, let name = manifests.first?.lastPathComponent,
              ASCMHLGenerator.isGeneratedFATManifestName(name),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              // The checksum in it always has the same length.
              size <= ASCMHLGenerator.initialChain(name: name, manifest: Data()).utf8.count else { return false }
        return try NamedPaths.read(url) == nil
    }

    private static func isChain(_ url: URL) -> Bool {
        url.lastPathComponent.caseInsensitiveCompare("ascmhl_chain.xml") == .orderedSame
    }

    /// Re-reads every recorded file, reports ordered progress, and identifies
    /// unrecorded files as information only.
    public func check(
        _ discovery: Discovery,
        progress: @Sendable (OperationProgress) async -> Void
    ) async throws -> Result {
        let root = discovery.root
        let list = discovery.listEvidence?.url
        let listAccess = list.map { fileAccess.startAccessing(url: $0) } ?? false
        defer { if listAccess, let list { fileAccess.stopAccessing(url: list) } }
        try Self.validateList(discovery)
        let scoped = fileAccess.startAccessing(url: root)
        defer { if scoped { fileAccess.stopAccessing(url: root) } }

        let files = try await fileAccess.getFileList(from: root)
        try Task.checkCancellation()
        try Self.requireUnchangedRecords(discovery, files: files)
        let classicManifestURLs = Set(discovery.classicEvidence.map { $0.url.standardizedFileURL })
        let resolver = RelativePathResolver(base: root)
        var actual: [String: URL] = [:]
        actual.reserveCapacity(files.count)
        var workingEntries = WorkingReportEntry(records: stagingRecords)
        // Beside a classic MHL alone, a Reports folder is ordinary data.
        let hidesReservedFolders = discovery.classicEvidence.isEmpty
            || discovery.records.contains { $0.kind == .bitMatchReport }
        // An unfinished `ascmhl` folder is BitMatch's own, never new footage.
        let unfinished = discovery.interruptedHistories.map { $0.path + "/" }
        for file in files {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            if let list, file.standardizedFileURL == list.standardizedFileURL { continue }
            let path = try resolver.resolve(file)
            let recorded = discovery.expectedFiles[path] != nil
            let working = !recorded && workingEntries.isWorkingFile(path: path, root: root)
            let insideStaging = !recorded && workingEntries.isOwnedStagingDescendant(path: path, root: root)
            let parts = PathContainment.splitComponents(path)
            // Recorded entries always take precedence over extra-file policies.
            if !recorded && ((hidesReservedFolders && Self.isReservedEvidence(parts)
                              && !Self.resemblesWorkingEntry(parts))
                || unfinished.contains { file.path.utf8.starts(with: $0.utf8) }
                || classicManifestURLs.contains(file.standardizedFileURL)
                || (FolderComparer.isFinderMetadata(path) && !insideStaging) || working) { continue }
            #if canImport(Darwin)
            if !insideStaging, discovery.expectedFiles[path] == nil,
               TransferStatusMarker.validatedStatus(at: file, relativePath: path) != nil { continue }
            #endif
            // Two listed files whose names differ only by Unicode normalization
            // collapse to one key here, and the evidence cannot say which one
            // it meant. Refuse rather than check one and forget the other.
            guard actual[path] == nil else { throw CheckError.unreadableEvidence }
            actual[path] = file.standardizedFileURL.resolvingSymlinksKeepingCase()
        }

        let expected = discovery.expectedFiles
        let paths = expected.keys.sorted()
        var matching: [String] = []
        var changed: [String] = []
        var missing: [String] = []
        var unreadable: [String] = []
        var checkedMedia: [URL: (identity: ClassicMHLFile.Identity, onChange: CheckError)] = [:]
        // Checking an unexpected file for a possible move can mean hashing
        // a large clip. Reserve completion until that work and the final
        // identity checks finish. Keep the recorded inventory count intact.
        let lookForMoves = paths.contains { actual[$0] == nil }
            && actual.keys.contains { expected[$0] == nil }
        func report(_ processed: Int, _ path: String?) async {
            if lookForMoves && processed == paths.count { return }
            await progress(Self.progress(processed: processed, total: paths.count, path: path))
        }
        await report(0, nil)

        for (index, path) in paths.enumerated() {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            guard let file = actual[path], let entry = expected[path] else {
                missing.append(path)
                await report(index + 1, path)
                continue
            }
            do {
                if entry.record.kind != .bitMatchReport {
                    // The listed file, not the manifest's spelling under root: on a
                    // filesystem that does not fold Unicode forms they can differ.
                    let mediaURL = file
                    let checked: (matches: Bool, identity: ClassicMHLFile.Identity)
                    do { checked = try await checkInventoryFile(mediaURL, entry: entry) }
                    catch is CancellationError { throw CancellationError() }
                    catch CheckError.unreadableEvidence { throw CheckError.changedDuringCheck }
                    catch let error as CheckError { throw error }
                    catch { throw CheckError.unreadableMedia(path) }
                    checkedMedia[mediaURL] = (checked.identity, .changedDuringCheck)
                    if try checked.matches || Self.isExtendedRecord(file, path: path, entry: entry) { matching.append(path) }
                    else { changed.append(path) }
                } else {
                    let (actualChecksum, identity) = try await readReportedFile(file, entry: entry)
                    checkedMedia[file] = (identity, .changedDuringCheck)
                    if try (actualChecksum.caseInsensitiveCompare(entry.checksum) == .orderedSame
                            && (!entry.isExtendedChain || Self.historyIsIntact(chain: file)))
                        || Self.isExtendedRecord(file, path: path, entry: entry) {
                        matching.append(path)
                    } else {
                        changed.append(path)
                    }
                }
            } catch CheckError.unreadableMedia(_) where Self.isReachable(root) {
                // One bad file must not hide what the others show. Without the
                // folder itself, the drive is gone and the check ends.
                unreadable.append(path)
            }
            await report(index + 1, path)
        }

        try Task.checkCancellation()
        let moves = try await possibleMoves(missing: missing, expected: expected, actual: actual, checked: &checkedMedia) { path in
            await progress(Self.progress(processed: paths.count, total: paths.count,
                                         path: "Checking possible move · \(path)", finishing: true))
        }
        let finalFiles = try await fileAccess.getFileList(from: root)
        try Self.validateList(discovery)
        try Task.checkCancellation()
        try Self.requireUnchangedRecords(discovery, files: finalFiles)
        for (url, checked) in checkedMedia {
            try Task.checkCancellation()
            let current: ClassicMHLFile.Identity
            do {
                current = try ClassicMHLFile.currentIdentity(at: url)
            } catch CheckError.unreadableEvidence {
                throw checked.onChange
            }
            guard current.isUnchanged(from: checked.identity) else { throw checked.onChange }
        }
        let stagingEntries = try workingEntries.nonFileStagingEntries(files: files, root: root)
        let newPaths = Set(actual.keys).union(stagingEntries.keys).subtracting(expected.keys).sorted()
        let used = Set(expected.values.map(\.record.url))
        if lookForMoves {
            try Task.checkCancellation()
            await progress(Self.progress(processed: paths.count, total: paths.count, path: nil))
        }
        return Result(
            root: root,
            matchingPaths: matching,
            changedPaths: changed,
            missingPaths: missing,
            newPaths: newPaths,
            possibleMoves: moves,
            records: discovery.classicEvidence.isEmpty
                ? discovery.records.filter { $0.incompleteReport || used.contains($0.url) } : discovery.records,
            validatedHistoryDirectories: discovery.chainEvidence.map(\.directory),
            recordedAlgorithms: Set(expected.values.lazy.flatMap(\.requiredDigests).map(\.algorithm))
                .sorted { $0.rawValue < $1.rawValue },
            unreadRecords: discovery.unreadRecords,
            unreadablePaths: unreadable
        )
    }

    /// False once the drive that holds this folder is gone.
    static func isReachable(_ folder: URL) -> Bool {
        var info = stat()
        return stat(folder.path, &info) == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    /// A clip that cannot be read says nothing about the saved checksums, so
    /// the error names the clip.
    private func readReportedFile(_ file: URL, entry: ExpectedFile) async throws
        -> (checksum: String, identity: ClassicMHLFile.Identity) {
        let identity: ClassicMHLFile.Identity
        do { identity = try ClassicMHLFile.currentIdentity(at: file) }
        catch is CancellationError { throw CancellationError() }
        catch { throw CheckError.unreadableMedia(entry.relativePath) }
        do {
            return (try await checksumForFile(file, algorithm: entry.algorithm), identity)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CheckError {
            throw error
        } catch {
            try Task.checkCancellation()
            if let current = try? ClassicMHLFile.currentIdentity(at: file), !current.isUnchanged(from: identity) {
                throw CheckError.changedDuringCheck
            }
            throw CheckError.unreadableMedia(entry.relativePath)
        }
    }

    /// Calendar-day wording for the intact verdict. It names no "today": a
    /// result can stay on screen after the day it was checked.
    public static func agePhrase(since copied: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let start = calendar.startOfDay(for: copied)
        let end = calendar.startOfDay(for: now)
        let days = max(0, calendar.dateComponents([.day], from: start, to: end).day ?? 0)
        switch days {
        case 0: return "on the day it was copied"
        case 1: return "1 day after copying"
        default: return "\(days) days after copying"
        }
    }

    // MARK: - BitMatch reports

    private struct ReportPayload: Decodable {
        let timestamp: Date
        let mode: String?
        let verification: Verification?
        let destinations: [Destination]?
        let results: [Item]

        struct Destination: Decodable { let path: String }

        struct Verification: Decodable { let algorithm: String? }
        struct Item: Decodable {
            let target: String?
            let byteCount: Int64?
            let status: String
            let checksum: String?
            let failedOutputMarking: String?
            let recopyOutcome: String?
            let failureReason: String?
            let failureDetail: String?
            let recordedChecksumBeforeFailure: String?
            let published: ExtendedChainFile?

            func validateRetry() throws {
                // Older JSON combined the success label and the failed-copy
                // note without saving the retry outcome. Never drop the row
                // and declare the remaining subset intact.
                if status.hasPrefix(ResultOutcome.verified.statusText + " · failed file ") {
                    throw CheckError.unreadableEvidence
                }
                if ResultRow.isVerifiedStatus(status),
                   ResultRow.hasUnresolvedCopyFailure(marking: failedOutputMarking, retry: recopyOutcome,
                       reason: failureReason, detail: failureDetail, priorChecksum: recordedChecksumBeforeFailure) {
                    throw CheckError.unreadableEvidence
                }
            }
        }
    }

    private static func isBitMatchReport(_ url: URL, under root: URL) -> Bool {
        guard EvidenceReader.isBitMatchNamed(url.lastPathComponent),
              EvidenceReader.isReportFilename(url.lastPathComponent),
              let relative = try? RelativePathResolver(base: root).resolve(url) else { return false }
        let parts = PathContainment.splitComponents(relative)
        return parts.count >= 2 && parts[parts.count - 2].caseInsensitiveCompare("Reports") == .orderedSame
    }

    private enum ReportTarget {
        case local(String)
        case otherBackup(Data)
    }

    /// Copy reports live in the first destination's Reports directory and
    /// describe every backup. Rebase only its recorded root after a move.
    /// Never invent a destination from a volume name or a filename alone.
    private struct ReportPaths {
        let root: String
        let folder: String
        let destinations: [String]

        init(report: URL, root: URL, payload: ReportPayload) throws {
            self.root = PathContainment.comparablePath(root.path)
            let parent = report.deletingLastPathComponent().deletingLastPathComponent()
            folder = PathContainment.comparablePath(parent.resolvingSymlinksKeepingCase().path)
            guard PathContainment.isWithin(folder, root: self.root) else { throw CheckError.unreadableEvidence }
            destinations = try (payload.destinations ?? []).map {
                guard $0.path.utf8.first == 0x2F else { throw CheckError.unreadableEvidence }
                return PathContainment.comparablePath($0.path)
            }
        }

        func target(_ path: String) -> ReportTarget? {
            guard path.utf8.first == 0x2F, !path.utf8.contains(0) else { return nil }
            let absolute = PathContainment.comparablePath(path)
            // A copied report may already be on one of the listed drives.
            // In that case its original primary must not be rebased onto it.
            if let primary = destinations.first, !destinations.contains(folder),
               let tail = PathContainment.relativePath(absolute, under: primary) {
                let moved = folder == "/" ? "/" + tail : folder + "/" + tail
                return PathContainment.relativePath(moved, under: root).map(ReportTarget.local)
            }
            if let relative = PathContainment.relativePath(absolute, under: root) { return .local(relative) }
            guard destinations.contains(where: { PathContainment.relativePath(absolute, under: $0) != nil }) else {
                return nil
            }
            return .otherBackup(Data(absolute.utf8))
        }
    }

    // Newest-digest selection alone loses a failure when the only matching
    // files from an older report also occur in a newer, narrower report.
    private struct ReportCoverage {
        var incomplete: [(record: Record, failures: [ReportTarget?])] = []
        var otherVerifications: [Data: Date] = [:]
        /// Reports cut short, for example by a drive pulled during the write.
        var damaged: [URL] = []
        /// Reports from BitMatch 0.1.0 to 0.1.4, with the files they verified.
        var withoutChecksums: [(url: URL, files: [ReportTarget?])] = []
        var interruptedHistories: [URL] = []
        var unusable: [URL] { damaged + interruptedHistories }

        /// `interrupted` holds the unfinished histories to name. Without it, all are.
        func includeWarnings(in discovery: inout Discovery, interrupted: [URL]? = nil) throws {
            // An old report matters only for a file no other record lists.
            let older = withoutChecksums.filter { report in
                report.files.contains { target in
                    switch target {
                    case .local(let path): discovery.expectedFiles[path] == nil
                    case .otherBackup: false
                    case nil: true
                    }
                }
            }
            discovery.unreadRecords = (discovery.unreadRecords + damaged + (interrupted ?? interruptedHistories)
                + older.map(\.url)).sorted { $0.path < $1.path }
            discovery.interruptedHistories = interruptedHistories
            guard !incomplete.isEmpty else { return }
            let contributing = Set(discovery.records.map(\.url))
            for report in incomplete where !contributing.contains(report.record.url) {
                try Task.checkCancellation()
                let covered = try report.failures.allSatisfy { target in
                    try Task.checkCancellation()
                    switch target {
                    case .local(let path):
                        guard let file = discovery.expectedFiles[path],
                              file.relativePath.utf8.elementsEqual(path.utf8),
                              file.record.kind == .bitMatchReport else { return false }
                        return file.record.date > report.record.date
                    case .otherBackup(let key):
                        guard let verified = otherVerifications[key] else { return false }
                        return verified > report.record.date
                    case nil:
                        return false
                    }
                }
                if !covered { discovery.records.append(report.record) }
            }
        }
    }

    private static func readReport(_ url: URL, root: URL, evidence: inout ReportEvidence,
                                   coverage: inout ReportCoverage) throws -> [ExpectedFile] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try boundedEvidenceData(url)
        evidence.reports[url] = Data(SHA256.hash(data: data))
        guard let payload = try? decoder.decode(ReportPayload.self, from: data) else {
            // A file cut short is not JSON at all. It is named in the result,
            // and does not stop the check of every other card on the drive.
            if (try? JSONSerialization.jsonObject(with: data)) == nil {
                coverage.damaged.append(url)
                return []
            }
            throw CheckError.unreadableEvidence
        }
        guard payload.mode == nil || payload.mode == "copy-and-verify" else { return [] }
        let algorithm = reportAlgorithm(payload.verification?.algorithm)
        let mapping = try ReportPaths(report: url, root: root, payload: payload)
        var failedPaths: [ReportTarget?] = []
        for item in payload.results {
            try Task.checkCancellation()
            try item.validateRetry()
            switch ResultOutcome(statusText: item.status) {
            case .verified, .excludedAppleDouble, .skippedFinderMetadata: break
            default:
                failedPaths.append(item.target.flatMap(mapping.target))
            }
        }
        let record = Record(url: url, date: payload.timestamp, kind: .bitMatchReport, incompleteReport: !failedPaths.isEmpty)
        if record.incompleteReport { coverage.incomplete.append((record, failedPaths)) }
        let verified = payload.results.filter { ResultRow.isVerifiedStatus($0.status) }
        let manifest = try readAdjacentManifest(for: url, mapping: mapping, hasVerifiedFile: !verified.isEmpty, evidence: &evidence)
        // BitMatch 0.1.0 to 0.1.4 saved neither a checksum nor a size with any
        // file, and its checksum list has no folders. Nothing is damaged.
        if !verified.isEmpty, manifest.isEmpty,
           verified.allSatisfy({ $0.checksum == nil && $0.byteCount == nil && $0.published == nil }) {
            coverage.withoutChecksums.append((url, verified.map { $0.target.flatMap(mapping.target) }))
            return []
        }
        var paths = Set<String>()
        return try payload.results.compactMap { item in
            guard ResultRow.isVerifiedStatus(item.status) else { return nil }
            guard let target = item.target.flatMap(mapping.target) else { throw CheckError.unreadableEvidence }
            let relative: String
            switch target {
            case .local(let path):
                relative = path
            case .otherBackup(let key):
                // Evidence for a sibling can resolve its own earlier warning.
                // Do not read the sibling or count it as checked here.
                if let algorithm, let digest = item.checksum, isValid(digest, for: algorithm) {
                    coverage.otherVerifications[key] = max(coverage.otherVerifications[key] ?? .distantPast, record.date)
                }
                return nil
            }
            let manifestValue = manifest[relative]
            // BitMatch added to this file after copying it. The checksum list
            // and this describe the file on the backup, not the card's.
            let published = (manifestValue?.algorithm ?? algorithm) == .sha256 ? item.published : nil
            let value = manifestValue?.checksum ?? published?.sha256 ?? item.checksum
            let selectedAlgorithm = manifestValue?.algorithm ?? algorithm
            guard let selectedAlgorithm else { throw CheckError.unsupportedEvidence }
            guard let value, isValid(value, for: selectedAlgorithm), paths.insert(relative).inserted else {
                throw CheckError.unreadableEvidence
            }
            var expected = ExpectedFile(relativePath: relative, checksum: value.lowercased(), algorithm: selectedAlgorithm, record: record, expectedSize: published?.size ?? item.byteCount)
            expected.isExtendedChain = item.published != nil
            return expected
        }
    }

    private static func reportAlgorithm(_ text: String?) -> Algorithm? {
        guard let text else { return nil }
        let names = text.lowercased().split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let algorithms = names.compactMap { name -> Algorithm? in
            switch name {
            case "sha-256", "sha256": .sha256
            case "md5": .md5
            case "xxh64", "xxhash64": .xxh64
            default: nil
            }
        }
        guard !algorithms.isEmpty, algorithms.count == names.count else { return nil }
        return algorithms.contains(.sha256) ? .sha256 : algorithms.first
    }

    private static func boundedEvidenceData(_ url: URL) throws -> Data {
        do {
            return try EvidenceReader.boundedData(from: url)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CheckError.unreadableEvidence
        }
    }

    private static func companionData(_ url: URL) throws -> Data? {
        // A URL retained since discovery can still carry the old file size.
        // Inspect its current presence before deciding a companion is optional.
        var url = url
        url.removeAllCachedResourceValues()
        do {
            return try EvidenceReader.boundedData(from: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CheckError.unreadableEvidence
        }
    }

    private static func requireUnchangedRecords(_ discovery: Discovery, files: [URL]) throws {
        let publications = try Self.publications(in: files, under: discovery.root)
        guard publications.statuses == discovery.publicationStatuses,
              publications.interrupted == discovery.interruptedHistories else {
            throw CheckError.unreadableEvidence
        }
        try requireUnchangedReports(discovery, files: files)
        try requireUnchangedChains(discovery, files: publications.evidence)
        try requireUnchangedASCInventories(discovery, files: publications.evidence)
        try requireUnchangedClassic(discovery, files: publications.evidence)
    }

    /// Recheck the bytes used at discovery, without decoding potentially
    /// large reports again. The selected inventory and its precedence must
    /// still describe this folder before and after we read its media.
    private static func requireUnchangedReports(_ discovery: Discovery, files: [URL]) throws {
        guard let evidence = discovery.reportEvidence else { return }
        var remaining = evidence.reports
        for url in files {
            try Task.checkCancellation()
            guard isBitMatchReport(url, under: discovery.root) else { continue }
            guard let expected = remaining.removeValue(forKey: url),
                  Data(SHA256.hash(data: try boundedEvidenceData(url))) == expected else {
                throw CheckError.changedDuringCheck
            }
        }
        guard remaining.isEmpty else { throw CheckError.changedDuringCheck }
        for (url, expected) in evidence.companions {
            try Task.checkCancellation()
            let data = try companionData(url)
            guard ReportEvidence.Companion(data) == expected else { throw CheckError.changedDuringCheck }
        }
    }

    private static func readAdjacentManifest(for report: URL, mapping: ReportPaths, hasVerifiedFile: Bool,
                                             evidence: inout ReportEvidence) throws -> [String: (checksum: String, algorithm: Algorithm)] {
        let base = report.deletingPathExtension()
        let choices: [(String, Algorithm)] = [("sha-256.txt", .sha256), ("md5.txt", .md5), ("xxh64.txt", .xxh64)]
        var selected: [String: (checksum: String, algorithm: Algorithm)] = [:]
        for (suffix, algorithm) in choices {
            let url = base.appendingPathExtension(suffix)
            let data = try companionData(url)
            evidence.companions[url] = ReportEvidence.Companion(data)
            guard let data else { continue }
            guard let decoded = String(data: data, encoding: .utf8) else { throw CheckError.unreadableEvidence }
            let text = decoded.hasPrefix("\u{feff}") ? String(decoded.dropFirst()) : decoded
            var values: [String: (String, Algorithm)] = [:]
            var recordCount = 0
            // Other line breaks, such as a lone CR, can be part of a file name.
            for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                try Task.checkCancellation()
                let raw = String(line)
                if raw.hasPrefix("#") || raw.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                let escaped = raw.hasPrefix("\\")
                let content = escaped ? String(raw.dropFirst()) : raw
                guard let separator = content.range(of: "  ") else { throw CheckError.unreadableEvidence }
                let checksum = String(content[..<separator.lowerBound])
                var path = String(content[separator.upperBound...])
                if escaped {
                    path = unescapeManifestPath(path)
                }
                guard isValid(checksum, for: algorithm), !path.isEmpty else { throw CheckError.unreadableEvidence }
                recordCount += 1
                if case .local(let relative) = mapping.target(path) {
                    if let previous = values[relative], previous.0 != checksum.lowercased() {
                        throw CheckError.unreadableEvidence
                    }
                    values[relative] = (checksum.lowercased(), algorithm)
                }
            }
            // A header-only manifest is legitimate when the report has no
            // verified files. With verified files it is incomplete evidence.
            if hasVerifiedFile && recordCount == 0 { throw CheckError.unreadableEvidence }
            if selected.isEmpty && !values.isEmpty { selected = values }
        }
        return selected
    }

    private static func unescapeManifestPath(_ path: String) -> String {
        var result = ""
        var index = path.startIndex
        while index < path.endIndex {
            let character = path[index]
            guard character == "\\" else {
                result.append(character)
                index = path.index(after: index)
                continue
            }
            let nextIndex = path.index(after: index)
            guard nextIndex < path.endIndex else {
                result.append(character)
                break
            }
            let next = path[nextIndex]
            if next == "n" { result.append("\n") }
            else if next == "\\" { result.append("\\") }
            else {
                result.append("\\")
                result.append(next)
            }
            index = path.index(after: nextIndex)
        }
        return result
    }

    // MARK: - Classic MHL content checks

    /// Every `.mhl` outside `ascmhl` and Reports folders, not yet opened.
    private static func standaloneRecords(in files: [URL], under root: URL) -> [URL] {
        let resolver = RelativePathResolver(base: root)
        return files.filter { url in
            url.pathExtension.caseInsensitiveCompare("mhl") == .orderedSame
                && (try? resolver.resolve(url)).map { !isReservedEvidence(PathContainment.splitComponents($0)) } ?? true
        }
    }

    private static func classicCandidates(in files: [URL], under root: URL) throws -> [URL] {
        let resolver = RelativePathResolver(base: root)
        var candidates: [URL] = []
        for url in files {
            try Task.checkCancellation()
            guard url.pathExtension.caseInsensitiveCompare("mhl") == .orderedSame else { continue }
            let relative = try resolver.resolve(url)
            guard !isReservedEvidence(PathContainment.splitComponents(relative)) else { continue }
            if try isMHLMetadataCompanion(url) { continue }
            candidates.append(url.standardizedFileURL)
            guard candidates.count <= 1024 else { throw CheckError.unsupportedEvidence }
        }
        try Task.checkCancellation()
        return candidates.sorted { $0.path < $1.path }
    }

    private static func discoverClassic(in files: [URL], under root: URL,
                                        publicationStatuses: [URL]) throws -> Discovery {
        let candidates = try classicCandidates(in: files, under: root)
        guard !candidates.isEmpty else { throw CheckError.notFound }
        let candidateSet = Set(candidates)
        let resolver = RelativePathResolver(base: root)
        var snapshots: [ClassicMHLReader.Snapshot] = []
        var expected: [String: ExpectedFile] = [:]
        var records: [Record] = []
        var evidenceBytes: Int64 = 0
        for url in candidates {
            try Task.checkCancellation()
            let snapshot = try ClassicMHLReader.read(at: url)
            let (total, overflow) = evidenceBytes.addingReportingOverflow(snapshot.identity.size)
            guard !overflow, total <= EvidenceReader.maxReportBytes else { throw CheckError.unsupportedEvidence }
            evidenceBytes = total
            snapshots.append(snapshot)
            let record = Record(url: url, date: snapshot.recordedDate ?? .distantPast, kind: .classicMHL)
            records.append(record)
            // Use lexical manifest-relative paths. Resolving a named media
            // symlink here could silently check its target under another name.
            let manifestPath = try resolver.resolve(url)
            // A leading combining mark in the filename can join the preceding
            // slash in Swift. Losing that separator checks a different folder.
            guard let parts = PathContainment.validatedRelativeComponents(manifestPath) else {
                throw CheckError.unreadableEvidence
            }
            let prefix = parts.dropLast().joined(separator: "/")
            for file in snapshot.files {
                try Task.checkCancellation()
                let relative = prefix.isEmpty ? file.path : prefix + "/" + file.path
                guard safeRecordedPath(relative) != nil,
                      !candidateSet.contains(root.appendingPathComponent(relative).standardizedFileURL),
                      let primary = file.digests.first else { throw CheckError.unsupportedEvidence }
                if let previous = expected[relative] {
                    guard previous.expectedSize == file.size,
                          previous.relativePath.utf8.elementsEqual(relative.utf8) else {
                        throw CheckError.unreadableEvidence
                    }
                    var combined = previous.requiredDigests
                    for digest in file.digests {
                        if let sameAlgorithm = combined.first(where: { $0.algorithm == digest.algorithm }) {
                            guard sameAlgorithm.value == digest.value else { throw CheckError.unreadableEvidence }
                        } else { combined.append(digest) }
                    }
                    expected[relative] = ExpectedFile(relativePath: relative, checksum: previous.checksum,
                        algorithm: previous.algorithm, record: previous.record,
                        requiredDigests: combined, expectedSize: file.size)
                } else {
                    expected[relative] = ExpectedFile(relativePath: relative, checksum: primary.value,
                        algorithm: primary.algorithm, record: record,
                        requiredDigests: file.digests, expectedSize: file.size)
                }
                guard expected.count <= 100_000 else { throw CheckError.unsupportedEvidence }
            }
        }
        guard !expected.isEmpty else { throw CheckError.unreadableEvidence }
        do { try SafetyValidator.validatePortableRelativePaths(Array(expected.keys)) }
        catch { throw CheckError.unreadableEvidence }
        var discovery = Discovery(root: root, expectedFiles: expected,
            records: records, publicationStatuses: publicationStatuses)
        discovery.classicEvidence = snapshots
        return discovery
    }

    private static func requireUnchangedClassic(_ discovery: Discovery, files: [URL]) throws {
        guard discovery.records.contains(where: { $0.kind == .classicMHL }) else { return }
        guard !discovery.classicEvidence.isEmpty,
              try classicCandidates(in: files, under: discovery.root).filter({ !discovery.recordsSetAside.contains($0) })
                == discovery.classicEvidence.map(\.url).sorted(by: { $0.path < $1.path }) else {
            throw CheckError.unreadableEvidence
        }
        try ClassicMHLReader.requireUnchanged(discovery.classicEvidence)
    }

    private func checkInventoryFile(_ url: URL, entry: ExpectedFile) async throws
        -> (matches: Bool, identity: ClassicMHLFile.Identity) {
        guard (entry.record.kind != .classicMHL || entry.expectedSize != nil),
              !entry.requiredDigests.isEmpty,
              entry.requiredDigests.allSatisfy({
                  Self.isValid($0.value, for: $0.algorithm)
              }) else { throw CheckError.unsupportedEvidence }
        let file: ClassicMHLFile
        do { file = try ClassicMHLFile(url: url) }
        catch { throw CheckError.unreadableMedia(entry.relativePath) }
        guard entry.expectedSize == nil || file.identity.size == entry.expectedSize else {
            try file.validateUnchanged()
            return (false, file.identity)
        }
        let needsMD5 = entry.requiredDigests.contains { $0.algorithm == .md5 }
        let needsC4 = entry.requiredDigests.contains { $0.algorithm == .c4 }
        let needsSHA1 = entry.requiredDigests.contains { $0.algorithm == .sha1 }
        let needsSHA256 = entry.requiredDigests.contains { $0.algorithm == .sha256 }
        let needsXXH64 = entry.requiredDigests.contains { $0.algorithm == .xxh64 }
        let xxh3 = try entry.requiredDigests.contains { $0.algorithm == .xxh3 } ? ASCXXHash(.short) : nil
        let xxh128 = try entry.requiredDigests.contains { $0.algorithm == .xxh128 } ? ASCXXHash(.long) : nil
        // Preserve the existing cache policy for each reader. Classic and
        // xxHash checks require this flag; SHA/MD5 ASC checks use best effort.
        if !UncachedReads.begin(file.handle.fileDescriptor),
           entry.record.kind == .classicMHL || needsXXH64 || xxh3 != nil || xxh128 != nil {
            throw CheckError.unreadableMedia(entry.relativePath)
        }
        var md5 = Insecure.MD5()
        var c4 = SHA512()
        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()
        var xxh64 = XXH64.State()
        var bytesRead: Int64 = 0
        while true {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            let remaining = file.identity.size - bytesRead
            let count = try autoreleasepool { () throws -> Int in
                let data = try file.handle.read(upToCount: Int(min(1_048_576, remaining)) + 1) ?? Data()
                guard data.count <= remaining else { throw CheckError.unreadableEvidence }
                if needsMD5 { md5.update(data: data) }
                if needsC4 { c4.update(data: data) }
                if needsSHA1 { sha1.update(data: data) }
                if needsSHA256 { sha256.update(data: data) }
                if needsXXH64 { xxh64.update(data) }
                try xxh3?.update(data)
                try xxh128?.update(data)
                return data.count
            }
            if count == 0 { break }
            bytesRead += Int64(count)
            try await inventoryChunkRead?(url, bytesRead)
        }
        try Task.checkCancellation()
        try file.validateUnchanged()
        guard bytesRead == file.identity.size else { throw CheckError.unreadableEvidence }
        let md5Value = needsMD5 ? md5.finalize().map { String(format: "%02x", $0) }.joined() : ""
        let c4Value = needsC4 ? ASCMHLGenerator.c4(digest: c4.finalize()) : ""
        let sha1Value = needsSHA1 ? sha1.finalize().map { String(format: "%02x", $0) }.joined() : ""
        let sha256Value = needsSHA256 ? sha256.finalize().map { String(format: "%02x", $0) }.joined() : ""
        let xxh64Value = needsXXH64 ? String(format: "%016llx", xxh64.finalize()) : ""
        let matches = entry.requiredDigests.allSatisfy { digest in
            let actual: String
            switch digest.algorithm {
            case .md5: actual = md5Value
            case .sha1: actual = sha1Value
            case .c4: return digest.value == c4Value // Base58 is case-sensitive.
            case .sha256: actual = sha256Value
            case .xxh64: actual = xxh64Value
            case .xxh3: actual = xxh3?.hex ?? ""
            case .xxh128: actual = xxh128?.hex ?? ""
            }
            return digest.value.caseInsensitiveCompare(actual) == .orderedSame
        }
        return (matches, file.identity)
    }

    // MARK: - ASC MHL

    private static func isMHLHistory(_ url: URL, under root: URL) -> Bool {
        guard url.pathExtension.caseInsensitiveCompare("mhl") == .orderedSame,
              let relative = try? RelativePathResolver(base: root).resolve(url) else { return false }
        return PathContainment.splitComponents(relative).dropLast().contains {
            $0.caseInsensitiveCompare("ascmhl") == .orderedSame
        }
    }

    private static func isPublicationStatus(_ url: URL, under root: URL) -> Bool {
        guard url.lastPathComponent.caseInsensitiveCompare(ASCMHLGenerator.publicationStatusName) == .orderedSame,
              let relative = try? RelativePathResolver(base: root).resolve(url) else { return false }
        let parts = PathContainment.splitComponents(relative)
        return parts.count >= 2 && parts[parts.count - 2].caseInsensitiveCompare("ascmhl") == .orderedSame
    }

    private struct Publications {
        /// Statuses that vouch for a complete history.
        let statuses: [URL]
        /// `ascmhl` folders whose status is missing or does not vouch for them.
        let interrupted: [URL]
        /// All files outside those folders.
        let evidence: [URL]
    }

    /// An `ascmhl` folder that BitMatch did not finish writing is no evidence.
    /// It is set aside and named, so the other cards can still be checked.
    private static func publications(in files: [URL], under root: URL) throws -> Publications {
        let statuses = files.filter { isPublicationStatus($0, under: root) }.sorted { $0.path < $1.path }
        let statusDirectories = Set(statuses.map { $0.deletingLastPathComponent().path })
        var interrupted: [String: URL] = [:]
        for url in files.filter({ url in
            let name = url.lastPathComponent.lowercased()
            return (name.hasPrefix(ASCMHLGenerator.fatManifestPrefix.lowercased())
                    || name.hasPrefix(ASCMHLGenerator.directClaimManifestPrefix.lowercased()))
                && isMHLHistory(url, under: root)
        }) {
            let directory = url.deletingLastPathComponent()
            if !statusDirectories.contains(directory.path) { interrupted[directory.path] = directory }
        }
        var complete: [URL] = []
        for status in statuses {
            if try ASCMHLGenerator.publicationIsComplete(at: status) { complete.append(status) }
            else {
                let directory = status.deletingLastPathComponent()
                interrupted[directory.path] = directory
            }
        }
        let prefixes = interrupted.keys.map { $0 + "/" }
        return Publications(
            statuses: complete,
            interrupted: interrupted.values.sorted { $0.path < $1.path },
            evidence: prefixes.isEmpty ? files : files.filter { file in
                !prefixes.contains { file.path.utf8.starts(with: $0.utf8) }
            }
        )
    }

    private static func chainCandidates(in files: [URL], under root: URL) -> [URL] {
        files.filter { isMHLHistory($0, under: root) || ($0.lastPathComponent.caseInsensitiveCompare("ascmhl_chain.xml") == .orderedSame
            && $0.deletingLastPathComponent().lastPathComponent.caseInsensitiveCompare("ascmhl") == .orderedSame) }
    }

    private static func validateHistoryChains(in histories: [URL]) throws -> [ASCMHLChainValidator.Snapshot] {
        let directories = Set(histories.map { $0.deletingLastPathComponent() }).sorted { $0.path < $1.path }
        var chains: [ASCMHLChainValidator.Snapshot] = []
        for directory in directories {
            try Task.checkCancellation()
            // A case variant on a case-sensitive volume must not downgrade a
            // damaged chain into legacy content-only evidence.
            let chainNames = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.caseInsensitiveCompare("ascmhl_chain.xml") == .orderedSame }
            guard chainNames.count <= 1, chainNames.allSatisfy({ $0.lastPathComponent == "ascmhl_chain.xml" }) else {
                throw CheckError.unsupportedEvidence
            }
            // Legacy inventories without a chain remain content-only evidence.
            let chain = directory.appendingPathComponent("ascmhl_chain.xml")
            var info = stat()
            if lstat(chain.path, &info) == 0 {
                chains.append(try ASCMHLChainValidator.validate(directory: directory))
            } else if errno != ENOENT { throw CheckError.unreadableEvidence }
        }
        return chains
    }

    private static func requireUnchangedChains(_ discovery: Discovery, files: [URL]) throws {
        // Report-only discovery does not acquire an ASC-chain claim. FAT
        // publication status is still validated separately before reports.
        guard discovery.records.contains(where: { $0.kind == .ascMHL }) else { return }
        let histories = chainCandidates(in: files, under: discovery.root)
            .filter { !discovery.recordsSetAside.contains($0.standardizedFileURL) }
        guard try validateHistoryChains(in: histories) == discovery.chainEvidence else { throw CheckError.unreadableEvidence }
    }

    private static func requireUnchangedASCInventories(_ discovery: Discovery, files: [URL]) throws {
        guard !discovery.ascEvidence.isEmpty else {
            if discovery.records.contains(where: { $0.kind == .ascMHL }) { throw CheckError.unreadableEvidence }
            return
        }
        var current = Set<URL>()
        for url in files where isMHLHistory(url, under: discovery.root) {
            if discovery.recordsSetAside.contains(url.standardizedFileURL) { continue }
            if try isMHLMetadataCompanion(url) { continue }
            current.insert(url.standardizedFileURL.resolvingSymlinksKeepingCase())
        }
        let expected = Set(discovery.ascEvidence.map { $0.url.standardizedFileURL.resolvingSymlinksKeepingCase() })
        guard current == expected else { throw CheckError.unreadableEvidence }
        for evidence in discovery.ascEvidence {
            try Task.checkCancellation()
            let file = try ClassicMHLFile(url: evidence.url)
            guard file.identity == evidence.identity else { throw CheckError.unreadableEvidence }
            let bytes = try file.boundedData(maxBytes: EvidenceReader.maxReportBytes)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == evidence.sha256 else { throw CheckError.unreadableEvidence }
        }
    }

    struct RecordedFile { let path: String; let size: Int64?; let digests: [Digest] }

    /// What each generation of a validated history says, oldest first.
    static func recordedFiles(in snapshot: ASCMHLChainValidator.Snapshot, root: URL) throws -> [[RecordedFile]] {
        let root = root.standardizedFileURL.resolvingSymlinksKeepingCase()
        let directory = root.appendingPathComponent("ascmhl", isDirectory: true)
        return try snapshot.names.enumerated().map { index, name in
            try readMHL(directory.appendingPathComponent(name), root: root, generation: index + 1,
                        expectedDigest: snapshot.evidence[name]?.sha256)
                .entries.map { RecordedFile(path: $0.relativePath, size: $0.expectedSize, digests: $0.requiredDigests) }
        }
    }

    private static func historyIsIntact(chain file: URL) throws -> Bool {
        let bytes = try ClassicMHLFile(url: file).boundedData(maxBytes: ASCMHLChainValidator.maxChainBytes)
        return try ASCMHLExtension.addedEntriesAreIntact(bytes, in: file.deletingLastPathComponent()) != nil
    }

    /// The report recorded the card's ASC MHL chain, and BitMatch then added
    /// its own entry to the copy. The card's part must still be exact, and
    /// the added entries intact.
    private static func isExtendedRecord(_ file: URL, path: String, entry: ExpectedFile) throws -> Bool {
        guard entry.algorithm == .sha256, let size = entry.expectedSize else { return false }
        return try ASCMHLExtension.isIntact(at: file, relativePath: path, size: size, sha256: entry.checksum)
    }

    private static func isMHLMetadataCompanion(_ url: URL, allowsResourceFork: Bool = true) throws -> Bool {
        guard url.lastPathComponent.hasPrefix("._") else { return false }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw CheckError.unreadableEvidence
        }
        let entry = FileEntry(url: url, relativePath: url.lastPathComponent, size: Int64(size))
        return try !AppleDoubleSelection.companions(in: [entry], allowsResourceFork: allowsResourceFork).isEmpty
    }

    private static func readMHL(_ url: URL, root: URL, generation: Int? = nil, expectedDigest: String? = nil) throws -> (entries: [ExpectedFile], evidence: ASCInventoryEvidence) {
        let file = try ClassicMHLFile(url: url)
        let bytes = try file.boundedData(maxBytes: EvidenceReader.maxReportBytes)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        if let expectedDigest {
            guard digest == expectedDigest else { throw CheckError.unreadableEvidence }
        }
        let parser = XMLParser(data: bytes)
        let delegate = MHLParser()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let parsed = parser.parse()
        try Task.checkCancellation()
        if let failure = delegate.failure { throw failure }
        guard parsed else { throw CheckError.unreadableEvidence }
        // Unknown structure is noted without stopping the parse, so a file
        // that is also damaged still reports as damaged.
        if delegate.unsupportedStructure { throw CheckError.unsupportedEvidence }
        let fallbackDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let record = Record(url: url, date: delegate.creationDate ?? fallbackDate, kind: .ascMHL, generation: generation)
        // ASC paths belong to the folder containing ascmhl/, not whichever
        // ancestor the user selected in Check.
        let historyRoot = url.deletingLastPathComponent().deletingLastPathComponent()
        var paths = Set<String>()
        let entries = try delegate.items.map { item in
            guard let path = safeRecordedPath(item.path),
                  let relative = relativePath(historyRoot.appendingPathComponent(path).path, root: root),
                  paths.insert(relative).inserted else { throw CheckError.unreadableEvidence }
            let supplied: [(Algorithm, String?)] = [(.sha256, item.sha256), (.md5, item.md5), (.xxh64, item.xxh64),
                (.xxh3, item.xxh3), (.xxh128, item.xxh128), (.sha1, item.sha1), (.c4, item.c4)]
            let digests = try supplied.compactMap { pair -> Digest? in
                let (algorithm, value) = pair
                guard let value else { return nil }
                guard isValid(value, for: algorithm) else { throw CheckError.unreadableEvidence }
                return Digest(algorithm: algorithm, value: algorithm == .c4 ? value : value.lowercased())
            }
            guard let primary = digests.first else { throw CheckError.unsupportedEvidence }
            return ExpectedFile(relativePath: relative, checksum: primary.value, algorithm: primary.algorithm,
                                record: record, requiredDigests: digests, expectedSize: item.expectedSize)
        }
        return (entries, ASCInventoryEvidence(url: url, identity: file.identity, sha256: digest))
    }

    private final class MHLParser: NSObject, XMLParserDelegate {
        struct Item {
            var path = ""
            var sha256: String?
            var md5: String?
            var xxh64: String?
            var xxh3: String?
            var xxh128: String?
            var sha1: String?
            var c4: String?
            var expectedSize: Int64?
        }
        var items: [Item] = []
        var creationDate: Date?
        var failure: CheckError?
        private var item: Item?
        private var stack: [String] = []
        private var text = ""
        private var fields = Set<String>()
        private let namespace = "urn:ASC:MHL:v2.0"

        private func reject(_ parser: XMLParser, _ error: CheckError) {
            failure = error
            parser.abortParsing()
        }

        private static let directoryDigestNames: Set<String> = [
            "md5", "sha1", "sha256", "sha-256", "xxh64", "xxhash64", "xxh128", "xxh3", "c4",
        ]

        /// Set by structure the parser does not understand. Parsing continues
        /// so well-formedness errors still take precedence as "damaged".
        private(set) var unsupportedStructure = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if Task.isCancelled { parser.abortParsing(); return }
            let name = elementName.lowercased()
            if stack.isEmpty && (name != "hashlist" || namespaceURI != namespace || attributeDict["version"] != "2.0") {
                reject(parser, .unsupportedEvidence)
                return
            }
            // A later ASC generation can move a file or whole directory and
            // record the old location in previousPath. Until Check interprets
            // that history, treating each generation as unrelated file paths
            // would incorrectly call valid renamed media "missing". Child-history
            // references also require lineage semantics outside this flat slice.
            if ["previouspath", "references", "hashlistreference"].contains(name) {
                reject(parser, .unsupportedEvidence)
                return
            }
            stack.append(name)
            text = ""
            // Nothing legitimate nests this deep; a crafted file must not
            // make the parser walk thousands of levels.
            guard stack.count <= 16 else { reject(parser, .unreadableEvidence); return }
            // Every structural context has an allowlist. Unknown structure is
            // unsupported evidence, never skipped: a record hidden inside an
            // element the parser does not understand must not leave the rest
            // of the manifest looking intact.
            // A root `metadata` element is the schema's slot for a writer's own
            // notes. It holds no file records, so it is read past.
            if stack.count == 2, !["creatorinfo", "processinfo", "hashes", "metadata"].contains(name) {
                unsupportedStructure = true; return
            }
            if stack.count == 3, stack[1] == "hashes", name != "hash", name != "directoryhash" {
                unsupportedStructure = true; return
            }
            if stack.count >= 4, stack[2] == "directoryhash" {
                let allowed: Bool
                switch stack.count {
                case 4: allowed = ["path", "content", "structure"].contains(name)
                case 5:
                    // Only digest leaves, in the ASC namespace, live under
                    // content and structure.
                    allowed = ["content", "structure"].contains(stack[3])
                        && Self.directoryDigestNames.contains(name)
                        && namespaceURI == namespace
                default: allowed = false
                }
                if !allowed { unsupportedStructure = true; return }
            }
            if stack == ["hashlist", "hashes", "hash"] {
                guard namespaceURI == namespace else { reject(parser, .unsupportedEvidence); return }
                item = Item()
                fields.removeAll()
            } else if item != nil, stack.count == 4 {
                guard namespaceURI == namespace else { reject(parser, .unsupportedEvidence); return }
                let field = name == "sha-256" ? "sha256" : (name == "xxhash64" ? "xxh64" : name)
                guard fields.insert(field).inserted else { reject(parser, .unreadableEvidence); return }
                guard ["path", "metadata", "sha256", "md5", "xxh64", "xxhash64", "xxh3", "xxh128", "sha1", "c4"].contains(name) || name == "sha-256" else {
                    reject(parser, .unsupportedEvidence); return
                }
                if name == "path", let size = attributeDict["size"] {
                    guard let parsed = Int64(size), parsed >= 0 else { reject(parser, .unreadableEvidence); return }
                    item?.expectedSize = parsed
                }
                if name != "path", name != "metadata", name != "previouspath",
                   let action = attributeDict["action"], !["original", "verified"].contains(action) {
                    reject(parser, .unsupportedEvidence)
                }
            } else if item != nil, stack.count > 4, stack[3] != "metadata" {
                reject(parser, .unreadableEvidence)
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard let value = String(data: CDATABlock, encoding: .utf8) else { reject(parser, .unreadableEvidence); return }
            text += value
        }
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            reject(parser, .unsupportedEvidence)
        }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
            reject(parser, .unsupportedEvidence)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            defer { if !stack.isEmpty { stack.removeLast() }; text = "" }
            let name = elementName.lowercased()
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if item != nil, stack.count == 4 {
                switch name {
                case "path": item?.path = text // Filename whitespace is data.
                case "sha256", "sha-256": item?.sha256 = value
                case "md5": item?.md5 = value
                case "xxh64", "xxhash64": item?.xxh64 = value
                case "xxh3": item?.xxh3 = value
                case "xxh128": item?.xxh128 = value
                case "sha1": item?.sha1 = value
                case "c4": item?.c4 = value
                default: break
                }
            } else if stack == ["hashlist", "hashes", "hash"] {
                if let item { items.append(item) }
                item = nil
            } else if stack == ["hashlist", "creatorinfo", "creationdate"] {
                creationDate = ISO8601DateFormatter().date(from: value)
            }
        }
    }

    /// The names in a record whose checksums cannot be used. Nothing here
    /// proves a file: it only shows which files the record is about.
    private final class NamedPaths: NSObject, XMLParserDelegate {
        /// Elements that name one file or one other record each.
        private static let entries: Set<[String]> = [
            ["hashlist", "hash"], ["hashlist", "hashes", "hash"],
            ["hashlist", "references", "hashlistreference"], ["ascmhldirectory", "hashlist"],
        ]
        private static let containers: Set<[String]> = [
            ["hashlist"], ["hashlist", "hashes"], ["hashlist", "references"], ["ascmhldirectory"],
        ]
        /// Elements that name no file. The last three are BitMatch 0.1.4's.
        private static let notes: Set<[String]> = [
            ["hashlist", "creationdate"], ["hashlist", "creatorinfo"], ["hashlist", "processinfo"],
            ["hashlist", "hedge"], ["hashlist", "metadata"], ["hashlist", "hashes", "directoryhash"],
            ["hashlist", "source"], ["hashlist", "destination"], ["hashlist", "hashalgorithm"],
        ]
        private var names: [String] = []
        private var isComplete = true
        private var stack: [String] = []
        private var name: String?
        private var text = ""

        /// Nil unless the whole record can be read and every entry has a name.
        static func read(_ url: URL) throws -> [String]? {
            let data: Data
            do { data = try EvidenceReader.boundedData(from: url) }
            catch is CancellationError { throw CancellationError() }
            catch { return nil }
            let delegate = NamedPaths()
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            let parsed = parser.parse()
            try Task.checkCancellation()
            return parsed && delegate.isComplete && !delegate.names.isEmpty ? delegate.names : nil
        }

        private func giveUp(_ parser: XMLParser) {
            isComplete = false
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            if Task.isCancelled { giveUp(parser); return }
            let parent = stack
            stack.append(elementName.lowercased())
            text = ""
            if Self.entries.contains(stack) { name = nil; return }
            // An element nobody knows could hold more files.
            if parent.isEmpty || Self.containers.contains(parent),
               !Self.containers.contains(stack), !Self.notes.contains(stack) { giveUp(parser) }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            guard let value = String(data: data, encoding: .utf8) else { giveUp(parser); return }
            text += value
        }
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { giveUp(parser) }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
            giveUp(parser)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            if Self.entries.contains(stack) {
                guard let name else { giveUp(parser); return }
                names.append(name)
            } else if Self.entries.contains(Array(stack.dropLast())), ["path", "file"].contains(stack.last) {
                guard name == nil else { giveUp(parser); return }
                name = text // Filename whitespace is data.
            }
            stack.removeLast()
            text = ""
        }
    }

    // MARK: - Hashing and shared rules

    private func checksumForFile(_ url: URL, algorithm: Algorithm) async throws -> String {
        switch algorithm {
        case .sha256:
            return try await checksum.generateChecksum(for: url, type: .sha256, progressCallback: nil)
        case .md5:
            return try await checksum.generateChecksum(for: url, type: .md5, progressCallback: nil)
        case .sha1:
            return try await checksum.generateChecksum(for: url, type: .sha1, progressCallback: nil)
        case .xxh64:
            return try await XXH64.checksum(of: url)
        case .xxh3, .xxh128, .c4:
            // ASC-only tags go through the pinned, all-digests reader.
            throw CheckError.unsupportedEvidence
        }
    }

    private static func makeDiscovery(root: URL, entries: [ExpectedFile], publicationStatuses: [URL]) -> Discovery {
        // Resolve generations within each history in chain order, independent
        // of timestamps supplied by a different computer's clock. Then retain
        // the existing date precedence between separate evidence roots.
        let groups = Dictionary(grouping: entries) { $0.record.url.deletingLastPathComponent() }
        var selected: [ExpectedFile] = []
        for group in groups.values {
            let sorted = group.sorted {
                if let left = $0.record.generation, let right = $1.record.generation, left != right { return left < right }
                if $0.record.date != $1.record.date { return $0.record.date < $1.record.date }
                return $0.record.url.path < $1.record.url.path
            }
            var latest: [String: ExpectedFile] = [:]
            for entry in sorted {
                latest[entry.relativePath] = mergedEvidence(entry, over: latest[entry.relativePath])
            }
            selected.append(contentsOf: latest.values)
        }
        let sorted = selected.sorted {
            if $0.record.date != $1.record.date { return $0.record.date < $1.record.date }
            return $0.record.url.path < $1.record.url.path
        }
        var expected: [String: ExpectedFile] = [:]
        for entry in sorted { expected[entry.relativePath] = mergedEvidence(entry, over: expected[entry.relativePath]) }
        // Every file in a report/history shares its record URL. Collect each
        // contributing record once, after choosing the newest evidence per file.
        var recordsByURL: [URL: Record] = [:]
        for entry in expected.values { recordsByURL[entry.record.url] = entry.record }
        let records = recordsByURL.values.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.url.path < $1.url.path
        }
        return Discovery(root: root, expectedFiles: expected, records: records, publicationStatuses: publicationStatuses)
    }

    /// Later MHL evidence for a path keeps every digest and size earlier
    /// generations or other histories supplied. Discovery already rejected
    /// conflicting values, so an algorithm the later record lacks is still
    /// required: date order must never discard a recorded digest.
    private static func mergedEvidence(_ entry: ExpectedFile, over previous: ExpectedFile?) -> ExpectedFile {
        guard entry.record.kind != .bitMatchReport, let previous, previous.record.kind == entry.record.kind else { return entry }
        var digests = entry.requiredDigests
        for digest in previous.requiredDigests where !digests.contains(where: { $0.algorithm == digest.algorithm }) {
            digests.append(digest)
        }
        return ExpectedFile(relativePath: entry.relativePath,
            checksum: entry.checksum, algorithm: entry.algorithm, record: entry.record,
            requiredDigests: digests, expectedSize: entry.expectedSize ?? previous.expectedSize)
    }

    private static func progress(processed: Int, total: Int, path: String?, finishing: Bool = false) -> OperationProgress {
        let fraction = total == 0 ? 1 : Double(processed) / Double(total)
        return OperationProgress(
            overallProgress: finishing ? min(0.99, fraction) : fraction,
            currentFile: path,
            filesProcessed: processed,
            totalFiles: total,
            currentStage: .verifying,
            speed: nil
        )
    }

    private static func relativePath(_ path: String, root: URL) -> String? {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksKeepingCase()
        guard PathContainment.isStrictlyWithin(url.path, root: root.path) else { return nil }
        return try? RelativePathResolver(base: root).resolve(url)
    }

    private static func safeRecordedPath(_ path: String) -> String? {
        PathContainment.validatedRelativeComponents(path) != nil ? path : nil
    }

    private static func isReservedEvidence(_ parts: [String]) -> Bool {
        guard let leaf = parts.last, !leaf.isEmpty else { return true }
        return parts.contains {
            $0.caseInsensitiveCompare("Reports") == .orderedSame || $0.caseInsensitiveCompare("ascmhl") == .orderedSame
        }
    }

    private static func resemblesWorkingEntry(_ parts: [String]) -> Bool {
        parts.contains {
            $0.utf8.starts(with: ".unsettled-".utf8) || $0.utf8.starts(with: ".bitmatch-staging-".utf8)
        }
    }

    private static func isValid(_ value: String, for algorithm: Algorithm) -> Bool {
        let expectedLength: Int
        switch algorithm {
        case .c4:
            return value.utf8.count == 90 && value.hasPrefix("c4") &&
                value.dropFirst(2).utf8.allSatisfy { ASCMHLGenerator.c4Alphabet.utf8.contains($0) }
        case .sha256: expectedLength = 64
        case .sha1: expectedLength = 40
        case .md5, .xxh128: expectedLength = 32
        case .xxh64, .xxh3: expectedLength = 16
        }
        return value.count == expectedLength && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}

enum XXH64 {
    private static let prime1: UInt64 = 11_400_714_785_074_694_791
    private static let prime2: UInt64 = 14_029_467_366_897_019_727
    private static let prime3: UInt64 = 1_609_587_929_392_839_161
    private static let prime4: UInt64 = 9_650_029_242_287_828_579
    private static let prime5: UInt64 = 2_870_177_450_012_600_261

    private struct Snapshot: Equatable {
        let size: Int64
        let modificationDate: Date?
        let fileNumber: UInt64?
    }

    static func checksum(of url: URL) async throws -> String {
        let initial = try snapshot(url)
        let handle = try FileHandle.openRegularFile(at: url)
        defer { try? handle.close() }
        #if canImport(Darwin)
        guard UncachedReads.begin(handle.fileDescriptor) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        #endif
        var state = State()
        var bytesRead: Int64 = 0
        while true {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            // Check can hash a whole clip without a suspension. Release each
            // Foundation read buffer before asking for the next chunk.
            let chunkCount = try autoreleasepool { () throws -> Int in
                let data = try handle.read(upToCount: 1_048_576) ?? Data()
                if !data.isEmpty { state.update(data) }
                return data.count
            }
            if chunkCount == 0 { break }
            bytesRead += Int64(chunkCount)
        }
        guard bytesRead == initial.size, try snapshot(url) == initial else {
            throw NSError(
                domain: "SavedChecksumCheck",
                code: -11,
                userInfo: [NSLocalizedDescriptionKey: "File changed while reading \(url.lastPathComponent)"]
            )
        }
        return String(format: "%016llx", state.finalize())
    }

    private static func snapshot(_ url: URL) throws -> Snapshot {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return Snapshot(
            size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
            modificationDate: attributes[.modificationDate] as? Date,
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    struct State {
        var total: UInt64 = 0
        var v1 = prime1 &+ prime2
        var v2 = prime2
        var v3: UInt64 = 0
        var v4 = UInt64.zero &- prime1
        var tail = Data()

        mutating func update(_ data: Data) {
            total &+= UInt64(data.count)
            var bytes = tail
            bytes.append(data)
            var index = 0
            if bytes.count >= 32 {
                while index <= bytes.count - 32 {
                    v1 = round(v1, read64(bytes, index)); index += 8
                    v2 = round(v2, read64(bytes, index)); index += 8
                    v3 = round(v3, read64(bytes, index)); index += 8
                    v4 = round(v4, read64(bytes, index)); index += 8
                }
            }
            tail = Data(bytes[index...])
        }

        func finalize() -> UInt64 {
            var hash: UInt64
            if total >= 32 {
                hash = rotate(v1, 1) &+ rotate(v2, 7) &+ rotate(v3, 12) &+ rotate(v4, 18)
                for value in [v1, v2, v3, v4] {
                    hash ^= round(0, value)
                    hash = hash &* prime1 &+ prime4
                }
            } else {
                hash = prime5
            }
            hash &+= total
            var index = 0
            while index + 8 <= tail.count {
                let value = round(0, read64(tail, index))
                hash ^= value
                hash = rotate(hash, 27) &* prime1 &+ prime4
                index += 8
            }
            if index + 4 <= tail.count {
                hash ^= UInt64(read32(tail, index)) &* prime1
                hash = rotate(hash, 23) &* prime2 &+ prime3
                index += 4
            }
            while index < tail.count {
                hash ^= UInt64(tail[index]) &* prime5
                hash = rotate(hash, 11) &* prime1
                index += 1
            }
            hash ^= hash >> 33
            hash &*= prime2
            hash ^= hash >> 29
            hash &*= prime3
            hash ^= hash >> 32
            return hash
        }

        private func round(_ accumulator: UInt64, _ input: UInt64) -> UInt64 {
            rotate(accumulator &+ input &* prime2, 31) &* prime1
        }

        private func rotate(_ value: UInt64, _ amount: UInt64) -> UInt64 {
            (value << amount) | (value >> (64 - amount))
        }

        private func read64(_ data: Data, _ index: Int) -> UInt64 {
            (0..<8).reduce(0) { $0 | UInt64(data[index + $1]) << UInt64($1 * 8) }
        }

        private func read32(_ data: Data, _ index: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 | UInt32(data[index + $1]) << UInt32($1 * 8) }
        }
    }
}


extension SavedChecksumCheck {
    /// Lists are explicitly selected. Never pick one just because a report
    /// or MHL couldn't be read. Relative names refer to the chosen folder.
    public func discoverList(_ list: URL, under root: URL) async throws -> Discovery {
        let access = fileAccess.startAccessing(url: root)
        defer { if access { fileAccess.stopAccessing(url: root) } }
        let listAccess = fileAccess.startAccessing(url: list)
        defer { if listAccess { fileAccess.stopAccessing(url: list) } }
        let canonical = root.standardizedFileURL.resolvingSymlinksKeepingCase()
        let (data, snapshot) = try Self.readList(list)
        let files = try await fileAccess.getFileList(from: root)
        let publications = try Self.publications(in: files, under: canonical)
        let record = Record(url: list, date: .distantPast, kind: .checksumList)
        let algorithm: Algorithm
        switch list.pathExtension.lowercased() {
        case "md5": algorithm = .md5
        case "sha256": algorithm = .sha256
        default: throw CheckError.invalidList
        }
        guard var text = String(data: data, encoding: .utf8) else { throw CheckError.invalidList }
        if text.first == "\u{feff}" { text.removeFirst() }
        var entries: [String: ExpectedFile] = [:]
        let ownPath = try? RelativePathResolver(base: canonical).resolve(list.standardizedFileURL)
        let width = algorithm == .md5 ? 32 : 64
        let prefix = algorithm == .md5 ? "MD5 (" : "SHA256 ("
        for line in text.split(maxSplits: 100_000, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            try Task.checkCancellation()
            guard line.utf8.count <= 16_384, entries.count < 100_000 else { throw CheckError.invalidList }
            // The list is valid UTF-8. Parse its ASCII delimiters as bytes so
            // a leading combining mark stays with the filename, not the delimiter.
            let bytes = line.utf8
            let value: String
            var name: Substring.UTF8View
            if bytes.starts(with: prefix.utf8) {
                let suffixLength = ") = ".utf8.count + width
                guard bytes.count > prefix.utf8.count + suffixLength,
                      bytes.suffix(suffixLength).starts(with: ") = ".utf8) else { throw CheckError.invalidList }
                value = String(decoding: bytes.suffix(width), as: UTF8.self)
                name = bytes.dropFirst(prefix.utf8.count).dropLast(suffixLength)
            } else {
                let tail = bytes.dropFirst(width)
                guard tail.starts(with: "  ".utf8) || tail.starts(with: " *".utf8) else { throw CheckError.invalidList }
                value = String(decoding: bytes.prefix(width), as: UTF8.self)
                name = tail.dropFirst(2)
            }
            if name.starts(with: "./".utf8) { name = name.dropFirst(2) }
            let path = String(decoding: name, as: UTF8.self)
            guard Self.isValid(value, for: algorithm), Self.safeRecordedPath(path) != nil,
                  !name.contains(0x5C), !name.contains(0x3A), !name.contains(0x0D),
                  path != ownPath, entries[path] == nil else { throw CheckError.invalidList }
            entries[path] = ExpectedFile(relativePath: path, checksum: value.lowercased(),
                                         algorithm: algorithm, record: record)
        }
        guard !entries.isEmpty else { throw CheckError.invalidList }
        do { try SafetyValidator.validatePortableRelativePaths(Array(entries.keys)) }
        catch { throw CheckError.invalidList }
        var discovery = Discovery(root: canonical, expectedFiles: entries, records: [record],
                                  publicationStatuses: publications.statuses)
        discovery.listEvidence = snapshot
        discovery.unreadRecords = publications.interrupted
        discovery.interruptedHistories = publications.interrupted
        return discovery
    }

    private static func readList(_ url: URL) throws -> (Data, ASCInventoryEvidence) {
        let file = try ClassicMHLFile(url: url)
        guard (1...16_777_216).contains(file.identity.size) else { throw CheckError.invalidList }
        let data = try file.boundedData(maxBytes: 16_777_216)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (data, ASCInventoryEvidence(url: url, identity: file.identity, sha256: digest))
    }

    private static func validateList(_ discovery: Discovery) throws {
        if let snapshot = discovery.listEvidence {
            guard try readList(snapshot.url).1 == snapshot else { throw CheckError.changedDuringCheck }
        } else if discovery.records.contains(where: { $0.kind == .checksumList }) {
            throw CheckError.invalidList
        }
    }

    /// Read only new files with a plausible length. Require a unique match
    /// in both directions, never infer a move from a name or an empty file.
    private func possibleMoves(missing: [String], expected: [String: ExpectedFile], actual: [String: URL],
                               checked: inout [URL: (identity: ClassicMHLFile.Identity, onChange: CheckError)],
                               inspecting: (String) async -> Void) async throws
        -> [String: String] {
        guard !missing.isEmpty else { return [:] }
        var byDigest: [String: ExpectedFile] = [:]
        var sizes = Set<Int64>()
        for path in missing {
            guard let entry = expected[path], let length = entry.expectedSize, length > 0,
                  entry.requiredDigests.count == 1, entry.algorithm == .sha256 else { continue }
            byDigest[entry.checksum.lowercased()] = entry
            sizes.insert(length)
        }
        guard !sizes.isEmpty else { return [:] }
        // An identical file still present at a second recorded path also
        // makes attribution ambiguous.
        for entry in expected.values {
            for digest in entry.requiredDigests where digest.algorithm == .sha256 {
                let key = digest.value.lowercased()
                if let other = byDigest[key], other.relativePath != entry.relativePath {
                    byDigest.removeValue(forKey: key)
                }
            }
        }
        guard !byDigest.isEmpty else { return [:] }
        var matches: [String: [String]] = [:]
        for (path, url) in actual where expected[path] == nil {
            try Task.checkCancellation()
            try await PauseGate.waitIfCurrentIsPaused()
            let parts = PathContainment.splitComponents(path)
            guard !Self.isReservedEvidence(parts), !Self.resemblesWorkingEntry(parts) else { continue }
            do {
                let file = try ClassicMHLFile(url: url)
                let identity = file.identity
                guard sizes.contains(identity.size) else { continue }
                await inspecting(path)
                var hasher = SHA256()
                var remaining = identity.size
                while remaining > 0 {
                    try Task.checkCancellation()
                    try await PauseGate.waitIfCurrentIsPaused()
                    guard let data = try file.handle.read(upToCount: Int(min(remaining, 1_048_576))),
                          !data.isEmpty else { return [:] }
                    hasher.update(data: data)
                    remaining -= Int64(data.count)
                }
                try file.validateUnchanged()
                let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard let source = byDigest[digest], source.expectedSize == identity.size else { continue }
                checked[url] = (identity, .changedDuringCheck)
                matches[source.relativePath, default: []].append(path)
            } catch is CancellationError { throw CancellationError() }
            catch { return [:] } // An unreadable extra could be a duplicate.
        }
        return matches.compactMapValues { $0.count == 1 ? $0.first : nil }
    }
}

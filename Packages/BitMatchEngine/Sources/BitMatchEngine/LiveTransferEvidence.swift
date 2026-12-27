import Foundation

/// The copied card's ASC MHL chain after BitMatch added its entry to it.
public struct ASCMHLChainExtension: Sendable {
    let root: URL
    let identity: VerifiedFileIdentity
    let manifestPath: String
    let manifestIdentity: VerifiedFileIdentity
    /// The completion record of a history written directly to a drive.
    let statusIdentity: VerifiedFileIdentity?
    let published: ExtendedChainFile
}

/// A short-lived change detector for a successful readback. These identities
/// can *revoke* a verified result, never verify a transfer on their own.
/// Keep no open descriptors or security scopes between checks. In particular,
/// a saved History entry cannot recreate this after relaunch.
public struct LiveTransferEvidence: Sendable {
    private let paths: [String]
    private let source: [String: VerifiedFileIdentity]
    /// Card files that are really empty. An HDE clip also announces no bytes.
    private let emptyOnCard: Set<String>
    private let roots: [[String]]
    private var readback: [[VerifiedFileIdentity]]
    private let rootPaths: [String]
    /// Manifests BitMatch added after the copy, per backup.
    private var added: [[String: VerifiedFileIdentity]]
    private let skipFinderFiles: Bool
    /// Reviewed `._` files that were left out. They were never verified, so
    /// they may stay on the card, and nothing is said about them.
    private let excluded: Set<String>
    /// Finder's own files that were skipped, and proven, at Start.
    private let skipped: Set<String>

    init?(files: [FileEntry], readback: [[VerifiedFileIdentity]], destinations: [URL],
          roots: [URL], skipFinderFiles: Bool, excluded: [FileEntry] = [], skipped: [FileEntry] = []) {
        guard !files.isEmpty, !destinations.isEmpty, destinations.count == roots.count,
              readback.count == roots.count, readback.allSatisfy({ $0.count == files.count }) else { return nil }
        var identities = [String: VerifiedFileIdentity]()
        for file in files {
            guard let identity = file.identity,
                  identities.updateValue(identity, forKey: file.relativePath) == nil else { return nil }
        }
        var components = [[String]]()
        for (parent, root) in zip(destinations, roots) {
            let prefix = parent.pathComponents
            guard root.pathComponents.starts(with: prefix) else { return nil }
            components.append(Array(root.pathComponents.dropFirst(prefix.count)))
        }
        self.paths = files.map(\.relativePath)
        self.source = identities
        self.emptyOnCard = Set(files.filter { $0.size == 0 && $0.plannedStreamSize == nil }.map(\.relativePath))
        self.roots = components
        self.readback = readback
        self.rootPaths = roots.map { ResultPathMatch.comparablePath($0.path) }
        self.added = roots.map { _ in [:] }
        self.skipFinderFiles = skipFinderFiles
        self.excluded = Set(excluded.map(\.relativePath))
        self.skipped = Set(skipped.map(\.relativePath))
    }

    /// BitMatch itself just added its entry to the card's ASC MHL chain on this
    /// backup and proved the result. Only that file's identity moves on, and
    /// the new manifest is watched from here too. A record of its own that an
    /// earlier attempt wrote, and this run relies on, is watched the same way.
    mutating func acceptExtendedChain(_ item: ASCMHLChainExtension) {
        guard let backup = rootPaths.firstIndex(of: ResultPathMatch.comparablePath(item.root.path)),
              readback.indices.contains(backup) else { return }
        if let file = paths.firstIndex(of: "ascmhl/ascmhl_chain.xml") {
            readback[backup][file] = item.identity
        } else {
            added[backup]["ascmhl/ascmhl_chain.xml"] = item.identity
        }
        added[backup][item.manifestPath] = item.manifestIdentity
        let status = "ascmhl/" + ASCMHLGenerator.publicationStatusName
        if let identity = item.statusIdentity, !paths.contains(status) { added[backup][status] = identity }
    }

    public enum Finding: Sendable {
        case unchanged
        /// Files are gone from the card. All that is left on it, and every
        /// backup, is still what was verified.
        case cardFilesRemoved
        /// Something used a file on a backup, for example Finder to set a tag.
        /// It is still the same file, with the same size and date.
        case backupTouched
        /// A backup is not what was verified. No difference was seen on the
        /// card, but it may have been unplugged.
        case backupChanged
        /// The card is not what was verified. A backup may differ too.
        case changed
        /// A backup is not what was verified, and the card could not be read.
        case cardUnreadable

        /// What a run that ends with this finding saves as its reason. Later
        /// retries need to know whether the card or a backup was at fault.
        public var failureReason: ResultFailureReason? {
            switch self {
            case .unchanged: nil
            case .cardFilesRemoved, .changed: .sourceUnstable
            case .cardUnreadable: .sourceReadFailed
            case .backupTouched, .backupChanged: .destinationChangedAfterCheck
            }
        }
    }

    /// Blocking. Run on the bounded drive worker. Reopen the original
    /// selections and walk relative to pinned roots without creating anything.
    public func check(source: LocalTransferResource, destinations: [LocalTransferResource],
                      checkCancellation: @Sendable () throws -> Void) throws -> Finding {
        let backups: Result<Finding, any Error> = Result {
            try backupFinding(destinations, checkCancellation: checkCancellation)
        }
        if case .failure(let error) = backups, error is CancellationError { throw error }
        // Look at the card whatever the backups say. A backup's reason clears
        // the card for a later retry, so it must not hide a card that changed.
        let card: Result<Finding, any Error> = Result {
            try cardFinding(source, checkCancellation: checkCancellation)
        }
        if case .failure(let error) = card, error is CancellationError { throw error }
        switch backups {
        case .success(.unchanged):
            return try card.get()
        case .success(.backupTouched):
            let finding = try card.get()
            return finding == .unchanged ? .backupTouched : finding
        case .success:
            switch card {
            case .success(.unchanged): return .backupChanged
            case .success: return .changed
            case .failure(let error): return ResultFailureReason.isCardFault(error) ? .cardUnreadable : .backupChanged
            }
        case .failure(let error):
            // A pulled hub takes the card along, so a card that can't be read
            // at this moment is not blamed. A difference seen on it counts.
            guard case .success(let finding) = card, finding != .unchanged else { throw error }
            throw ResultFailureReason.explainingCardChange(besides: error, cardDiffers: finding == .changed)
        }
    }

    private func cardFinding(_ source: LocalTransferResource,
                             checkCancellation: @Sendable () throws -> Void) throws -> Finding {
        try checkCancellation()
        let access = try source.beginReadAccess()
        defer { access.release() }
        let finding: Finding
        do {
            finding = try checkCard(at: access.url, checkCancellation: checkCancellation)
        } catch {
            // A card that was unplugged did not fail to read.
            try source.validateIdentity(at: access.url)
            throw ResultFailureReason.explainingCardFault(error)
        }
        try source.validateIdentity(at: access.url)
        return finding
    }

    public func unchanged(source: LocalTransferResource, destinations: [LocalTransferResource],
                          checkCancellation: @Sendable () throws -> Void) throws -> Bool {
        try check(source: source, destinations: destinations, checkCancellation: checkCancellation) == .unchanged
    }

    /// Never blames the card.
    private func backupFinding(_ destinations: [LocalTransferResource],
                               checkCancellation: @Sendable () throws -> Void) throws -> Finding {
        guard destinations.count == roots.count else { return .backupChanged }
        var finding = Finding.unchanged
        for (index, destination) in destinations.enumerated() {
            do {
                try checkCancellation()
                let access = try destination.beginReadAccess()
                defer { access.release() }
                let directory: PinnedDestinationDirectory
                do {
                    directory = try PinnedDestinationDirectory.open(
                        destination: access.url, rootComponents: roots[index], createMissing: false)
                } catch {
                    // The folder was deleted or moved, and every file with it.
                    var info = stat()
                    let folder = roots[index].reduce(access.url) { $0.appendingPathComponent($1) }
                    guard lstat(folder.path, &info) != 0, errno == ENOENT else { throw error }
                    try destination.validateIdentity(at: access.url)
                    return .backupChanged
                }
                for (path, expected) in Array(zip(paths, readback[index])) + added[index].map({ ($0.key, $0.value) }) {
                    try checkCancellation()
                    // An empty file may get another number on exFAT. It still has
                    // no contents that could differ from what was verified.
                    let current = try directory.currentRegularFileIdentity(at: path)
                    guard current == expected || current.map(expected.isSameEmptyFile(as:)) == true else {
                        if let current, expected.wasOnlyTouched(current) {
                            // Another file may still have really changed.
                            finding = .backupTouched
                            continue
                        }
                        // A drive that left during this check takes its files with
                        // it. Nothing changed then, so fail instead of saying so.
                        try destination.validateIdentity(at: access.url)
                        return .backupChanged
                    }
                }
                guard directory.logicalRootStillMatchesPinnedDirectory() else {
                    try destination.validateIdentity(at: access.url)
                    return .backupChanged
                }
            } catch {
                // Name the backup, or no later retry could call the card safe.
                throw ResultFailureReason.explainingBackupFault(error, refusal: .destinationCheckFailed)
            }
        }
        return finding
    }

    private func checkCard(at card: URL, checkCancellation: @Sendable () throws -> Void) throws -> Finding {
        let scan = try CardSource.enumerateSource(base: card, checkCancellation: checkCancellation)
        guard scan.unsupported.isEmpty else { return .changed }
        var seen = Set<String>()
        // A new companion counts only beside a `.DS_Store` that was not copied.
        // The loop proves that file itself.
        let newFiles = Set(scan.files.map(\.relativePath)).subtracting(source.keys)
        for file in scan.files {
            try checkCancellation()
            if let stored = source.index(forKey: file.relativePath) {
                let expected = source[stored].value
                let sameEmptyFile = emptyOnCard.contains(file.relativePath)
                    && file.identity.map(expected.isSameEmptyFile(as:)) == true
                guard source[stored].key.utf8.elementsEqual(file.relativePath.utf8),
                      expected == file.identity || sameEmptyFile,
                      seen.insert(file.relativePath).inserted else { return .changed }
            } else if !excluded.contains(file.relativePath) {
                guard skipFinderFiles, FinderMetadataSelection.isFinderName(file.url.lastPathComponent),
                      skipped.contains(file.relativePath)
                        || FinderMetadataSelection.path(besideCompanion: file.relativePath).map(newFiles.contains) ?? true,
                      try TransferPipeline.isStillFinderViewFile(file, checkCancellation: checkCancellation)
                else { return .changed }
            }
        }
        // Only a missing card file gets here with a difference.
        return seen.count < source.count ? .cardFilesRemoved : .unchanged
    }
}

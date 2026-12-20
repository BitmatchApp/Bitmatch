#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import CryptoKit
import Foundation

/// One review of a source attempt, before fan-out. No filesystem reads,
/// database writes or conclusions about the contents of any recording.
struct SourceMediaReview: Sendable {
    static let exampleLimit = 5

    /// Private, local metadata for comparison with a later enumeration. Never
    /// saved to a backup, accepted as evidence or used to authorize a transfer.
    struct Checkpoint: Codable, Sendable {
        fileprivate let version: Int
        fileprivate let attempt: UUID
        fileprivate let fingerprint: Data?
        /// One scan has exact counts. After divergent scans, only lower
        /// bounds on distinct observed paths survive in the saved summary.
        let countsAreLowerBounds: Bool
        let inspectedCount: Int
        let emptyCount: Int
        let examples: [String]

        var incomplete: Bool { fingerprint == nil }

        fileprivate init(version: Int, attempt: UUID, fingerprint: Data?, countsAreLowerBounds: Bool = false,
                         inspectedCount: Int, emptyCount: Int, examples: [String]) {
            self.version = version
            self.attempt = attempt
            self.fingerprint = fingerprint
            self.countsAreLowerBounds = countsAreLowerBounds
            self.inspectedCount = inspectedCount
            self.emptyCount = emptyCount
            self.examples = examples
        }

        init(from decoder: Decoder) throws {
            let data = try decoder.container(keyedBy: CodingKeys.self)
            version = try data.decode(Int.self, forKey: .version)
            attempt = try data.decode(UUID.self, forKey: .attempt)
            fingerprint = try data.decodeIfPresent(Data.self, forKey: .fingerprint)
            countsAreLowerBounds = try data.decode(Bool.self, forKey: .countsAreLowerBounds)
            inspectedCount = try data.decode(Int.self, forKey: .inspectedCount)
            emptyCount = try data.decode(Int.self, forKey: .emptyCount)
            examples = try data.decode([String].self, forKey: .examples)
            guard version > 0, inspectedCount >= emptyCount, emptyCount >= 0,
                  fingerprint == nil || (!countsAreLowerBounds && fingerprint?.count == SHA256.Digest.byteCount),
                  examples.count == min(emptyCount, SourceMediaReview.exampleLimit),
                  Set(examples.map { Data($0.utf8) }).count == examples.count,
                  examples.allSatisfy(SourceMediaReview.validPath),
                  fingerprint == nil || !examples.contains(where: { $0.contains("\\") }) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "Invalid source review checkpoint"))
            }
        }
    }

    struct Comparison: Sendable {
        enum State: Sendable { case repeatedObservation, cannotCompare }
        let state: State
        let initial: Checkpoint?
        let latest: Checkpoint
        var observedEmptyRecording: Bool { (initial?.emptyCount ?? 0) > 0 || latest.emptyCount > 0 }

        /// Keep distinct examples across scans without adding the same
        /// recording twice. A later pair of scans cannot repair a gap.
        var checkpointForNextCheck: Checkpoint {
            guard let initial, state == .cannotCompare else { return latest }
            var seen = Set<Data>()
            let combined = (initial.examples + latest.examples).filter { seen.insert(Data($0.utf8)).inserted }
            let empty = max(initial.emptyCount, latest.emptyCount, combined.count)
            return Checkpoint(version: latest.version, attempt: latest.attempt, fingerprint: nil,
                              countsAreLowerBounds: true, inspectedCount: max(initial.inspectedCount, latest.inspectedCount, empty),
                              emptyCount: empty, examples: Array(combined.prefix(SourceMediaReview.exampleLimit)))
        }
    }

    let checkpoint: Checkpoint

    /// A faithful copy of an empty recording still needs human review.
    /// Bound the shared summary and keep absolute paths out of reports.
    var concern: String? {
        guard checkpoint.emptyCount > 0 else {
            return checkpoint.incomplete ? "Source media inspection was incomplete. Keep the card and review the originals." : nil
        }
        let count = checkpoint.emptyCount
        let qualifier = checkpoint.incomplete || checkpoint.countsAreLowerBounds ? "At least " : ""
        let noun = count == 1 ? "empty recording" : "empty recordings"
        let examples = checkpoint.examples.map { path in
            let name = (path as NSString).lastPathComponent
            return name.count > 64 ? String(name.prefix(61)) + "…" : name
        }
        let extra = count > examples.count ? " and \(count - examples.count) more" : ""
        return "\(qualifier)\(count) \(noun) on the source. Keep the card and check \(examples.joined(separator: ", "))\(extra)."
    }

    private static func validPath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 4096
            && !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Pass the first checkpoint, then carry checkpointForNextCheck between
    /// rechecks. A copy result cannot resolve a concern. An inode change
    /// after remount can make two observations incomparable even on good media.
    func compare(to initial: Checkpoint?) -> Comparison {
        guard let initial, initial.attempt == checkpoint.attempt else {
            return Comparison(state: .cannotCompare, initial: nil, latest: checkpoint)
        }
        let repeated = initial.version == checkpoint.version
            && initial.fingerprint != nil && initial.fingerprint == checkpoint.fingerprint
            && initial.inspectedCount == checkpoint.inspectedCount && initial.emptyCount == checkpoint.emptyCount
            && initial.examples.map { Data($0.utf8) } == checkpoint.examples.map { Data($0.utf8) }
        return Comparison(state: repeated ? .repeatedObservation : .cannotCompare,
                          initial: initial, latest: checkpoint)
    }

    /// Pass nil for an unavailable scan. A cancelled enumeration must never
    /// be represented as a successful empty list. In particular, size zero
    /// without stat evidence might just be unavailable metadata.
    init(attempt: UUID, source: CardSource.SourceEnumeration?) throws {
        try Task.checkCancellation()
        let files = (source?.files ?? []).sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        var complete = !files.isEmpty && source?.unsupported.isEmpty == true
        var inspected = 0
        var empty = 0
        var examples: [String] = []
        var hash = SHA256()
        var paths = Set<String>()
        let locale = Locale(identifier: "en_US_POSIX")
        var lastEmptyPath: String?
        var lastInspected: String?
        for file in files {
            try Task.checkCancellation()
            let path = file.relativePath
            guard Self.validPath(path) else {
                complete = false
                continue
            }
            let key = path.folding(options: .caseInsensitive, locale: locale)
            // Ambiguous names invalidate comparison. Still report known
            // empty recordings, even if the other spelling came first.
            // A backslash is a possible filename byte on the source. Never
            // treat it as a portable separator or hide an empty recording.
            if !paths.insert(key).inserted || path.contains("\\") { complete = false }
            guard let identity = file.identity, identity.inode != 0, file.size >= 0, identity.size == file.size else {
                complete = false
                continue
            }

            // All entries here are regular files. Preserve raw path bytes and
            // stat fields, including changes to files outside the extension list.
            let metadata = "\(path.utf8.count):\(path)\0\(identity.device):\(identity.inode):\(identity.size):"
                + "\(identity.modificationSeconds):\(identity.modificationNanoseconds):"
                + "\(identity.changeSeconds):\(identity.changeNanoseconds)\n"
            hash.update(data: Data(metadata.utf8))

            let finding = SourceMediaInspection.inspect(relativePath: path, kind: .regularFile, size: .logicalBytes(file.size))
            guard finding == .emptyMedia || finding == .nonemptyMedia else { continue }
            if lastInspected?.utf8.elementsEqual(path.utf8) != true {
                inspected += 1
                lastInspected = path
            }
            if finding == .emptyMedia {
                if lastEmptyPath?.utf8.elementsEqual(path.utf8) == true { continue }
                lastEmptyPath = path
                empty += 1
                if examples.count < Self.exampleLimit { examples.append(path) }
            }
        }
        try Task.checkCancellation()
        checkpoint = Checkpoint(version: SourceMediaInspection.policyVersion, attempt: attempt,
                                fingerprint: complete ? Data(hash.finalize()) : nil,
                                inspectedCount: inspected, emptyCount: empty, examples: examples)
    }
}
#endif

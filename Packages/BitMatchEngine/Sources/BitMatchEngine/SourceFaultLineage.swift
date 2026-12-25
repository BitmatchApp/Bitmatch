import Foundation

/// Source-health evidence across transfer attempts.
///
/// A successful retry proves its own backup, not that the card is healthy.
/// If any earlier attempt linked by `retryOf` recorded a source fault, that
/// warning survives the retry's success. An older attempt can be retried again
/// after a newer one found a fault, so finished attempts on the other branches
/// of the same retry tree count too. So does an earlier attempt without a
/// link that could not read files this card still holds: adding a card again
/// must not say less than Retry. Only explicit `retryOf` links are
/// traversed: a missing predecessor, a cycle, or a chain longer than the
/// bound stops the walk, and what was found up to that point is all that is
/// claimed — a broken chain is unknown territory, never proof that no
/// earlier fault exists. For legacy project retries, unlinked evidence can
/// also make the history incomplete, but cannot establish a predecessor.
public enum SourceFaultLineage {
    /// One earlier attempt's recorded source faults.
    public struct PriorFault: Equatable, Sendable {
        public let attemptID: UUID
        /// Canonical `ResultFailureReason` tokens (`sourceUnstable`,
        /// `sourceReadFailed`), sorted for stable presentation.
        public let reasons: [String]

        public init(attemptID: UUID, reasons: [String]) {
            self.attemptID = attemptID
            self.reasons = reasons
        }
    }

    /// Maximum lineage links followed for one record.
    public static let maximumLinks = 64

    /// Presentation only. Keep an earlier recording warning distinct from a
    /// read failure and from a warning observed during this attempt. Only an
    /// explicit retry link can attribute a warning to the selected transfer.
    /// This never changes the assessment used to authorize a card verdict.
    public static func mediaConcern(for record: LocalTransferRecord,
                                    in records: [LocalTransferRecord]) -> String? {
        if let concern = record.sourceMediaConcern { return concern }
        guard record.retryOf != nil else { return nil }
        let byID = uniqueIndices(in: records)
        guard byID[record.id] != -1 else { return nil }
        var seen: Set<UUID> = [record.id]
        var next = record.retryOf
        for _ in 0..<maximumLinks {
            guard let id = next, seen.insert(id).inserted,
                  let index = byID[id], index >= 0 else { break }
            let parent = records[index]
            if let concern = parent.sourceMediaConcern { return "Earlier attempt — " + concern }
            next = parent.retryOf
        }
        return nil
    }

    /// Ambiguous IDs are unusable even when the first occurrence was clean.
    /// Retain only offsets here, not a copy of every record in History.
    private static func uniqueIndices(in records: [LocalTransferRecord]) -> [UUID: Int] {
        var byID = [UUID: Int]()
        for index in records.indices {
            let id = records[index].id
            if byID.updateValue(index, forKey: id) != nil { byID[id] = -1 }
        }
        return byID
    }

    /// Source faults recorded by the record itself.
    public static func sourceFaultReasons(in record: LocalTransferRecord) -> [String] {
        var reasons = Set(record.results.compactMap { row -> String? in
            guard !row.isSuccessStatus, let reason = row.failureReason,
                  ResultFailureReason(rawValue: reason)?.isSourceFault == true
            else { return nil }
            return reason
        })
        if let reason = record.failureReason, ResultFailureReason(rawValue: reason)?.isSourceFault == true {
            reasons.insert(reason)
        }
        return reasons.sorted()
    }

    /// Whether an earlier attempt says anything reliable about the card.
    /// An attempt that did not finish cleanly and carries no classified
    /// source reason (a failure from before reasons were recorded, or one
    /// that stopped before producing rows) is unknown territory: it is not
    /// evidence the card read fine. A cancellation is the person's choice,
    /// and a classified non-source failure says the card read fine.
    static func predecessorIsUnclassified(_ record: LocalTransferRecord) -> Bool {
        if record.sourceMediaConcern != nil { return true }
        // AppleDouble exclusions are deliberate; Finder skips are only
        // explained when the saved record proves them.
        let skipsProven = TransferJournal.finderMetadataSkipsProven(record)
        let unsuccessful = record.results.filter {
            !$0.isSuccessStatus
                && ResultOutcome(statusText: $0.status) != .excludedAppleDouble
                && !($0.isSkippedFinderMetadata && skipsProven)
        }
        // Every unsuccessful row must say why, whatever the record's state:
        // one explained row never explains another.
        // A reason that leaves the card unproven (an existing backup file
        // whose contents differ) explains nothing about the card.
        let anyUnexplainedRow = unsuccessful.contains { row in
            row.isSkippedFinderMetadata || rowLeavesCardUnproven(row)
                || row.failureReason.flatMap(ResultFailureReason.init(rawValue:)) == nil
        }
        switch record.state {
        case .queued, .running: return false
        case .cancelled, .completed:
            // A cancellation is the person's choice, but a row that failed
            // for no recorded reason before they cancelled is still unexplained.
            return anyUnexplainedRow
        case .issues:
            // Quick-mode records are .issues with successful rows, and those
            // read the card fine. An .issues record with no rows at all
            // stopped before it could say why.
            return record.results.isEmpty || anyUnexplainedRow
        case .failed, .interrupted:
            // The attempt did not finish. Its rows may all read as verified
            // (the card failed during the final check, after every file was
            // published), so something must explain the stop: a classified
            // reason on the record, or at least one classified unsuccessful
            // row with no unexplained one beside it.
            if anyUnexplainedRow { return true }
            let recordExplained = record.failureReason.flatMap(ResultFailureReason.init(rawValue:))
                .map { !$0.leavesCardUnproven } ?? false
            let rowExplained = unsuccessful.contains { row in
                // One backup dropping out, or a file too large for it, never
                // stops an attempt: the others carry on. Something else
                // stopped it, and may be the card.
                row.failureReason.flatMap(ResultFailureReason.init(rawValue:)).map {
                    !$0.leavesCardUnproven && $0 != .destinationUnavailable && $0 != .fileTooLargeForBackup
                } ?? false
            }
            return !(recordExplained || rowExplained)
        }
    }

    /// A row whose contents differed: the card may have returned other bytes.
    private static func rowLeavesCardUnproven(_ row: ResultRow) -> Bool {
        // A failed second attempt can explain its own error (for example
        // no space) without explaining why the first checksum differed.
        // Earlier journals stored just that error plus the retry marker.
        !row.isSuccessStatus && (row.recopyOutcome == "stillFailed"
            || ResultOutcome(statusText: row.status) == .checksumMismatch
            || row.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.leavesCardUnproven == true)
    }

    /// Finished attempts in the same retry tree that are not on the direct
    /// chain (`chain`), oldest first. Queued and running ones prove nothing yet.
    private static func otherBranches(of chain: Set<UUID>, in records: [LocalTransferRecord]) -> [LocalTransferRecord] {
        var retries = [UUID: [Int]]()
        for index in records.indices {
            if let parent = records[index].retryOf { retries[parent, default: []].append(index) }
        }
        guard !retries.isEmpty else { return [] }
        var seen = chain
        var pending = Array(chain)
        var found: [Int] = []
        while let id = pending.popLast() {
            for index in retries[id] ?? [] where seen.insert(records[index].id).inserted {
                pending.append(records[index].id)
                if !records[index].state.showsInQueue { found.append(index) }
            }
        }
        return found.sorted(by: >).map { records[$0] }
    }

    /// What the reachable lineage establishes about earlier source faults.
    /// Callers deciding safe-to-erase wording must use this, not a Boolean:
    /// `lineageIncomplete` means the chain could not be fully walked
    /// (missing predecessor, cycle, link limit, or a predecessor whose
    /// failure is unclassified), another branch of the retry tree left the card
    /// unproven, or earlier project evidence is unlinked.
    /// In any of these cases we cannot establish that the card read reliably before.
    public enum Assessment: Equatable, Sendable {
        /// The whole chain was walked and no predecessor faulted.
        case noFaultObserved
        /// The whole chain was walked and these predecessors faulted.
        case priorFaultFound([PriorFault])
        /// The chain broke before its end. Faults found before the break
        /// are included; more may exist beyond it.
        case lineageIncomplete([PriorFault])

        public var faults: [PriorFault] {
            switch self {
            case .noFaultObserved: []
            case .priorFaultFound(let faults), .lineageIncomplete(let faults): faults
            }
        }

        /// True unless the lineage was fully walked with no fault found.
        /// Only `noFaultObserved` may support a safe-to-erase claim.
        public var preventsSafeToEraseClaim: Bool { self != .noFaultObserved }
    }

    /// Pass the full journal in its stored order (newest first). When assessing
    /// a new attempt before insertion, all supplied records precede it.
    public static func assess(
        for record: LocalTransferRecord,
        in records: [LocalTransferRecord]
    ) -> Assessment {
        let byID = uniqueIndices(in: records)
        if byID[record.id] == -1 { return .lineageIncomplete([]) }
        var visited: Set<UUID> = [record.id]
        var faults: [PriorFault] = []
        var current = record
        var chainCompleted = false
        var unclassifiedPredecessorFound = false
        for _ in 0...maximumLinks {
            guard let predecessorID = current.retryOf else {
                chainCompleted = true
                break
            }
            guard !visited.contains(predecessorID),
                  let index = byID[predecessorID], index >= 0 else { break }
            let predecessor = records[index]
            visited.insert(predecessorID)
            let reasons = sourceFaultReasons(in: predecessor)
            if !reasons.isEmpty {
                faults.append(PriorFault(attemptID: predecessor.id, reasons: reasons))
            } else if predecessorIsUnclassified(predecessor) {
                unclassifiedPredecessorFound = true
            }
            current = predecessor
        }
        var ordered = Array(faults.reversed())
        // Another branch counts only for what it found about the card. One that
        // merely stopped, say when the app quit, does not hold this attempt.
        var otherBranchLeavesCardUnproven = false
        for other in otherBranches(of: visited, in: records) {
            let reasons = sourceFaultReasons(in: other)
            if !reasons.isEmpty {
                ordered.append(PriorFault(attemptID: other.id, reasons: reasons))
            } else if other.sourceMediaConcern != nil || other.results.contains(where: rowLeavesCardUnproven) {
                otherBranchLeavesCardUnproven = true
            }
        }
        guard chainCompleted, !unclassifiedPredecessorFound, !otherBranchLeavesCardUnproven else {
            return .lineageIncomplete(ordered)
        }
        // Through 0.3.2 a project retry could reuse the same ingest without
        // recording retryOf. An unlinked warning makes the history incomplete.
        // Only explicit links can attribute a fault to a particular predecessor.
        if let job = record.projectID, let card = record.projectCardID {
            let start = records.firstIndex { $0.id == record.id }
                .map { records.index(after: $0) } ?? records.startIndex
            for earlier in records[start...] where earlier.projectID == job && earlier.projectCardID == card
                && !visited.contains(earlier.id) {
                if !sourceFaultReasons(in: earlier).isEmpty || predecessorIsUnclassified(earlier) {
                    return .lineageIncomplete(ordered)
                }
            }
        }
        ordered += unlinkedFaults(before: record, in: records, linked: visited.union(ordered.map(\.attemptID)))
        return ordered.isEmpty ? .noFaultObserved : .priorFaultFound(ordered)
    }

    /// Earlier attempts at the same card that were not linked to this one,
    /// because the card was added again instead of retried. Oldest first.
    /// Without rows there is nothing to compare, so a new run is judged when
    /// it has its results.
    private static func unlinkedFaults(before record: LocalTransferRecord, in records: [LocalTransferRecord],
                                       linked: Set<UUID>) -> [PriorFault] {
        guard !record.results.isEmpty else { return [] }
        let start = records.firstIndex { $0.id == record.id }
            .map { records.index(after: $0) } ?? records.startIndex
        var faults: [PriorFault] = []
        for index in records.indices.reversed() {
            let other = records[index]
            guard !other.state.showsInQueue, other.state != .completed, !linked.contains(other.id),
                  isSameCard(other.source, record.source) else { continue }
            // Waiting cards can run in another order than they were added in.
            let ranBefore = other.endedAt.flatMap { end in record.startedAt.map { end <= $0 } } ?? false
            guard index >= start || ranBefore else { continue }
            let reasons = sourceFaultReasons(in: other)
            guard !reasons.isEmpty, stillHolds(filesOf: other, in: record) else { continue }
            faults.append(PriorFault(attemptID: other.id, reasons: reasons))
        }
        return faults
    }

    /// A formatted card normally gets a new volume ID.
    private static func isSameCard(_ first: LocalTransferResource, _ second: LocalTransferResource) -> Bool {
        guard let volume = first.volumeID, volume == second.volumeID,
              first.creationDate == second.creationDate else { return false }
        if let one = first.fileID, let other = second.fileID { return one == other }
        return true
    }

    private struct CardFile: Hashable {
        let path: String
        let size: Int64
    }

    /// Some cameras may keep the volume ID when they format a card, and they
    /// reuse file names. So most of the bytes in question must still be there
    /// under the same names and sizes. An attempt that never got to a file
    /// leaves only the card's identity to go by.
    private static func stillHolds(filesOf earlier: LocalTransferRecord, in record: LocalTransferRecord) -> Bool {
        guard !earlier.results.isEmpty else { return true }
        let unread = earlier.results.filter { row in
            !row.isSuccessStatus
                && row.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.isSourceFault == true
        }
        // Finder rewrites .DS_Store, always with the same few sizes.
        let files = Set((unread.isEmpty ? earlier.results : unread).lazy
            .filter { !$0.isOmittedBySelection && ($0.path as NSString).lastPathComponent != ".DS_Store" }
            .map { cardFile($0, of: earlier) })
        let sizes = Set(files.map(\.size))
        let present = Set(record.results.lazy.filter { sizes.contains($0.size) }.map { cardFile($0, of: record) })
        let found = files.intersection(present)
        func bytes(_ files: Set<CardFile>) -> Double { files.reduce(0) { $0 + Double(max(0, $1.size)) } }
        return !found.isEmpty && bytes(found) * 2 >= bytes(files)
    }

    private static func cardFile(_ row: ResultRow, of record: LocalTransferRecord) -> CardFile {
        // The card can be mounted at another path this time.
        let roots = [record.resolvedManifestRoot, record.runSourceURL, record.source.url].compactMap { $0?.path }
        let relative = roots.lazy.compactMap { PathContainment.relativePath(row.path, under: $0) }.first
        return CardFile(path: relative ?? row.path, size: row.size)
    }
}

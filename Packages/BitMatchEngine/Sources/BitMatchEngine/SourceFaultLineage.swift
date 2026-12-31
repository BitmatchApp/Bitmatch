import Foundation
import Synchronization

/// Source-health evidence across transfer attempts.
///
/// A successful retry proves its own backup, not that the card is healthy.
/// If any earlier attempt linked by `retryOf` recorded a source fault, that
/// warning survives the retry's success. An older attempt can be retried again
/// after a newer one found a fault, so finished attempts on the other branches
/// of the same retry tree count too. So does an earlier attempt without a
/// link that left files this card still holds in doubt: adding a card again
/// must not hide that. Only explicit `retryOf` links are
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
        return earlierConcern(for: record, in: records) ?? missingClips(for: record, in: records)
    }

    private static func earlierConcern(for record: LocalTransferRecord, in records: [LocalTransferRecord]) -> String? {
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

    private static func missingClips(for record: LocalTransferRecord, in records: [LocalTransferRecord]) -> String? {
        let missing = missingAfterReconnect(from: record, in: records)
        guard !missing.isEmpty else { return nil }
        guard let first = missing.names.min() else {
            return record.retryOf == nil
                ? "The card lists fewer files than before it came out, and not all of them had been copied. Keep the card."
                : "An earlier attempt stopped before every file had its turn, so BitMatch cannot tell whether they are all still on the card. Keep the card, or add it again."
        }
        return missing.names.count == 1
            ? "\(first) was not backed up by an earlier attempt, and it is no longer on the card. Keep the card."
            : "\(missing.names.count) files were not backed up by an earlier attempt, and they are no longer on the card, such as \(first). Keep the card."
    }

    /// Files that an earlier attempt could not back up because the card came
    /// out or a backup failed, and that the card no longer lists. Neither says
    /// anything against a card, but a clip that is gone was never backed up. Every earlier attempt at the card counts, whether the card was
    /// retried or added again, unless a later one verified the clip on all of
    /// its backups.
    private static func missingAfterReconnect(from record: LocalTransferRecord, in records: [LocalTransferRecord]) -> Missing {
        // Compare only with a run that got as far as listing the whole card.
        guard !record.results.isEmpty else { return Missing() }
        if record.state != .completed, record.state != .issues {
            guard let planned = record.plannedFileCounts?.reduce(0, { $0 &+ $1 }), record.results.count >= planned,
                  record.results.lazy.filter(\.isInSelectedPlan).count == planned else { return Missing() }
        }
        let tree = retryTree(of: record, in: records)
        let start = records.firstIndex { $0.id == record.id }
            .map { records.index(after: $0) } ?? records.startIndex
        let earlier = records.indices.lazy.filter { index in
            let other = records[index]
            guard other.id != record.id, !other.state.showsInQueue,
                  tree.contains(other.id) || isSameCard(other.source, record.source) else { return false }
            return index >= start || other.endedAt.flatMap { end in record.startedAt.map { end <= $0 } } ?? false
        }.map { records[$0] }
        guard earlier.contains(where: { $0.state != .completed }) else { return Missing() }
        let versions = ([record] + earlier).map(AttemptVersion.init)
        let key = versions.contains(nil) ? nil : versions.compactMap { $0 }
        if let key, let known = knownMissing.withLock({ $0[key] }) { return known }
        let found = findMissing(from: record, earlier: Array(earlier), tree: tree)
        if let key {
            knownMissing.withLock {
                if $0.count >= 500 { $0.removeAll() }
                $0[key] = found
            }
        }
        return found
    }

    /// `earlier` is newest first.
    private static func findMissing(from record: LocalTransferRecord, earlier: [LocalTransferRecord], tree: Set<UUID>) -> Missing {
        guard earlier.contains(where: { $0.state != .completed && leftFilesBehind($0) }) else { return Missing() }
        let present = Set(record.results.map { cardFile($0, of: record) })
        let sizes = Dictionary(present.map { ($0.path, $0.size) }, uniquingKeysWith: max)
        var found = Missing()
        for (index, attempt) in earlier.enumerated() where attempt.state != .completed && leftFilesBehind(attempt) {
            let isLinked = tree.contains(attempt.id)
            // A card that was formatted and used again is another shoot.
            guard isLinked || cardCameOut(attempt) && stillHolds(attempt.results, of: attempt, in: record) else { continue }
            // Whatever kept a file from being verified on every backup, it has
            // to be back.
            var onBackups: [CardFile: Int] = [:]
            for row in attempt.results where row.isInSelectedPlan {
                onBackups[cardFile(row, of: attempt), default: 0] += ResultOutcome(statusText: row.status)?.isVerified == true ? 1 : 0
            }
            var lost = Set(onBackups.lazy.filter { $0.value < attempt.destinations.count }.map(\.key)).filter { file in
                // macOS makes and removes these itself.
                let name = (file.path as NSString).lastPathComponent
                if name == ".DS_Store" || (name.hasPrefix("._") && file.size < smallestClip) { return false }
                // Cameras add to their small index files, and remove them. One
                // that is shorter now may have been cut off.
                if file.size < smallestClip { return isLinked && (sizes[file.path] ?? -1) < file.size }
                return !present.contains(file)
            }
            // Only a backup made since then is one of this recording.
            for later in earlier[..<index] where !lost.isEmpty {
                var verified: [CardFile: Int] = [:], failed = Set<CardFile>()
                for row in later.results {
                    let file = cardFile(row, of: later)
                    guard lost.contains(file) else { continue }
                    if ResultOutcome(statusText: row.status)?.isVerified == true { verified[file, default: 0] += 1 } else { failed.insert(file) }
                }
                lost.subtract(verified.filter { $0.value >= max(later.destinations.count, attempt.destinations.count) && !failed.contains($0.key) }.keys)
            }
            found.names.formUnion(lost.map(\.path))
            // Stopped before every file had its turn: those have no row, so
            // a retry can't tell whether they are back. A run that added the
            // card again copied all of it, and the number of files shows it.
            let had = Set(attempt.results.lazy.filter(\.isInSelectedPlan).map { cardFile($0, of: attempt).path }).count
            let planned = attempt.plannedFileCounts?.max() ?? had
            if had < planned, isLinked && leftFilesBehind(attempt, countingFullBackup: false)
                || Set(record.results.lazy.filter(\.isInSelectedPlan).map { cardFile($0, of: record).path }).count < planned {
                found.hasUnnamed = true
            }
        }
        return found
    }

    private struct Missing: Sendable {
        var names = Set<String>()
        /// Files may be missing, and it is not known which.
        var hasUnnamed = false
        var isEmpty: Bool { names.isEmpty && !hasUnnamed }
    }

    /// Every attempt joined to this one by retries, in any direction.
    private static func retryTree(of record: LocalTransferRecord, in records: [LocalTransferRecord]) -> Set<UUID> {
        var next = [UUID: [UUID]]()
        for other in records + [record] {
            guard let parent = other.retryOf else { continue }
            next[parent, default: []].append(other.id)
            next[other.id, default: []].append(parent)
        }
        var seen: Set<UUID> = [record.id]
        var pending = [record.id]
        while let id = pending.popLast() {
            for other in next[id] ?? [] where seen.insert(other).inserted { pending.append(other) }
        }
        return seen
    }

    /// Anything smaller can be an index file that a camera or macOS rewrites.
    private static let smallestClip: Int64 = 65_536

    /// Views ask on every redraw, as for `knownDoubts`.
    private static let knownMissing = Mutex<[[AttemptVersion]: Missing]>([:])

    /// During the last look at the card, only the attempt itself says so.
    private static func cardCameOut(_ record: LocalTransferRecord) -> Bool {
        record.failureReason == ResultFailureReason.sourceNotConnected.rawValue || record.results.contains(where: cameOut)
    }

    /// The attempt failed for a reason that clears the card, or the card only
    /// changed. That is only true of the files that are still on it.
    /// After a full backup, only files with a row of their own are looked for:
    /// people stop such a copy to make room.
    private static func leftFilesBehind(_ record: LocalTransferRecord, countingFullBackup: Bool = true) -> Bool {
        func clearsCard(_ reason: String?) -> Bool {
            switch reason.flatMap(ResultFailureReason.init(rawValue:)) {
            case .sourceNotConnected, .sourceUnstable, .destinationUnavailable, .destinationReadbackFailed, .fileTooLargeForBackup,
                 .earlierCopyUnusable: true
            case .outOfSpace: countingFullBackup
            default: false
            }
        }
        return clearsCard(record.failureReason)
            || record.results.contains { !$0.isSuccessStatus && $0.isInSelectedPlan && clearsCard($0.failureReason) }
    }

    private static func cameOut(_ row: ResultRow) -> Bool {
        !row.isSuccessStatus && row.isInSelectedPlan
            && row.failureReason == ResultFailureReason.sourceNotConnected.rawValue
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

    /// Source faults recorded by the record itself. A card that only changed
    /// has to be copied again, as the person was told. It read fine.
    public static func sourceFaultReasons(in record: LocalTransferRecord) -> [String] {
        var reasons = Set(record.results.compactMap { row -> String? in
            guard !row.isSuccessStatus, !saysCardChanged(row), let reason = row.failureReason,
                  ResultFailureReason(rawValue: reason)?.isSourceFault == true
            else { return nil }
            return reason
        })
        if let reason = record.failureReason, ResultFailureReason(rawValue: reason)?.isSourceFault == true,
           !changedAfterReading(record, onlyChanged: saysCardChanged) {
            reasons.insert(reason)
        }
        return reasons.sorted()
    }

    /// The last look at the card found that it had changed.
    private static func saysCardChanged(_ row: ResultRow) -> Bool {
        row.failureReason == ResultFailureReason.sourceUnstable.rawValue && row.failureDetail == cardChangedDetail
    }

    /// The attempt ended because the card changed, and no file says that it
    /// could not be read.
    private static func changedAfterReading(_ record: LocalTransferRecord, onlyChanged: (ResultRow) -> Bool) -> Bool {
        record.failureReason == ResultFailureReason.sourceUnstable.rawValue && !record.results.isEmpty
            && record.results.allSatisfy { $0.isSuccessStatus || $0.isOmittedBySelection || onlyChanged($0) }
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
        // A run that the card left early has no list of the Finder view files
        // it skipped. Every retry looks at those again.
        let cameOut = cardCameOut(record)
        let anyUnexplainedRow = unsuccessful.contains { row in
            if row.isSkippedFinderMetadata, cameOut { return false }
            return row.isSkippedFinderMetadata || rowLeavesCardUnproven(row)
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
            // The card was read, but its list of left-out `._` files was out
            // of date, so nothing was copied. The retry made a new list.
            if record.results.isEmpty, record.failureReason == nil,
               record.summary.hasPrefix(AppleDoubleSelection.refusal) { return false }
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
        guard chainCompleted, !unclassifiedPredecessorFound, !otherBranchLeavesCardUnproven,
              missingAfterReconnect(from: record, in: records).isEmpty else {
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
        let unlinked = unlinkedFaults(before: record, in: records, linked: visited.union(ordered.map(\.attemptID)))
        ordered += unlinked.faults
        if unlinked.leavesCardUnproven { return .lineageIncomplete(ordered) }
        return ordered.isEmpty ? .noFaultObserved : .priorFaultFound(ordered)
    }

    /// Earlier attempts at the same card that were not linked to this one,
    /// because the card was added again instead of retried. Oldest first.
    /// Without rows there is nothing to compare, so a new run is judged when
    /// it has its results.
    private static func unlinkedFaults(before record: LocalTransferRecord, in records: [LocalTransferRecord],
                                       linked: Set<UUID>) -> (faults: [PriorFault], leavesCardUnproven: Bool) {
        guard !record.results.isEmpty else { return ([], false) }
        let start = records.firstIndex { $0.id == record.id }
            .map { records.index(after: $0) } ?? records.startIndex
        var faults: [PriorFault] = []
        var leavesCardUnproven = false
        for index in records.indices.reversed() {
            let other = records[index]
            guard !other.state.showsInQueue, other.state != .completed, !linked.contains(other.id),
                  isSameCard(other.source, record.source) else { continue }
            // Waiting cards can run in another order than they were added in.
            let ranBefore = other.endedAt.flatMap { end in record.startedAt.map { end <= $0 } } ?? false
            guard index >= start || ranBefore, let found = doubt(from: other, about: record) else { continue }
            if !found.reasons.isEmpty {
                faults.append(PriorFault(attemptID: other.id, reasons: found.reasons))
            } else if found.contentsDiffered
                || wroteAny(of: found.occupiedPaths, card: other.source, in: records[records.index(after: index)...]) {
                leavesCardUnproven = true
            }
        }
        return (faults, leavesCardUnproven)
    }

    /// Whether an attempt at this card put one of these files on a backup. If
    /// not, a different file there can be another card's, and proves nothing.
    private static func wroteAny(of paths: Set<String>, card: LocalTransferResource,
                                 in earlier: ArraySlice<LocalTransferRecord>) -> Bool {
        !paths.isEmpty && earlier.contains { record in
            isSameCard(record.source, card) && record.results.contains { row in
                row.isSuccessStatus && row.destinationPath.map(paths.contains) == true
            }
        }
    }

    /// What an unlinked attempt found about files this card still holds.
    private struct Doubt: Sendable {
        /// Source faults, sorted.
        var reasons: [String]
        /// A copy did not match what was read from the card.
        var contentsDiffered: Bool
        /// Files already on a backup whose contents differ from the card's.
        var occupiedPaths: Set<String>
    }

    private struct AttemptVersion: Hashable, Sendable {
        let id: UUID
        let revision: UInt64
        let state: String
        let rows: Int
        let reason: String?

        init?(_ record: LocalTransferRecord) {
            guard let revision = record.revision, !record.state.showsInQueue else { return nil }
            id = record.id
            self.revision = revision
            state = record.state.rawValue
            rows = record.results.count
            reason = record.failureReason
        }
    }

    /// Views ask on every redraw, and a card can hold thousands of files.
    /// Finished attempts are compared once per saved revision.
    private static let knownDoubts = Mutex<[[AttemptVersion]: Doubt?]>([:])

    private static func doubt(from earlier: LocalTransferRecord, about record: LocalTransferRecord) -> Doubt? {
        guard let first = AttemptVersion(earlier), let second = AttemptVersion(record) else {
            return findDoubt(from: earlier, about: record)
        }
        let key = [first, second]
        if let known = knownDoubts.withLock({ $0[key] }) { return known }
        let found = findDoubt(from: earlier, about: record)
        knownDoubts.withLock {
            if $0.count >= 500 { $0.removeAll() }
            _ = $0.updateValue(found, forKey: key)
        }
        return found
    }

    /// Saved on every row that only failed because the last look at the card
    /// found it changed. Saved records are compared with it, so it must stay.
    static let cardChangedDetail = "The card changed during the copy. Run it again."
    /// No backup has a good copy of this file from before the change, and the
    /// saved part of the earlier one did not match either. Not only a change.
    static let cardChangedInRecoveryDetail = "The card changed while an earlier copy was being recovered. Keep the card."

    /// Through 0.3.3 such a change replaced the result of every file on every
    /// backup. Newer rows always have a detail. One file alone may just as
    /// well have read badly.
    private static func changedAsAWhole(_ record: LocalTransferRecord) -> Bool {
        let planned = record.results.filter(\.isInSelectedPlan)
        guard Set(planned.map(\.path)).count > 1, let counts = record.plannedFileCounts,
              counts.reduce(0, { $0 &+ $1 }) == planned.count else { return false }
        return planned.allSatisfy {
            !$0.isSuccessStatus && $0.failureReason == ResultFailureReason.sourceUnstable.rawValue
                && $0.failureDetail == nil && $0.recordedChecksumBeforeFailure == nil && $0.recopyOutcome == nil
        }
    }

    private static func findDoubt(from earlier: LocalTransferRecord, about record: LocalTransferRecord) -> Doubt? {
        let differsFromRecord = differsFromCardRecord(earlier, about: record)
        // A card that only changed after its files were copied, say because
        // a clip was added, has to be copied again. It read fine.
        let wholeCardChanged = changedAsAWhole(earlier)
        func onlyChanged(_ row: ResultRow) -> Bool {
            row.recordedChecksumBeforeFailure != nil || wholeCardChanged || saysCardChanged(row)
        }
        func isSourceFault(_ row: ResultRow) -> Bool {
            !onlyChanged(row)
                && row.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.isSourceFault == true
        }
        let rows = earlier.results.filter { !$0.isSuccessStatus && (isSourceFault($0) || rowLeavesCardUnproven($0)) }
        var reasons = Set(rows.filter(isSourceFault).compactMap(\.failureReason))
        if let reason = earlier.failureReason.flatMap(ResultFailureReason.init(rawValue:)), reason.isSourceFault,
           !changedAfterReading(earlier, onlyChanged: onlyChanged) {
            reasons.insert(reason.rawValue)
        }
        guard !rows.isEmpty || !reasons.isEmpty,
              stillHolds(rows.isEmpty ? earlier.results : rows, of: earlier, in: record) else {
            return differsFromRecord ? Doubt(reasons: [], contentsDiffered: true, occupiedPaths: []) : nil
        }
        let unproven = rows.filter(rowLeavesCardUnproven)
        let occupied = unproven.filter {
            $0.failureReason == ResultFailureReason.existingDestinationContentDiffers.rawValue
                && $0.recopyOutcome == nil && ResultOutcome(statusText: $0.status) != .checksumMismatch
        }
        return Doubt(reasons: reasons.sorted(), contentsDiffered: differsFromRecord || occupied.count < unproven.count,
                     occupiedPaths: Set(occupied.compactMap(\.destinationPath)))
    }

    /// A clip did not match the card's own ASC MHL record. Only a run that adds
    /// to that record compares them, so a later one may not notice. Every run
    /// looks again for the other concerns, such as an empty clip.
    private static func differsFromCardRecord(_ earlier: LocalTransferRecord, about record: LocalTransferRecord) -> Bool {
        let mismatch = ASCMHLGenerator.GenerationError.recordMismatch
        guard let concern = earlier.sourceMediaConcern, concern.contains(mismatch) else { return false }
        // The text names the clip when there is only one. It may be gone now.
        let named = earlier.results.filter { concern.contains(cardFile($0, of: earlier).path + " does" + mismatch) }
        return stillHolds(named.isEmpty ? earlier.results : named, of: earlier, in: record)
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
    /// reuse file names. So more of the bytes in question must still be there
    /// than now have another size under the same name. Files that are simply
    /// gone say nothing: somebody may have deleted a bad clip. An attempt that
    /// never got to a file leaves only the card's identity to go by.
    private static func stillHolds(_ rows: [ResultRow], of earlier: LocalTransferRecord,
                                   in record: LocalTransferRecord) -> Bool {
        guard !rows.isEmpty else { return true }
        // Finder rewrites .DS_Store, always with the same few sizes.
        var files = Set(rows.lazy
            .filter { !$0.isOmittedBySelection && ($0.path as NSString).lastPathComponent != ".DS_Store" }
            .map { cardFile($0, of: earlier) })
        // Cameras write small index files with the same name and size on every
        // card. Beside a real clip they say nothing.
        let real = files.filter { $0.size >= 65_536 }
        if !real.isEmpty { files = real }
        let paths = Set(files.map(\.path))
        let present = Set(record.results.lazy.map { cardFile($0, of: record) }.filter { paths.contains($0.path) })
        func bytes(_ files: Set<CardFile>) -> Double { files.reduce(0) { $0 + Double(max(0, $1.size)) } }
        let found = files.intersection(present)
        let presentPaths = Set(present.map(\.path))
        let replaced = files.subtracting(found).filter { presentPaths.contains($0.path) }
        return !found.isEmpty && bytes(found) >= bytes(replaced)
    }

    private static func cardFile(_ row: ResultRow, of record: LocalTransferRecord) -> CardFile {
        // The card can be mounted at another path this time.
        let roots = [record.resolvedManifestRoot, record.runSourceURL, record.source.url].compactMap { $0?.path }
        let relative = roots.lazy.compactMap { PathContainment.relativePath(row.path, under: $0) }.first
        return CardFile(path: relative ?? row.path, size: row.size)
    }
}

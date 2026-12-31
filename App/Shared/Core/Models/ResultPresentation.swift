import Foundation
import BitMatchEngine

enum CardSafetyTint: Equatable, Sendable {
    case gray
    case blue
    case green
    case amber
    case red
}

enum LiveResultDestinationPolicy {
    /// One backup is already named in the progress header. Rows need a
    /// destination label only when results can belong to different backups.
    static func showsDestinationInEachRow(backupCount: Int) -> Bool {
        backupCount > 1
    }
}

/// One presentation state for a card everywhere BitMatch names its safety.
/// Only `.safeToErase` can be green, claim verified safety, or permit Eject.
enum CardSafetyState: Equatable, Sendable {
    case waiting
    case preparing
    case copying(progress: Int?)
    case verifying(progress: Int?)
    /// File work has drained, but evidence/reporting and journal settlement
    /// are still in progress. Never a completed verdict.
    case finishing(progress: Int?)
    case safeToErase
    case copiedNotVerified
    case needsAttention
    case failed
    case interrupted

    static let invariantSamples: [Self] = [
        .waiting, .preparing, .copying(progress: 42), .verifying(progress: 31), .finishing(progress: 99),
        .safeToErase, .copiedNotVerified, .needsAttention, .failed, .interrupted,
    ]

    var title: String {
        switch self {
        case .waiting: "Waiting"
        case .preparing: "Preparing"
        case .copying(let progress): Self.progressTitle("Copying", progress: progress)
        case .verifying(let progress): Self.progressTitle("Verifying", progress: progress)
        case .finishing(let progress): Self.progressTitle("Finishing", progress: progress)
        case .safeToErase: "Safe to erase"
        case .copiedNotVerified: "Copied, not verified"
        case .needsAttention: "Needs attention"
        case .failed: "Failed"
        case .interrupted: "Interrupted"
        }
    }

    var symbol: String {
        switch self {
        case .waiting: "clock"
        case .preparing: "hourglass"
        case .copying: "doc.on.doc"
        case .verifying: "checkmark.shield"
        case .finishing: "hourglass"
        case .safeToErase: "checkmark.circle.fill"
        case .copiedNotVerified: "doc.on.doc"
        case .needsAttention: "exclamationmark.triangle.fill"
        case .failed: "xmark.circle.fill"
        case .interrupted: "pause.circle.fill"
        }
    }

    var tint: CardSafetyTint {
        switch self {
        case .waiting: .gray
        case .preparing, .copying, .verifying, .finishing: .blue
        case .safeToErase: .green
        // Amber, like a Quick compare (THESIS decision, 2026-09-25); its
        // symbol and words keep it apart from Needs attention.
        case .copiedNotVerified, .needsAttention, .interrupted: .amber
        case .failed: .red
        }
    }

    var isSafe: Bool { self == .safeToErase }
    var canEject: Bool { isSafe }
    var claimsVerified: Bool { isSafe }
    var isSuccessNotification: Bool { isSafe }

    /// Visible on every finished state that does not prove the source safe.
    /// Active and waiting states use progress wording instead.
    var eraseWarning: String? {
        switch self {
        case .copiedNotVerified, .needsAttention, .failed, .interrupted:
            return "Do not erase the card."
        case .waiting, .preparing, .copying, .verifying, .finishing, .safeToErase:
            return nil
        }
    }

    func headline(cardName: String) -> String {
        let cardStart = cardName.isEmpty ? "The card" : cardName
        let card = cardName.isEmpty ? "the card" : cardName
        switch self {
        case .waiting: return "\(cardStart) is waiting"
        case .preparing: return "Preparing \(card)"
        case .copying: return "Copying \(card)"
        case .verifying: return "Verifying \(card)"
        case .finishing: return "Finishing \(card)"
        case .safeToErase: return "\(cardStart) is safe to erase"
        case .copiedNotVerified: return "\(cardStart) copied, not verified"
        case .needsAttention: return "\(cardStart) needs attention"
        case .failed: return "Transfer failed"
        case .interrupted: return "Transfer interrupted — \(card) is not safe to erase"
        }
    }

    static func make(state: OperationState, verdict: CompletionVerdict, progress: Double? = nil) -> Self {
        let percent = progress.flatMap { value in
            value.isFinite ? Int((min(max(value, 0), 0.99) * 100).rounded(.down)) : nil
        }
        switch state {
        case .idle, .notStarted: return .waiting
        case .inProgress, .resuming: return .preparing
        case .copying, .paused: return .copying(progress: percent)
        case .verifying: return .verifying(progress: percent)
        case .cancelled: return .interrupted
        case .failed: return .failed
        case .completed:
            switch verdict {
            case .success: return .safeToErase
            case .copiedNotVerified: return .copiedNotVerified
            case .issues: return .needsAttention
            case .failed: return .failed
            }
        }
    }

    private static func progressTitle(_ title: String, progress: Int?) -> String {
        progress.map { "\(title) \($0)%" } ?? title
    }
}

struct ResultIntegritySummary {
    let successfulRows: [ResultRow]
    let issueRows: [ResultRow]

    /// Skipped Finder view files: neither a success nor an issue. Whether
    /// the run's skips are proven is in the verdict (`OperationState`), not
    /// in these rows.
    let skippedRows: [ResultRow]

    init(rows: [ResultRow]) {
        successfulRows = rows.filter(\.isSuccessStatus)
        issueRows = rows.filter { !$0.isSuccessStatus && !$0.isSkippedFinderMetadata }
        skippedRows = rows.filter(\.isSkippedFinderMetadata)
    }

    var isSuccessful: Bool {
        issueRows.isEmpty
    }
}

struct ResultIssueGroup: Identifiable {
    let status: String
    let rows: [ResultRow]

    var id: String { status }
}

struct ReportResultStatistics {
    let totalFiles: Int
    let totalBytes: Int64
    let averageFileSizeBytes: Int64?
    let largestFile: ResultRow?
    let smallestFile: ResultRow?
    let extensionCounts: [String: Int]

    init(rows: [ResultRow]) {
        totalFiles = rows.count
        totalBytes = rows.reduce(into: Int64(0)) { total, row in
            let (sum, overflow) = total.addingReportingOverflow(max(0, row.size))
            total = overflow ? .max : sum
        }
        averageFileSizeBytes = rows.isEmpty ? nil : totalBytes / Int64(rows.count)
        largestFile = rows.max { $0.size < $1.size }
        smallestFile = rows.min { $0.size < $1.size }
        extensionCounts = Dictionary(grouping: rows) { row in
            let fileExtension = URL(fileURLWithPath: row.path).pathExtension.uppercased()
            return fileExtension.isEmpty ? "—" : fileExtension
        }.mapValues(\.count)
    }

    func filesPerSecond(duration: TimeInterval) -> Double {
        guard duration > 0 else { return 0 }
        return Double(totalFiles) / duration
    }

    func extensionBreakdown(limit: Int) -> [(ext: String, count: Int)] {
        guard limit > 0 else { return [] }
        let counts: [(ext: String, count: Int)] = extensionCounts.map {
            (ext: $0.key, count: $0.value)
        }
        let ranked = counts.sorted { lhs, rhs in
            lhs.count == rhs.count ? lhs.ext < rhs.ext : lhs.count > rhs.count
        }
        return Array(ranked.prefix(limit))
    }
}

enum CompletionVerdict: Equatable {
    case success
    /// Every row copied and none failed, but nothing was checksum-verified
    /// (Quick mode). Never green, never "safe to erase" — but also not an
    /// "issue" to review, since nothing actually went wrong.
    case copiedNotVerified
    case issues
    case failed

    static func resolve(
        state: OperationState,
        rows: [ResultRow],
        hasErrors: Bool,
        hasCriticalErrors: Bool
    ) -> CompletionVerdict {
        if hasCriticalErrors || state == .failed {
            return .failed
        }

        let summary = ResultIntegritySummary(rows: rows)
        guard case .completed(let info) = state else {
            return .issues
        }

        // Quick mode that copied everything cleanly: the engine never calls
        // it a success, but it is not an issue either.
        if info.copiedNotVerified, !info.success, summary.isSuccessful, !hasErrors {
            return .copiedNotVerified
        }

        if !info.success || !summary.isSuccessful || hasErrors {
            return .issues
        }

        // A completed claim with no successful rows has nothing verified.
        guard !summary.successfulRows.isEmpty else {
            return .issues
        }

        // Green means verified (Promise 2): a row that was copied but never
        // checksum- or byte-verified keeps the run out of success, whatever
        // the run itself reported.
        let successRows = summary.successfulRows
        let copiedNotVerifiedRows = successRows.filter {
            ResultOutcome(statusText: $0.status) == .copiedUnverified
        }
        guard !copiedNotVerifiedRows.isEmpty else {
            return TransferCompletion.verifiedEvidenceAgrees(rows) ? .success : .issues
        }
        // A run where every row is copied-not-verified is Quick mode; a run
        // where only some rows are is an inconsistent result worth review.
        return copiedNotVerifiedRows.count == successRows.count ? .copiedNotVerified : .issues
    }
}

enum ResultPresentation {
    static let incompleteClipExplanation = "the camera may have stopped recording early. The copies match the card."

    static func incompleteClipAdvisory(_ rows: [ResultRow]) -> String? {
        let clipPaths = Set(rows.compactMap { row in
            let name = URL(fileURLWithPath: row.path).lastPathComponent
            return row.clipIntegrity == .incomplete && !name.hasPrefix("._") ? row.path : nil
        })
        guard !clipPaths.isEmpty else { return nil }
        let subject = clipPaths.count == 1 ? "1 clip looks incomplete" : "\(clipPaths.count) clips look incomplete"
        return "\(subject) — \(incompleteClipExplanation)"
    }

    /// Human wording only. These groups never change verification or retry
    /// behavior; they give a failed media file the sidecar context a person
    /// needs when reviewing the finish screen or report.
    static func clipFailureDescriptions(_ rows: [ResultRow]) -> [String] {
        var seenPaths = Set<String>()
        var candidates: [URL] = []
        candidates.reserveCapacity(rows.count)
        for row in rows where seenPaths.insert(row.path).inserted {
            candidates.append(URL(fileURLWithPath: row.path))
        }
        var failedPaths = Set<String>()
        for row in rows where !row.isSuccessStatus && !row.isOmittedBySelection {
            failedPaths.insert(row.path)
        }

        var descriptions: [String] = []
        descriptions.reserveCapacity(failedPaths.count)
        for path in failedPaths.sorted() {
            guard let group = ClipGrouping.group(
                containing: URL(fileURLWithPath: path), among: candidates
            ) else { continue }
            let count = group.files.count
            let names = group.files.map { $0.lastPathComponent }.joined(separator: ", ")
            descriptions.append("Clip \(group.name) failed (\(count) \(count == 1 ? "file" : "files")): \(names)")
        }
        return Array(Set(descriptions)).sorted()
    }

    static func automaticReportNotes(_ rows: [ResultRow]) -> [String] {
        [incompleteClipAdvisory(rows)].compactMap { $0 } + clipFailureDescriptions(rows)
    }

    /// The backup drive shown in a file row. A path under `/Volumes` names
    /// the volume; other locations use the label recorded by the engine.
    static func destinationDriveName(
        for row: ResultRow,
        destinationRoots: [URL] = [],
        destinationNames: [String] = []
    ) -> String? {
        if let path = row.destinationPath {
            let url = URL(fileURLWithPath: path)
            if let mountedVolume = DestinationVolumeLabel.mountedVolumeName(for: url) {
                return mountedVolume
            }
            let comparablePath = ResultPathMatch.comparablePath(path)
            let indexedRoots = destinationRoots.enumerated()
                .map { (index: $0.offset, path: ResultPathMatch.comparablePath($0.element.path)) }
                .sorted { $0.path.count > $1.path.count }
            if let match = indexedRoots.first(where: {
                comparablePath == $0.path || ResultPathMatch.relativePath(comparablePath, under: $0.path) != nil
            }) {
                if destinationNames.indices.contains(match.index), !destinationNames[match.index].isEmpty {
                    return destinationNames[match.index]
                }
                return DestinationVolumeLabel.name(for: destinationRoots[match.index])
            }
        }
        return row.destination.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A PDF backup number attributes a file to one specific destination.
    /// Overlapping or repeated roots cannot establish that association.
    static func reportDestination(for row: ResultRow, destinations: [String]) -> String {
        guard let output = row.destinationPath, output.utf8.first == 0x2F else { return row.destination ?? "—" }
        let path = ResultPathMatch.comparablePath(output)
        var match: Int?
        for (index, root) in destinations.enumerated() where !root.isEmpty {
            let comparable = ResultPathMatch.comparablePath(root)
            guard path == comparable || ResultPathMatch.relativePath(path, under: comparable) != nil else { continue }
            guard match == nil else { return "Unassigned" }
            match = index
        }
        guard let match else { return row.destination ?? "—" }
        return "Backup \(match + 1)"
    }

    static func mediaRows(
        _ rows: [ResultRow],
        allowedExtensions: Set<String>
    ) -> [ResultRow] {
        let normalizedExtensions = Set(allowedExtensions.map { $0.uppercased() })
        return rows.filter { row in
            let fileExtension = URL(fileURLWithPath: row.path).pathExtension.uppercased()
            return !fileExtension.isEmpty && normalizedExtensions.contains(fileExtension)
        }
    }

    static func issueGroups(_ rows: [ResultRow]) -> [ResultIssueGroup] {
        let issues = ResultIntegritySummary(rows: rows).issueRows
        return Dictionary(grouping: issues, by: \.status)
            .map { ResultIssueGroup(status: $0.key, rows: $0.value) }
            .sorted { $0.status < $1.status }
    }

    static func visibleRows(
        _ rows: [ResultRow],
        issuesOnly: Bool,
        limit: Int
    ) -> [ResultRow] {
        let safeLimit = max(0, limit)
        guard safeLimit > 0 else { return [] }

        let summary = ResultIntegritySummary(rows: rows)
        let visibleIssues = Array(summary.issueRows.prefix(safeLimit))
        guard !issuesOnly, visibleIssues.count < safeLimit else {
            return visibleIssues
        }

        let visibleSkips = Array(summary.skippedRows.prefix(safeLimit - visibleIssues.count))
        let remainingCapacity = safeLimit - visibleIssues.count - visibleSkips.count
        let newestSuccesses = summary.successfulRows.suffix(remainingCapacity)
        return visibleIssues + visibleSkips + newestSuccesses
    }
}

/// A backup's stable display name. Filesystem metadata is resolved when the
/// selection changes, then the resulting string is reused while progress
/// ticks rebuild their rows.
enum DestinationVolumeLabel {
    static func resolve(for destination: URL) -> String {
        let volumeName = try? destination.resourceValues(forKeys: [.volumeNameKey]).volumeName
        return name(for: destination, volumeName: volumeName)
    }

    /// Pure counterpart used by presentation and tests. `volumeName` is a
    /// previously resolved label for internal, network or security-scoped
    /// locations; inaccessible locations safely fall back to the folder.
    static func name(for destination: URL, volumeName: String? = nil) -> String {
        if let mountedVolume = mountedVolumeName(for: destination) {
            return mountedVolume
        }
        if let volumeName, !volumeName.isEmpty {
            return volumeName
        }
        return destination.lastPathComponent.isEmpty ? destination.path : destination.lastPathComponent
    }

    /// Only `/Volumes/<name>` is a mounted-volume path. A folder such as
    /// `/Users/mike/Volumes/Project` is an ordinary folder hierarchy.
    static func mountedVolumeName(for url: URL) -> String? {
        let components = url.standardizedFileURL.pathComponents
        guard components.count >= 3,
              components[0] == "/",
              components[1] == "Volumes" else { return nil }
        return components[2]
    }
}

extension ResultFailureReason {
    /// Lead-in for a backup whose failures all share this reason.
    func backupLead(_ name: String) -> String {
        switch self {
        case .outOfSpace: return "\(name) ran out of space"
        case .companionConflict: return "\(name) keeps its own hidden companion files"
        case .sourceUnstable: return "The card changed or could not be read consistently"
        case .sourceReadFailed: return "The card could not be read"
        case .sourceNotConnected: return "The card was not connected"
        case .backupRefused: return "A backup was refused before copying started"
        case .unsupportedSourceEntry: return "The card holds items BitMatch does not copy (a link, pipe, socket, device or resource fork)"
        case .destinationChangedAfterCheck: return "Something wrote to \(name) after BitMatch checked its copies"
        case .destinationMissingAfterCheck: return "Copies went missing from \(name) after BitMatch checked them"
        case .destinationSizeChangedAfterCheck: return "Copies changed size on \(name) after BitMatch checked them"
        case .existingDestinationConflict: return "\(name) already had different files at those names"
        case .existingDestinationContentDiffers: return "\(name) already had files with different contents at those names"
        case .destinationCheckFailed: return "\(name) could not be checked at the end of the run"
        case .destinationReadbackFailed: return "A file on \(name) could not be read during verification"
        case .destinationUnavailable: return "\(name) could not be opened or written"
        case .fileTooLargeForBackup: return "\(name)’s format can’t hold files this large"
        case .earlierCopyUnusable: return "The saved part of an earlier copy could not be used"
        }
    }
}

/// Summaries describe retained result evidence, never infer completion from an empty list.
struct DestinationResultSummary: Identifiable {
    let id: String
    let title: String
    let rows: [ResultRow]
    var verificationMode: VerificationMode? = nil
    var issueTitle: String? = nil
    var hasKnownBackup = true
    var conflictingPaths: Set<String> = []

    /// The raw rows remain available for diagnostics. Only unambiguous
    /// copies may contribute to the verification totals.
    func confirms(_ row: ResultRow) -> Bool {
        hasKnownBackup && !conflictingPaths.contains(row.path)
    }

    var reviewNote: String? {
        if !hasKnownBackup { return "Couldn’t match these results to one backup." }
        if !conflictingPaths.isEmpty { return "Conflicting results. Review this backup." }
        return nil
    }

    var hidingExclusions: Self {
        let selected = rows.filter { ResultOutcome(statusText: $0.status) != .excludedAppleDouble }
        return Self(id: id, title: title, rows: selected, verificationMode: verificationMode,
                    issueTitle: issueTitle, hasKnownBackup: hasKnownBackup, conflictingPaths: conflictingPaths)
    }

    var issueCount: Int { rows.filter { !$0.isSuccessStatus && !$0.isOmittedBySelection }.count }
    var excludedCount: Int { rows.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }.count }
    /// Skipped Finder view files on this backup: not an issue and not an
    /// exclusion; the run's verdict says whether they are proven.
    var skippedCount: Int { rows.filter(\.isSkippedFinderMetadata).count }
    var unverifiedCount: Int {
        rows.filter {
            $0.isSuccessStatus && (verificationMode == .quick || !confirms($0) || !$0.hasVerifiedCopyEvidence)
        }.count
    }
    /// Non-nil only when issueCount > 0 and every failing row carries the same known reason.
    var sharedFailureReason: ResultFailureReason? {
        let failing = rows.filter { !$0.isSuccessStatus && !$0.isOmittedBySelection }
        guard !failing.isEmpty else { return nil }
        let reasons = failing.map { $0.failureReason.flatMap(ResultFailureReason.init(rawValue:)) }
        guard let reason = reasons.first ?? nil, reasons.allSatisfy({ $0 == reason }) else { return nil }
        return reason
    }
    var needsAttention: Bool {
        rows.count == skippedCount || issueCount > 0 || unverifiedCount > 0 || excludedCount > 0
    }
    var detail: String {
        guard !rows.isEmpty else { return "No files recorded" }
        let skipped = skippedCount
        let skipSuffix = skipped == 0 ? "" : " · \(skipped) Finder view \(skipped == 1 ? "file" : "files") skipped"
        if issueCount > 0 { return (issueCount == 1 ? "1 file failed" : "\(issueCount) files failed") + skipSuffix }
        if let reviewNote { return reviewNote }
        if excludedCount > 0 {
            let verified = rows.count - issueCount - excludedCount - skipped - unverifiedCount
            return "\(verified) verified, \(unverifiedCount) unverified, \(excludedCount) intentionally excluded" + skipSuffix
        }
        let counted = rows.count - skipped
        guard counted > 0 else { return "No files copied" + skipSuffix }
        if unverifiedCount > 0 {
            return (unverifiedCount == counted
                ? "\(counted) \(counted == 1 ? "file" : "files") copied, contents not verified"
                : "\(unverifiedCount) of \(counted) files not verified") + skipSuffix
        }
        if counted == 1 { return "Checksum matched for 1 file" + skipSuffix }
        return "Checksums matched for \(counted) of \(counted) files" + skipSuffix
    }

    static func make(rows: [ResultRow], destinations: [URL], verificationMode: VerificationMode? = nil) -> [Self] {
        // Match path text only. History must still work when the drives
        // are gone, including /var and /private/var spellings of one root.
        let resolved = ResultPathMatch.comparablePath
        let roots = destinations.map { resolved($0.path) }
        let occurrences = Dictionary(grouping: roots.indices, by: { roots[$0] })
        let titles = destinations.map(TransferOutcomePresentation.destinationLabel)
        let drives = destinations.map(TransferOutcomePresentation.destinationDriveName)
        let distinctIndices = occurrences.values.compactMap(\.first)
        func owner(of path: String) -> Int? {
            var owner: Int?
            for index in distinctIndices where ResultPathMatch.relativePath(path, under: roots[index]) != nil {
                guard owner == nil else { return nil }
                owner = index
            }
            return owner
        }

        var assigned = Array(repeating: [ResultRow](), count: roots.count)
        var remaining: [String: [ResultRow]] = [:]
        var outputs: [String: String] = [:]
        var firstCopy: [String: Int] = [:]
        var disagreements: Set<String> = []
        var conflicts = Array(repeating: Set<String>(), count: roots.count)

        for (index, row) in rows.enumerated() {
            // Compare only successful readbacks. A failed second copy
            // does not erase evidence for the first.
            if verificationMode != .quick, row.hasVerifiedCopyEvidence {
                if let previous = firstCopy[row.path] {
                    let first = rows[previous]
                    if (first.size != row.size || first.checksum != row.checksum)
                        && !TransferCompletion.verifiedEvidenceAgrees([first, row]) {
                        disagreements.insert(row.path)
                    }
                } else {
                    firstCopy[row.path] = index
                }
            }
            if let output = row.destinationPath, output.utf8.first == 0x2F {
                let path = resolved(output)
                if let owner = owner(of: path) {
                    assigned[owner].append(row)
                    if let other = outputs[path], other != row.path {
                        conflicts[owner].insert(other)
                        conflicts[owner].insert(row.path)
                    } else {
                        outputs[path] = row.path
                    }
                    continue
                }
            }
            remaining[row.destination ?? "Other results", default: []].append(row)
        }

        var summaries: [Self] = []
        for index in roots.indices {
            guard let indices = occurrences[roots[index]], indices.first == index else { continue }
            let repeated = indices.count > 1
            let title = titles[index]
            let heading: String
            if repeated {
                heading = "Repeated backup · \(title)"
            } else if titles.firstIndex(of: title) != titles.lastIndex(of: title) {
                heading = "Backup \(index + 1) · \(title)"
            } else {
                heading = title
            }
            let drive = drives[index]
            let short = !repeated && drives.firstIndex(of: drive) == drives.lastIndex(of: drive) ? drive : heading
            if !disagreements.isEmpty {
                for row in assigned[index] where disagreements.contains(row.path) {
                    conflicts[index].insert(row.path)
                }
            }
            summaries.append(Self(id: destinations[index].path, title: heading, rows: assigned[index],
                                  verificationMode: verificationMode, issueTitle: short, hasKnownBackup: !repeated,
                                  conflictingPaths: conflicts[index]))
        }
        for name in remaining.keys.sorted() {
            summaries.append(Self(id: "reported:" + name, title: "Unassigned · \(name)", rows: remaining[name] ?? [],
                                  verificationMode: verificationMode, hasKnownBackup: false))
        }
        return summaries
    }
}

/// Describes saved attempt evidence; never participates in the safety verdict.
struct TransferRecoverySummary: Identifiable {
    let id: String
    let title: String
    let reused: Int
    let copied: Int
    let unverified: Int
    let failed: Int
    let excluded: Int
    let pending: Int?
    /// Skipped Finder view files: outside the saved plan, like exclusions,
    /// but never called excluded.
    var skipped: Int = 0
    var reviewNote: String? = nil
    var recoveryAdvice: String? = nil

    /// A folder grant restores access but cannot resolve a collision. Keep the
    /// operator's evidence and never infer a conflict from a missing result.
    static func folderConflict(in rows: [ResultRow]) -> String? {
        var occupied = false
        for row in rows where !row.isSuccessStatus && !row.isOmittedBySelection {
            switch row.failedOutputMarking {
            case "exclusiveRenameUnavailable", "nameOccupied", "nameTooLong", "swapped", "fileChanged", "markingFailed":
                return "A failed copy may still have its original name. Keep the card and start a new transfer to an empty folder."
            case "swappedNotRestored", "markedButNotSynced":
                return "Check the original and .bitmatch-failed names on the backup. Keep the card and start a new transfer to an empty folder."
            default: break
            }
            if row.failureReason == ResultFailureReason.existingDestinationConflict.rawValue ||
                row.failureReason == ResultFailureReason.existingDestinationContentDiffers.rawValue {
                occupied = true
            }
        }
        return occupied ? "A file conflicts with the card. Keep both versions and start a new transfer to an empty folder." : nil
    }

    /// Explain only faults recorded against this specific backup. A missing
    /// result is pending work, not proof that a particular drive failed.
    static func advice(for group: DestinationResultSummary) -> String? {
        guard group.reviewNote == nil else { return nil }
        let failed = group.rows.filter { !$0.isSuccessStatus && !$0.isOmittedBySelection }
        guard !failed.isEmpty else { return nil }
        if let conflict = folderConflict(in: failed) { return conflict }
        switch group.sharedFailureReason {
        case .outOfSpace:
            return "This backup ran out of space. Make room here before retrying, or start a new transfer to another drive."
        case .destinationReadbackFailed, .destinationCheckFailed:
            return "BitMatch couldn’t check this backup. Check the drive and its connection before retrying."
        case .destinationUnavailable:
            return "BitMatch couldn’t write to this backup. Check the drive and its connection before retrying."
        case .fileTooLargeForBackup:
            return "This backup’s format can’t hold a file this large. FAT32 holds files up to 4 GB. Start a new transfer to a drive with another format, such as exFAT."
        case .earlierCopyUnusable:
            return "BitMatch couldn’t use what an earlier attempt had saved. This backup is not at fault. Start a new transfer to copy everything from the card."
        case .destinationChangedAfterCheck, .destinationSizeChangedAfterCheck, .destinationMissingAfterCheck:
            return "Files changed or disappeared after verification. Stop other writes to this folder and check the backup again."
        default:
            return nil
        }
    }

    static func make(_ record: LocalTransferRecord) -> [Self] {
        let groups = DestinationResultSummary.make(rows: record.results, destinations: record.resultDestinationURLs,
                                                   verificationMode: record.verificationMode)
        let hasUnassigned = groups.count != record.destinations.count || groups.contains { !$0.hasKnownBackup }
        return groups.enumerated().map { index, group in
            // Duplicate/conflicting evidence must not inflate success or hide an issue.
            let files = Dictionary(grouping: group.rows, by: \.path).values
            var reused = 0, copied = 0, unverified = 0, failed = 0, excluded = 0, unsupported = 0, skipped = 0
            for rows in files {
                if rows.allSatisfy({ ResultOutcome(statusText: $0.status) == .excludedAppleDouble }) {
                    excluded += 1
                } else if rows.allSatisfy(\.isSkippedFinderMetadata) {
                    skipped += 1
                } else if rows.allSatisfy(\.isUnsupportedSourceEntry) {
                    failed += 1
                    unsupported += 1
                } else if !rows.allSatisfy(\.isSuccessStatus) {
                    failed += 1
                } else if record.verificationMode == .quick || !rows.allSatisfy({ group.confirms($0) && $0.hasVerifiedCopyEvidence }) {
                    unverified += 1
                } else if rows.allSatisfy(\.wasReused) {
                    reused += 1
                } else {
                    copied += 1
                }
            }
            // Entries BitMatch does not copy are failures, but they were never in
            // the saved plan, so they must not make the pending count come up short.
            let settled = reused + copied + unverified + failed - unsupported
            let plan = record.plannedFileCounts
            let expected = !hasUnassigned && group.conflictingPaths.isEmpty && plan?.count == record.destinations.count
                ? plan?[index] : nil
            return Self(id: group.id, title: group.title, reused: reused, copied: copied,
                        unverified: unverified, failed: failed, excluded: excluded,
                        pending: expected.flatMap { $0 >= settled ? $0 - settled : nil }, skipped: skipped,
                        reviewNote: group.reviewNote,
                        recoveryAdvice: failed > 0 ? advice(for: group) : nil)
        }
    }
}

import Foundation
import BitMatchEngine

/// Summary of a completed copy/verify operation, shared between the report
/// exporter and the report views on both macOS and iPadOS. Extracted from the
/// macOS-only `ReportView` so report generation can run cross-platform.
struct ReportSummary {
    let jobID: UUID
    let started: Date
    let finished: Date
    let mode: AppMode
    let source: String
    let destinations: [String]
    let totalFiles: Int
    let matched: Int
    let issues: Int
    let workers: Int?
    var verifyWorkers: Int? = nil
    var verifyLanes: Int? = nil
    let appVersion: String
    let osVersion: String
    let client: String
    let production: String
    let company: String
    let verificationMethod: String
    var verificationMode: VerificationMode? = nil
    var verificationScope: VerificationScopeEvidence? = nil
    var verificationScopeNote: String? = nil
    let totalBytesProcessed: Int64
    let averageSpeed: Double // MB/s
    var copyDurationSeconds: TimeInterval? = nil
    var verifyDurationSeconds: TimeInterval? = nil
    let clientLogoData: Data?
    let companyLogoData: Data?
    let photographyJob: PhotographerReportPayload?
    var operatorName: String? = nil
    var notes: String? = nil
    /// The same fail-safe card verdict shown by the outcome screen. Report
    /// rendering must never infer safety from an empty issue list alone.
    var safetyState: CardSafetyState = .needsAttention
    var hasRecordedTiming: Bool = true
    /// PDF wording only; never changes the saved verdict or erase permission.
    var verifiedSelection: VerifiedReportSelection? = nil
    /// Only a proven Finder skip is omitted from the PDF issue list.
    var finderSkipsProven: Bool = false
    /// Failed final checks of Start-skipped files remain issues, not copied files.
    var excludedFromFileCounts: Set<UUID> = []
    /// Set for a PDF made later from History. It repeats what was verified
    /// then and cannot say the card is safe to erase now.
    var laterCopy: LaterCopy? = nil
    enum LaterCopy {
        case unchecked, cardChanged

        /// Why a later PDF, CSV or JSON takes back "Safe to erase", or what
        /// it adds to a verdict that was never safe. On the Mac a check that
        /// could not read a drive ends up here as well.
        static let changedGuidance = "The card or a backup changed or could not be read after this transfer. Keep the card and run it again."
    }
}

extension ReportSummary {
    /// "2 copy · 1 verify" for runs that recorded both stages, "2 copy · 1 verify
    /// × 2 lanes" when the backups verified in lanes (lanes, not drives: a
    /// drives the system could not identify share one lane); older
    /// evidence carries one figure.
    var workersDescription: String? {
        guard let workers else { return nil }
        guard let verifyWorkers else { return "\(workers) parallel" }
        guard verifyWorkers > 0 else { return "\(workers) copy · no verify" }
        if let verifyLanes, verifyLanes > 1 { return "\(workers) copy · \(verifyWorkers) verify × \(verifyLanes) lanes" }
        return "\(workers) copy · \(verifyWorkers) verify"
    }
}

/// Opaque, exact-scope proof for a neutral selected-file PDF banner. Automatic
/// reports are rendered before report/journal completion, so this is never a
/// persisted final-handoff qualification or permission to erase the card.
struct VerifiedReportSelection: Sendable {
    private struct RowFact: Equatable, Sendable {
        let path: String
        let status: String
        let size: Int64
        let checksum: String?
        let destination: String?
        let destinationPath: String?
        let clipIntegrity: ClipIntegrityFinding?
        let wasReused: Bool
        // A row can keep its status and checksum while acquiring a failure.
        let hasVerifiedCopyEvidence: Bool

        init(_ row: ResultRow) {
            path = row.path; status = row.status; size = row.size; checksum = row.checksum
            destination = row.destination; destinationPath = row.destinationPath
            clipIntegrity = row.clipIntegrity; wasReused = row.wasReused
            hasVerifiedCopyEvidence = row.hasVerifiedCopyEvidence
        }
    }

    private let jobID: UUID
    private let source: String
    private let destinations: [String]
    private let mode: VerificationMode
    private let scope: VerificationScopeEvidence
    private let rows: [RowFact]

    private init(jobID: UUID, source: URL, destinations: [URL], mode: VerificationMode, rows: [ResultRow]) {
        self.jobID = jobID; self.source = source.path
        self.destinations = destinations.map(\.path); self.mode = mode
        self.scope = VerificationScopeEvidence(selectedMode: mode, results: rows)
        self.rows = rows.map(RowFact.init)
    }

    static func saved(_ record: LocalTransferRecord) -> Self? {
        guard TransferOutcomePresentation.hasVerifiedSelectedFiles(record) else { return nil }
        return Self(jobID: record.id, source: record.runSourceURL ?? record.source.url,
            destinations: record.resultDestinationURLs, mode: record.verificationMode, rows: record.results)
    }

    /// Called only with the authoritative, lineage-checked report verdict.
    static func folder(jobID: UUID, source: URL, destinations: [URL],
                       mode: VerificationMode, rows: [ResultRow]) -> Self? {
        guard CardFolderScope.isSubfolder(source), mode != .quick,
              rows.contains(where: \.hasVerifiedCopyEvidence),
              TransferCompletion.verifiedEvidenceAgrees(rows) else { return nil }
        return Self(jobID: jobID, source: source, destinations: destinations, mode: mode, rows: rows)
    }

    static func beforeReport(operation: FileOperation, expectedMode: VerificationMode,
                             handoffIssues: [String], project: TransferCompletion.ProjectGate,
                             reportJobID: UUID, priorSourceFaultPreventsSafeClaim: Bool) -> Self? {
        // A queue qualification alone only says the next transfer may start.
        guard !priorSourceFaultPreventsSafeClaim else { return nil }
        // The authoritative classifier/manifest, exact coverage, MHL and project
        // gates already passed. This says nothing about the report being written.
        guard TransferCompletion.expectedExclusionQueueQualification(operation: operation,
            expectedMode: expectedMode, handoffIssues: handoffIssues, reportIssue: nil, project: project) != nil else { return nil }
        let rows = TransferCompletion.rows(from: operation)
        // A skipped Finder view file passes only because the qualification
        // above already applied `finderMetadataSkipsProven` to this operation.
        guard TransferCompletion.verifiedEvidenceAgrees(rows) else { return nil }
        return Self(jobID: reportJobID, source: operation.sourceURL, destinations: operation.destinationURLs,
            mode: expectedMode, rows: rows)
    }

    func matches(summary: ReportSummary, rows: [ResultRow]) -> Bool {
        guard let currentScope = summary.verificationScope else { return false }
        return summary.mode == .copyAndVerify && summary.jobID == jobID && summary.source == source
            && summary.destinations == destinations && summary.verificationMode == mode
            && currentScope.selectedMode == mode && mode != .quick && summary.issues == 0
            && currentScope.countsBasis == scope.countsBasis
            && currentScope.recordedSelectedSourceFiles == scope.recordedSelectedSourceFiles
            && currentScope.recordedSelectedResults == scope.recordedSelectedResults
            && currentScope.recordedVerifiedResults == scope.recordedVerifiedResults
            && currentScope.recordedExcludedSourceFiles == scope.recordedExcludedSourceFiles
            && currentScope.recordedSkippedFinderMetadata == scope.recordedSkippedFinderMetadata
            && summary.safetyState == .needsAttention && self.rows == rows.map(RowFact.init)
    }
}

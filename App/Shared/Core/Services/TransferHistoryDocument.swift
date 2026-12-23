// TransferHistoryDocument.swift - One transfer's history, exported as PDF, JSON or CSV
import SwiftUI
import UniformTypeIdentifiers
import BitMatchEngine

/// The file `TransferLibraryView` exports for one journal record. It holds
/// report data (and optional PDF previews): no security-scoped bookmarks or
/// credentials leave the journal.
struct TransferHistoryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .commaSeparatedText, .pdf] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }

    /// `history` is the whole journal: an exported verdict must see the
    /// record's lineage, like every other surface. `cardChanged` is what
    /// BitMatch saw later: it takes back a saved "Safe to erase", as the row
    /// and the PDF do, and any other verdict gets a note about it.
    init(record: LocalTransferRecord, history: [LocalTransferRecord], asCSV: Bool, cardChanged: Bool = false) throws {
        let scope = VerificationScopeEvidence(record: record)
        let savedVerdict = TransferLibraryPresentation.safetyState(for: record, in: history)
        let safe = savedVerdict.isSafe && !cardChanged
        let verdictTitle = savedVerdict.isSafe && cardChanged ? "Keep the card"
            : CardFolderScope.isSubfolder(record)
            ? TransferLibraryPresentation.stateLabel(for: record, in: history).title
            : savedVerdict.title
        let verdictNote = cardChanged ? ReportSummary.LaterCopy.changedGuidance : nil
        if asCSV {
            func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            let header = "source,destination,status,bytes,checksum,verification,transfer_state,transfer_summary,project,asc_mhl,client,reused,recorded_status,saved_verdict,saved_safe_to_erase\n"
            let rows = record.results.map { row -> String in
                // The row is about the backup, so it gives what is there. The
                // JSON has the card's values as well.
                let size = row.published?.size ?? row.size
                let checksum = row.published?.sha256 ?? row.checksum ?? ""
                return [row.path, row.destinationPath ?? row.destination ?? "",
                 TransferHistoryResultPresentation.statusText(for: row, mode: record.verificationMode),
                 String(size), checksum,
                 record.verificationMode.rawValue, record.state.rawValue, record.summary,
                 record.reportSettings.projectName, record.generateASCMHL ? "requested" : "not requested",
                 record.reportSettings.clientName, row.wasReused ? "true" : "false", row.status,
                 verdictTitle, safe ? "true" : "false"].map(quote).joined(separator: ",")
            }
            func pair(_ key: String, _ value: String) -> String { quote(key) + "," + quote(value) }
            func detail(_ value: String) -> String {
                guard let first = value.unicodeScalars.first(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }),
                      ["=", "+", "-", "@"].contains(String(first)) else { return value }
                return "'" + value
            }
            let telemetry = record.performanceTelemetry
            // Skipped Finder view files keep their own rows above; one summary
            // line names them, never as an exclusion. Absent with no skips.
            let skipSummary = TransferCompletion.finderMetadataSkipSummary(results: record.results, skipsProven: TransferJournal.finderMetadataSkipsProven(record)).map {
                [pair("recordedSkippedFinderViewFiles", String(scope.recordedSkippedFinderMetadata)),
                 pair("finderViewFiles", $0)]
            } ?? []
            let settingSummary = scope.finderViewFilesSettingLine.map { [pair("finderViewFilesSetting", $0)] } ?? []
            let noteSummary = verdictNote.map { [pair("verdictNote", $0)] } ?? []
            let optionalSummary: [String] = noteSummary + skipSummary + settingSummary
            let timingSummary = ([
                "\n# Summary",
                pair("retryOf", record.retryOf?.uuidString ?? ""),
                pair("plannedFileCounts", record.plannedFileCounts?.map(String.init).joined(separator: ";") ?? ""),
                pair("selectedMode", scope.selectedMode.rawValue),
                pair("savedVerdict", verdictTitle),
                pair("savedSafeToErase", safe ? "true" : "false"),
                pair("selectedModeChecks", scope.configuredChecks ?? "Not recorded for this attempt"),
                pair("recordedSelectedSourceFiles", String(scope.recordedSelectedSourceFiles)),
                pair("recordedSelectedBackupResults", String(scope.recordedSelectedResults)),
                pair("recordedVerifiedBackupResults", String(scope.recordedVerifiedResults)),
                pair("recordedExcludedSourceFiles", String(scope.recordedExcludedSourceFiles))]
                + optionalSummary + [
                pair("evidenceScope", record.plannedFileCounts == nil
                    ? "Original selected-file plan was not saved; export describes recorded results only and cannot establish whole-card safety"
                    : "Saved results only; selected mode does not prove every check finished"),
                pair("operatorName", detail(record.reportSettings.operatorName)),
                pair("notes", detail(record.reportSettings.notes)),
                pair("copyDurationSeconds", record.copyDurationSeconds.map { String($0) } ?? ""),
                pair("verifyDurationSeconds", record.verifyDurationSeconds.map { String($0) } ?? ""),
                pair("overlapDurationSeconds", telemetry?.overlapDurationSeconds.map { String($0) } ?? ""),
                pair("copyBytes", telemetry?.copyBytes.map { String($0) } ?? ""),
                pair("verifyBytes", telemetry?.verifyBytes.map { String($0) } ?? ""),
                pair("mhlDurationSeconds", telemetry?.mhlDurationSeconds.map { String($0) } ?? ""),
                pair("mhlBytes", telemetry?.mhlBytes.map { String($0) } ?? ""),
                pair("destinationRereadsAvoided", telemetry.map { String($0.destinationRereadsAvoided) } ?? ""),
                pair("sourceRereadsAvoided", telemetry.map { String($0.sourceRereadsAvoided) } ?? "")
            ]).joined(separator: "\n")
            data = Data((header + rows.joined(separator: "\n") + timingSummary + "\n").utf8)
        } else {
            // Recorded bytes describe successful selected backup results, not
            // the source sizes attached to failed rows.
            let recordedBytes = TransferJournal.plannedRows(record).filter(\.isSuccessStatus).reduce(into: Int64(0)) { total, row in
                let sum = total.addingReportingOverflow(max(0, row.size))
                total = sum.overflow ? Int64.max : sum.partialValue
            }
            // Do not export security-scoped bookmarks or credentials from the journal.
            struct Report: Encodable {
                let id: UUID
                let retryOf: UUID?
                let plannedFileCounts: [Int]?
                let source: String
                let destinations: [String]
                let state: LocalTransferState
                let summary: String
                let createdAt: Date
                let verificationMode: VerificationMode
                let totalBytesProcessed: Int64
                let savedVerdict: String
                let savedSafeToErase: Bool
                /// Set when BitMatch saw a change after the transfer, omitted otherwise.
                let verdictNote: String?
                let verificationScope: VerificationScopeEvidence
                /// Proof-aware skipped-row summary, omitted with no skips.
                let finderViewFiles: String?
                let selectedFilePlanRecorded: Bool
                let projectName: String
                let clientName: String
                let operatorName: String?
                let notes: String?
                let ascMHLRequested: Bool
                let copyDurationSeconds: TimeInterval?
                let verifyDurationSeconds: TimeInterval?
                let performanceTelemetry: TransferPerformanceTelemetry?
                let results: [HistoryResult]
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            data = try encoder.encode(Report(id: record.id, retryOf: record.retryOf, plannedFileCounts: record.plannedFileCounts, source: (record.runSourceURL ?? record.source.url).path,
                destinations: record.resultDestinationURLs.map(\.path), state: record.state, summary: record.summary,
                createdAt: record.createdAt, verificationMode: record.verificationMode, totalBytesProcessed: recordedBytes,
                savedVerdict: verdictTitle, savedSafeToErase: safe, verdictNote: verdictNote,
                verificationScope: scope, finderViewFiles: TransferCompletion.finderMetadataSkipSummary(results: record.results, skipsProven: TransferJournal.finderMetadataSkipsProven(record)),
                selectedFilePlanRecorded: record.plannedFileCounts != nil,
                projectName: record.reportSettings.projectName, clientName: record.reportSettings.clientName,
                operatorName: EvidenceWriter.normalizedNotes(record.reportSettings.operatorName),
                notes: EvidenceWriter.normalizedNotes(record.reportSettings.notes),
                ascMHLRequested: record.generateASCMHL,
                copyDurationSeconds: record.copyDurationSeconds,
                verifyDurationSeconds: record.verifyDurationSeconds,
                performanceTelemetry: record.performanceTelemetry,
                results: record.results.map { HistoryResult(row: $0, mode: record.verificationMode) }))
        }
    }
}

/// The reports that the queue and History export. The journal knows which
/// cards changed after their transfer, so no screen has to pass that on.
extension LocalTransferJournal {
    func historyDocument(for record: LocalTransferRecord, asCSV: Bool) throws -> TransferHistoryDocument {
        try TransferHistoryDocument(record: record, history: records, asCSV: asCSV,
                                    cardChanged: changedIDs.contains(record.id))
    }

    func historyPDF(for record: LocalTransferRecord, includeThumbnails: Bool) async throws -> Data {
        let history = records
        let changed = changedIDs.contains(record.id)
        let work = Task.detached {
            try await ReportExporter.historyPDF(record: record, history: history, includeThumbnails: includeThumbnails, cardChanged: changed)
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}

/// Export the interpreted status without changing the saved journal row.
/// `recordedStatus` retains old wording when it could overstate verification.
private struct HistoryResult: Encodable {
    let id: UUID
    let path: String
    let status: String
    let recordedStatus: String?
    let size: Int64
    let checksum: String?
    let destination: String?
    let destinationPath: String?
    let clipIntegrity: ClipIntegrityFinding?
    let wasReused: Bool?
    let failureReason: String?
    let failureDetail: String?
    let recordedChecksumBeforeFailure: String?
    /// The file on the backup, when BitMatch added its ASC MHL entry to it.
    let published: ExtendedChainFile?

    init(row: ResultRow, mode: VerificationMode) {
        id = row.id
        path = row.path
        status = TransferHistoryResultPresentation.statusText(for: row, mode: mode)
        recordedStatus = status == row.status ? nil : row.status
        size = row.size
        checksum = row.checksum
        destination = row.destination
        destinationPath = row.destinationPath
        clipIntegrity = row.clipIntegrity
        wasReused = row.wasReused ? true : nil
        failureReason = row.failureReason
        failureDetail = row.failureDetail
        recordedChecksumBeforeFailure = row.recordedChecksumBeforeFailure
        published = row.published
    }
}

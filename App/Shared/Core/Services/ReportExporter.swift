// Core/Services/ReportExporter.swift - The app's side of a transfer report.
import Foundation
import BitMatchEngine

/// The JSON report as the app writes it, with the photographer project section.
typealias ProjectJSONReport = EnhancedJSONReport<PhotographerReportPayload>

/// Builds what only the app knows (the PDF, rendered from `ReportView`, and
/// the photographer project details) and hands it to `EvidenceWriter`, which
/// writes every file.
enum ReportExporter {
    /// Count selected result rows. Gate-failed skips also need the recorded
    /// Start-time skip paths, which the caller must filter first.
    static func countedFileCount(_ results: [ResultRow]) -> Int {
        results.filter(\.isInSelectedPlan).count
    }

    @discardableResult
    static func export(mode: AppMode,
                       jobID: UUID,
                       started: Date,
                       finished: Date,
                       sourceURL: URL?,
                       destinationURLs: [URL],
                       results: [ResultRow],
                       fileCount: Int,
                       matchCount: Int,
                       prefs: ReportPrefs,
                       workers: Int?,
                       verifyWorkers: Int? = nil,
                       verifyLanes: Int? = nil,
                       totalBytesProcessed: Int64,
                       copyDurationSeconds: TimeInterval? = nil,
                       verifyDurationSeconds: TimeInterval? = nil,
                       performanceTelemetry: TransferPerformanceTelemetry? = nil,
                       safetyState: CardSafetyState,
                       generateFullReport: Bool = true,
                       photographerContext: PhotographerReportContext? = nil,
                       verifiedSelection: VerifiedReportSelection? = nil,
                       pdfNotes: String? = nil,
                       plannedRows: [ResultRow]? = nil,
                       skipsProven: Bool = false,
                       excludedFromFileCounts: Set<UUID> = [],
                       replacing: [URL]? = nil,
                       recordIntendedPaths: (@Sendable ([String]) throws -> Void)? = nil,
                       recordIntendedFacts: (@Sendable ([ReportFileFact]) throws -> Void)? = nil,
                       didRemoveStaging: (@Sendable (String) -> Void)? = nil,
                       didRetainStaging: (@Sendable (String, String) -> Void)? = nil,
                       validatePublication: (@Sendable () throws -> Void)? = nil,
                       validateReplacement: (@Sendable (URL) throws -> Void)? = nil,
                       beforePublish: (@Sendable (URL) throws -> Void)? = nil,
                       beforeRestore: (@Sendable (URL) throws -> Void)? = nil) async throws -> [URL] {

        var reportPrefs = prefs
        var automaticNotes = ResultPresentation.automaticReportNotes(results)
        let folderOnly = mode == .copyAndVerify && sourceURL.map(CardFolderScope.isSubfolder) == true
        var verifiedSelection = verifiedSelection
        var safetyState = safetyState
        if folderOnly, safetyState == .safeToErase {
            safetyState = .needsAttention
            automaticNotes.append(CardFolderScope.guidance)
            if let sourceURL, let selectedMode = prefs.verificationMode {
                verifiedSelection = .folder(jobID: jobID, source: sourceURL, destinations: destinationURLs,
                                            mode: selectedMode, rows: results)
            }
        }
        if !automaticNotes.isEmpty {
            reportPrefs.notes = ([EvidenceWriter.normalizedNotes(prefs.notes)].compactMap { $0 } + automaticNotes)
                .joined(separator: "\n")
        }
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let verification = EvidenceWriter.verificationDescription(for: reportPrefs)
        let method = verification.label

        let destinationPaths = destinationURLs.map { $0.path }
        // Only proven Finder skips are omitted from the issue count.
        let issues = results.filter {
            !$0.isSuccessStatus && ResultOutcome(statusText: $0.status) != .excludedAppleDouble
                && !($0.isSkippedFinderMetadata && skipsProven)
        }

        // Calculate performance metrics
        let duration = finished.timeIntervalSince(started)
        let averageSpeed = duration > 0 ? Double(totalBytesProcessed) / duration / 1_048_576 : 0 // MB/s
        let filesPerSecond = duration > 0 ? Double(fileCount) / duration : 0
        let photographerPayload = photographerContext.flatMap {
            // The project's own "Locally Safe" line speaks for the whole card too.
            try? PhotographerReportPayload.make(context: $0, results: results, finishedAt: finished, folderOnly: folderOnly)
        }

        var summary = ReportSummary(
            jobID: jobID,
            started: started,
            finished: finished,
            mode: mode,
            source: sourceURL?.path ?? "—",
            destinations: destinationPaths,
            totalFiles: fileCount,
            matched: matchCount,
            issues: issues.count,
            workers: workers,
            verifyWorkers: verifyWorkers,
            verifyLanes: verifyLanes,
            appVersion: appVersion,
            osVersion: osVersion,
            client: prefs.clientName,
            production: prefs.production,
            company: prefs.company,
            verificationMethod: method,
            verificationMode: prefs.verificationMode,
            totalBytesProcessed: totalBytesProcessed,
            averageSpeed: averageSpeed,
            copyDurationSeconds: copyDurationSeconds,
            verifyDurationSeconds: verifyDurationSeconds,
            clientLogoData: nil,
            companyLogoData: nil,
            photographyJob: photographerPayload,
            operatorName: EvidenceWriter.normalizedNotes(prefs.operatorName),
            notes: EvidenceWriter.normalizedNotes(reportPrefs.notes),
            safetyState: safetyState,
            verifiedSelection: verifiedSelection
        )
        summary.finderSkipsProven = skipsProven
        summary.excludedFromFileCounts = excludedFromFileCounts
        if mode == .copyAndVerify, let selectedMode = prefs.verificationMode {
            summary.verificationScope = VerificationScopeEvidence(selectedMode: selectedMode, results: results,
                                                                  skipFinderViewFiles: prefs.skipFinderViewFiles,
                                                                  plannedRows: plannedRows)
        }

        // Raw CSV/JSON retain the full evidence notes. Only a proof matching
        // this exact PDF can omit its generated keep-source paragraph.
        if verifiedSelection?.matches(summary: summary, rows: results) == true, let pdfNotes {
            summary.notes = EvidenceWriter.normalizedNotes(
                ([EvidenceWriter.normalizedNotes(pdfNotes)].compactMap { $0 } + automaticNotes).joined(separator: "\n"))
        }

        let shouldGenerateFullReport = generateFullReport && prefs.makeReport

        // Generate PDF on main thread (required for SwiftUI views). Every
        // platform renders the same `ReportView` through `ReportPDFRenderer`
        // (Promise 5, "one app everywhere").
        let thumbnails = try await ReportThumbnailService.collect(results: results, enabled: shouldGenerateFullReport && prefs.includeThumbnails)
        let pdfData: Data?
        if shouldGenerateFullReport {
            pdfData = try await ReportPDFRenderer.renderPDFAsync(summary: summary, results: results,
                                                                 thumbnails: thumbnails)
        } else {
            pdfData = nil
        }

        let projectCSV = try photographerContext.map {
            try projectCSVEvidence(context: $0, results: results, folderOnly: folderOnly)
        }
        let projectJSON = try photographerContext.map {
            try PhotographerReportPayload.make(context: $0, results: results, finishedAt: finished, folderOnly: folderOnly)
        }

        try Task.checkCancellation()
        // Auto-save to reports folder
        return try await EvidenceWriter.write(kind: mode.evidenceKind,
                                       destinationURLs: destinationURLs,
                                       pdfData: pdfData,
                                       results: results,
                                       finished: finished,
                                       checksumAlgorithm: verification.primaryAlgorithm,
                                       jobID: jobID,
                                       started: started,
                                       duration: duration,
                                       copyDurationSeconds: copyDurationSeconds,
                                       verifyDurationSeconds: verifyDurationSeconds,
                                       performanceTelemetry: performanceTelemetry,
                                       sourceURL: sourceURL,
                                       fileCount: fileCount,
                                       matchCount: matchCount,
                                       totalBytesProcessed: totalBytesProcessed,
                                       workers: workers,
                                       verifyWorkers: verifyWorkers,
                                       verifyLanes: verifyLanes,
                                       filesPerSecond: filesPerSecond,
                                       prefs: reportPrefs,
                                       generateFullReport: shouldGenerateFullReport,
                                       projectCSV: projectCSV,
                                       projectJSON: projectJSON,
                                       safeToErase: safetyState == .safeToErase,
                                       verificationScope: summary.verificationScope,
                                       skipsProven: skipsProven,
                                       excludedFromFileCounts: excludedFromFileCounts,
                                       replacing: replacing,
                                       recordIntendedPaths: recordIntendedPaths,
                                       recordIntendedFacts: recordIntendedFacts,
                                       didRemoveStaging: didRemoveStaging,
                                       didRetainStaging: didRetainStaging,
                                       validatePublication: validatePublication,
                                       validateReplacement: validateReplacement,
                                       beforePublish: beforePublish,
                                       beforeRestore: beforeRestore)
    }

    /// Re-renders saved evidence without touching the source or changing the journal verdict.
    static func historyPDF(record: LocalTransferRecord, history: [LocalTransferRecord], includeThumbnails: Bool,
                           cardChanged: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        var accesses: [(URL, LocalTransferReadAccess)] = []
        if includeThumbnails {
            for (resource, runRoot) in zip(record.destinations, record.resultDestinationURLs) {
                if let access = try? resource.beginReadAccess() { accesses.append((runRoot, access)) }
            }
        }
        defer { accesses.forEach { $0.1.release() } }
        let previewRows = record.results.map { row -> ResultRow in
            var path: String?
            if let oldPath = row.destinationPath {
                let comparable = ResultPathMatch.comparablePath(oldPath)
                for (runRoot, access) in accesses {
                    let original = ResultPathMatch.comparablePath(runRoot.path)
                    if comparable.hasPrefix(original + "/") {
                        path = access.url.appendingPathComponent(String(comparable.dropFirst(original.count + 1))).path
                        break
                    }
                }
            }
            return ResultRow(id: row.id, path: row.path, status: row.status, size: row.size, checksum: row.checksum,
                destination: row.destination, destinationPath: path, clipIntegrity: row.clipIntegrity, wasReused: row.wasReused)
        }
        let thumbnails = try await ReportThumbnailService.collect(results: previewRows, enabled: includeThumbnails)
        let plannedRows = TransferJournal.plannedRows(record)
        let recordedBytes = plannedRows.filter(\.isSuccessStatus).reduce(into: Int64(0)) { bytes, row in
            let sum = bytes.addingReportingOverflow(max(0, row.size)); bytes = sum.overflow ? Int64.max : sum.partialValue
        }
        let selectedIDs = Set(plannedRows.map(\.id))
        let excludedIDs = Set(record.results.filter { !selectedIDs.contains($0.id) }.map(\.id))
        let files = Set(plannedRows.map(\.path)).count
        let start = record.startedAt ?? record.createdAt
        let finish = record.endedAt ?? start
        let safetyState = TransferLibraryPresentation.safetyState(for: record, in: history)
        // The saved summary may say "verified" even when the saved rows or
        // selected-file plan do not support that verdict. Keep it in the
        // History record/CSV/JSON, but omit it from unsafe regenerated PDFs.
        // The saved verdict's own words for unproven skips, never re-derived,
        // whether or not a skipped row is left.
        let skipMismatch = record.summary.contains(TransferCompletion.finderMetadataSkipMismatch)
        let notes = [EvidenceWriter.normalizedNotes(record.reportSettings.notes),
            safetyState == .safeToErase ? record.summary : SourceFaultLineage.mediaConcern(for: record, in: history),
            skipMismatch ? TransferCompletion.finderMetadataSkipMismatch + "." : nil,
            "Regenerated from saved history. No new verification was performed. Recorded results only.",
            record.startedAt == nil || record.endedAt == nil ? "Some original transfer timing is unavailable." : nil].compactMap { $0 }.joined(separator: "\n")
        let skipsProven = TransferJournal.finderMetadataSkipsProven(record)
        var summary = ReportSummary(jobID: record.id, started: start, finished: finish, mode: .copyAndVerify,
            source: (record.runSourceURL ?? record.source.url).path, destinations: record.resultDestinationURLs.map(\.path), totalFiles: files,
            matched: record.verificationMode == .quick ? 0 : record.results.filter(\.hasVerifiedCopyEvidence).count,
            issues: record.results.filter {
                !$0.isSuccessStatus && ResultOutcome(statusText: $0.status) != .excludedAppleDouble
                    && !($0.isSkippedFinderMetadata && skipsProven)
            }.count,
            workers: nil, appVersion: "", osVersion: "",
            client: record.reportSettings.clientName, production: record.reportSettings.production, company: record.reportSettings.company,
            verificationMethod: record.verificationMode.rawValue, verificationMode: record.verificationMode,
            totalBytesProcessed: recordedBytes, averageSpeed: 0,
            copyDurationSeconds: record.copyDurationSeconds, verifyDurationSeconds: record.verifyDurationSeconds,
            clientLogoData: nil, companyLogoData: nil, photographyJob: nil, operatorName: EvidenceWriter.normalizedNotes(record.reportSettings.operatorName), notes: notes,
            safetyState: safetyState,
            hasRecordedTiming: record.startedAt != nil && record.endedAt != nil,
            verifiedSelection: TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: history)
                ? VerifiedReportSelection.saved(record) : nil)
        summary.finderSkipsProven = skipsProven
        summary.excludedFromFileCounts = excludedIDs
        summary.laterCopy = cardChanged ? .cardChanged : .unchecked
        summary.verificationScope = VerificationScopeEvidence(record: record)
        if record.plannedFileCounts == nil {
            summary.verificationScopeNote = "Original selected-file plan was not saved; this export describes recorded results only."
        } else if TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == false {
            summary.verificationScopeNote = "Saved results do not cover the selected-file plan."
        } else if [.interrupted, .cancelled, .failed].contains(record.state) {
            summary.verificationScopeNote = "Attempt ended before completion; the selected mode does not mean every check finished."
        }
        try Task.checkCancellation()
        return try await ReportPDFRenderer.renderPDFAsync(summary: summary, results: record.results,
                                                          thumbnails: thumbnails)
    }

    /// Converts the engine's authoritative verdict into the one safety state
    /// used by the outcome and PDF. The exporter never infers completeness
    /// from the subset of result rows it happens to receive.
    static func safetyState(
        authoritativeVerdict verdict: TransferCompletion.Verdict,
        rows: [ResultRow]
    ) -> CardSafetyState {
        let state = OperationState.completed(.init(
            success: verdict.success,
            message: verdict.message,
            copiedNotVerified: verdict.copiedNotVerified
        ))
        return CardSafetyState.make(
            state: state,
            verdict: CompletionVerdict.resolve(
                state: state,
                rows: rows,
                hasErrors: false,
                hasCriticalErrors: false
            )
        )
    }

    /// The CSV with the photographer project's columns and summary rows.
    static func makeEnhancedCSV(
        results: [ResultRow],
        started: Date,
        duration: TimeInterval,
        filesPerSecond: Double,
        copyDurationSeconds: TimeInterval? = nil,
        verifyDurationSeconds: TimeInterval? = nil,
        performanceTelemetry: TransferPerformanceTelemetry? = nil,
        photographerContext: PhotographerReportContext?,
        prefs: ReportPrefs? = nil
    ) throws -> String {
        try EvidenceWriter.makeEnhancedCSV(
            results: results,
            started: started,
            duration: duration,
            filesPerSecond: filesPerSecond,
            copyDurationSeconds: copyDurationSeconds,
            verifyDurationSeconds: verifyDurationSeconds,
            performanceTelemetry: performanceTelemetry,
            project: try photographerContext.map { try projectCSVEvidence(context: $0, results: results) },
            prefs: prefs
        )
    }

    /// The JSON report with the photographer project section.
    static func makeEnhancedJSONReport(
        results: [ResultRow],
        jobID: UUID,
        started: Date,
        finished: Date,
        mode: AppMode,
        sourceURL: URL?,
        destinationURLs: [URL],
        fileCount: Int,
        matchCount: Int,
        totalBytesProcessed: Int64,
        duration: TimeInterval,
        copyDurationSeconds: TimeInterval? = nil,
        verifyDurationSeconds: TimeInterval? = nil,
        performanceTelemetry: TransferPerformanceTelemetry? = nil,
        workers: Int?,
        verifyWorkers: Int? = nil,
        verifyLanes: Int? = nil,
        prefs: ReportPrefs,
        photographerContext: PhotographerReportContext?
    ) throws -> ProjectJSONReport {
        try EvidenceWriter.makeEnhancedJSONReport(
            results: results,
            jobID: jobID,
            started: started,
            finished: finished,
            kind: mode.evidenceKind,
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            fileCount: fileCount,
            matchCount: matchCount,
            totalBytesProcessed: totalBytesProcessed,
            duration: duration,
            copyDurationSeconds: copyDurationSeconds,
            verifyDurationSeconds: verifyDurationSeconds,
            performanceTelemetry: performanceTelemetry,
            workers: workers,
            verifyWorkers: verifyWorkers,
            verifyLanes: verifyLanes,
            prefs: prefs,
            project: try photographerContext.map {
                try PhotographerReportPayload.make(context: $0, results: results, finishedAt: finished)
            }
        )
    }

    /// The photographer project's CSV columns and summary rows.
    static func projectCSVEvidence(
        context: PhotographerReportContext,
        results: [ResultRow],
        folderOnly: Bool = false
    ) throws -> ProjectCSVEvidence {
        let payload = try PhotographerReportPayload.make(context: context, results: results,
                                                         finishedAt: nil, folderOnly: folderOnly)
        var summaryRows: [[String]] = [
            ["Locally Safe", payload.isLocallySafe ? "Yes" : "No"],
            ["Fully Backed Up", payload.fullyBackedUpAt?.ISO8601Format() ?? "—"],
        ]
        for evidence in payload.remoteBackupEvidence {
            summaryRows.append(["Off-site Backup", evidence.status, evidence.remotePath ?? "—", evidence.errorSummary ?? ""])
        }
        return ProjectCSVEvidence(
            job: payload.jobName,
            photographer: payload.card.provenance.photographerName,
            camera: payload.card.provenance.cameraName,
            card: String(format: "Card %03d", payload.card.provenance.cardNumber),
            packagePath: payload.card.renderedRelativePath,
            summaryRows: summaryRows
        )
    }
}

extension AppMode {
    var evidenceKind: EvidenceKind {
        switch self {
        case .copyAndVerify: .copyAndVerify
        case .compareFolders: .compareFolders
        case .masterReport: .masterReport
        }
    }
}

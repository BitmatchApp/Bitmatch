import SwiftUI
import ImageIO
import BitMatchEngine

#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ReportView: View {
    typealias Summary = ReportSummary

    let s: Summary
    let rows: [ResultRow]
    var thumbnails = ReportThumbnails()

    private var duration: String {
        guard s.hasRecordedTiming else { return "—" }
        let interval = s.finished.timeIntervalSince(s.started)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: interval) ?? "—"
    }
    
    private var throughput: String {
        guard s.averageSpeed > 0 else { return "—" }
        return String(format: "%.1f MB/s", s.averageSpeed)
    }

    private var phaseDuration: String? {
        TransferOutcomePresentation.phaseDurationText(
            copySeconds: s.copyDurationSeconds,
            verifySeconds: s.verifyDurationSeconds,
            verificationMode: s.verificationMode
        )
    }
    
    private var totalDurationSeconds: TimeInterval {
        s.hasRecordedTiming ? max(0, s.finished.timeIntervalSince(s.started)) : 0
    }

    private var reportStatistics: ReportResultStatistics {
        ReportResultStatistics(rows: rows.filter { !s.excludedFromFileCounts.contains($0.id) })
    }
    
    private var filesPerSecond: Double {
        reportStatistics.filesPerSecond(duration: totalDurationSeconds)
    }
    
    private var averageFileSize: String {
        guard let average = reportStatistics.averageFileSizeBytes else { return "—" }
        return ByteCountPresentation.fileSize(average)
    }
    
    private var largestFile: ResultRow? {
        reportStatistics.largestFile
    }
    
    private var smallestFile: ResultRow? {
        reportStatistics.smallestFile
    }
    
    private var extensionBreakdown: [(ext: String, count: Int)] {
        reportStatistics.extensionBreakdown(limit: 5)
    }
    
    private var manifestPreview: [ResultRow] {
        rows
    }

    private var verifiedFileCount: Int {
        // Older Quick records may carry a legacy "✅ Match" status. That
        // text cannot turn a size-only check into content verification.
        guard !selectedQuickMode else { return 0 }
        if s.mode != .copyAndVerify { return rows.filter(\.isVerifiedStatus).count }
        return rows.filter(TransferOutcomePresentation.isVerified).count
    }

    private var selectedQuickMode: Bool {
        s.verificationScope?.selectedMode == .quick || s.verificationMode == .quick
    }

    private func statusPresentation(for row: ResultRow) -> ResultStatusPresentation {
        if (selectedQuickMode && row.isSuccessStatus)
            || (s.mode == .copyAndVerify && row.isVerifiedStatus && !row.hasVerifiedCopyEvidence) {
            return ResultStatusPresentation(tone: .unverified, symbol: "doc.on.doc")
        }
        return ResultStatusPresentation.make(status: row.status)
    }
    
    private var issueCount: Int {
        reportIssueRows.count
    }

    private var reportIssueRows: [ResultRow] {
        // The saved proof, not a row's status alone, makes a skip neutral.
        rows.filter {
            !$0.isSuccessStatus && ResultOutcome(statusText: $0.status) != .excludedAppleDouble
                && !($0.isSkippedFinderMetadata && s.finderSkipsProven)
        }
    }

    /// Most rows listed with their reason in each issue group. A card pulled
    /// mid-copy can fail thousands of files, which File results still lists.
    static let issueRowLimit = 100

    private var sourceIssueWarnings: [String] {
        var warnings: [String] = []
        if reportIssueRows.contains(where: { $0.failureReason == ResultFailureReason.sourceUnstable.rawValue }) {
            warnings.append("The card changed or could not be read consistently. Keep the card.")
        }
        if reportIssueRows.contains(where: { $0.failureReason == ResultFailureReason.sourceReadFailed.rawValue }) {
            warnings.append("The card could not be read. Keep the card.")
        }
        return warnings
    }

    private var excludedResultCount: Int {
        rows.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }.count
    }

    private var selectedFilesVerified: Bool {
        s.verifiedSelection?.matches(summary: s, rows: rows) == true
    }

    private var reportUnsafeReason: String {
        Self.excludedSelectionReason(
            safetyState: s.safetyState, hasPhotographyJob: s.photographyJob != nil, rows: rows,
            reportIssueRows: reportIssueRows, selectedQuickMode: selectedQuickMode,
            selectedFilesVerified: selectedFilesVerified
        ) ?? Self.unsafeReportReason(safetyState: s.safetyState, photographyJob: s.photographyJob)
    }

    /// The reason for a run whose selected files verified while AppleDouble
    /// files were excluded, or nil to use the general reason. Skipped Finder
    /// view files are left out of "selected" only when this report's proof
    /// (`selectedFilesVerified`) covers them; unproven, they are not verified.
    static func excludedSelectionReason(
        safetyState: CardSafetyState, hasPhotographyJob: Bool, rows: [ResultRow],
        reportIssueRows: [ResultRow], selectedQuickMode: Bool, selectedFilesVerified: Bool
    ) -> String? {
        let selected = rows.filter { !$0.isOmittedBySelection }
        let excludedCount = rows.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }.count
        guard safetyState == .needsAttention, !hasPhotographyJob,
              excludedCount > 0, reportIssueRows.isEmpty, !selected.isEmpty,
              selected.allSatisfy(\.isSuccessStatus),
              selectedFilesVerified || !rows.contains(where: \.isSkippedFinderMetadata) else { return nil }
        if selectedQuickMode {
            return "Quick mode did not verify file contents. AppleDouble metadata was intentionally excluded; the whole card was not backed up."
        }
        guard TransferCompletion.verifiedEvidenceAgrees(selected) else { return nil }
        return "Recorded selected results are marked verified, but complete handoff evidence was not established. Review the report details before erasing the card."
    }

    private var isFullyVerified: Bool { s.safetyState == .safeToErase }
    
    private var totalSizeFormatted: String {
        ByteCountPresentation.fileSize(s.totalBytesProcessed)
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header with logos
            headerSection
            
            Divider().padding(.vertical, 12)
            
            // Summary Section
            summarySection

            if let notes = s.notes, !notes.isEmpty {
                Divider().padding(.vertical, 12)
                notesSection(notes)
            }

            if s.photographyJob != nil {
                Divider().padding(.vertical, 12)
                photographyJobSection
            }
            
            Divider().padding(.vertical, 12)
            
            // Performance Metrics
            metricsSection
            
            Divider().padding(.vertical, 12)
            
            environmentSection
            
            Divider().padding(.vertical, 12)
            
            // Technical Details
            technicalSection
            
            Divider().padding(.vertical, 12)
            
            // File Statistics
            statisticsSection
            
            if !extensionBreakdown.isEmpty {
                Divider().padding(.vertical, 12)
                extensionSection
            }
            
            Divider().padding(.vertical, 12)
            manifestSection
            
            // Issues Detail (if any)
            if issueCount > 0 {
                Divider().padding(.vertical, 12)
                issuesSection
            }
            
            // Success Badge or Issues Summary
            Spacer(minLength: 20)
            
            outcomeSection
            
            Spacer(minLength: 0)
            
            // Footer
            Divider()
            footerSection
        }
        .padding(.top, 20)
        .padding(.horizontal, 32)
        .padding(.bottom, 28)
        .frame(width: 612)
        .frame(minHeight: 792) // US Letter height
        .background(Color.white)
    }
    
    private func notesSection(_ notes: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notes & handoff issues").font(.headline)
            Text(notes).font(.body).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var outcomeSection: some View {
        if Self.shouldShowSuccessBadge(safetyState: s.safetyState, photographyJob: s.photographyJob) {
            successBadge
        } else if selectedFilesVerified {
            pdfOutcomeSection
        } else {
            unsafeSummary
        }
    }

    var pdfBlocks: [ReportPDFBlock] {
        var blocks: [ReportPDFBlock] = []
        func append<V: View>(separated: Bool = true, manifest: Bool = false,
                             nativeRow: (@MainActor (ReportView) -> ReportPDFNativeRow?)? = nil,
                             makeView: @escaping @MainActor (ReportView) -> V) {
            blocks.append(ReportPDFBlock(continuesManifest: manifest, nativeRow: nativeRow) { report in
                AnyView(VStack(alignment: .leading, spacing: 0) {
                    if separated { Divider().padding(.vertical, 12) }
                    makeView(report)
                })
            })
        }

        append(separated: false) { $0.headerSection }
        append { $0.pdfOutcomeSection }
        append { $0.pdfSummarySection }
        // Problems come before the file list, which can run to many pages.
        let issueCount = self.issueCount
        if issueCount > 0 {
            append { _ in Text("Issues Detail (\(issueCount))").font(.system(size: 14, weight: .semibold)) }
            for warning in sourceIssueWarnings {
                append { _ in Text(warning)
                    .font(.system(size: 10)) }
            }
            for group in ResultPresentation.issueGroups(reportIssueRows) {
                let groupStatus = group.status
                let groupCount = group.rows.count
                for (index, row) in group.rows.prefix(Self.issueRowLimit).enumerated() {
                    append(separated: false) { report in
                        VStack(alignment: .leading, spacing: 4) {
                            if index == 0 { report.issueGroupHeader(status: groupStatus, count: groupCount) }
                            report.issueDataRow(row).padding(.leading, 16)
                        }.padding(.top, index == 0 ? 12 : 4)
                    }
                }
                if groupCount > Self.issueRowLimit {
                    append(separated: false) { report in
                        report.issueOverflowNotice(count: groupCount).padding(.leading, 16)
                    }
                }
            }
        }
        if let notes = s.notes, !notes.isEmpty {
            let lines = notes.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                append(separated: index == 0) { _ in
                    VStack(alignment: .leading, spacing: 5) {
                        if index == 0 { Text("Notes").font(.system(size: 12, weight: .semibold)) }
                        Text(line.isEmpty ? " " : line).font(.system(size: 10))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        if s.photographyJob != nil { append { $0.photographyJobSection } }
        append { $0.pdfLocationsSection }
        if thumbnails.requestedCount > 0 {
            append { report in
                Text(report.thumbnails.notice).font(.system(size: 9)).foregroundColor(.secondary)
            }
        }
        // The qualified PDF stays focused on footage. Exact excluded paths
        // remain in the original evidence rows, CSV/JSON and History details.
        let selectedFilesVerified = self.selectedFilesVerified
        let manifestRowIndices = selectedFilesVerified
            ? rows.indices.filter { ResultOutcome(statusText: rows[$0].status) != .excludedAppleDouble }
            : Array(rows.indices)
        if manifestRowIndices.isEmpty {
            append { _ in
                VStack(alignment: .leading, spacing: 10) {
                    Text("File results").font(.system(size: 14, weight: .semibold))
                    Text("No result rows were recorded in this run.")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
            }
        } else {
            let markKey = pdfMarkKey(for: manifestRowIndices)
            // The first row carries its header so the header cannot be stranded.
            var previewed: Set<String> = []
            for (index, rowIndex) in manifestRowIndices.enumerated() {
                let path = rows[rowIndex].path
                let showPreview = previewed.insert(path).inserted
                let nativeRow: (@MainActor (ReportView) -> ReportPDFNativeRow?)?
                if index > 0 {
                    nativeRow = { report in
                        report.pdfNativeManifestRow(report.rows[rowIndex], showPreview: showPreview)
                    }
                } else {
                    nativeRow = nil
                }
                append(separated: index == 0, manifest: index > 0, nativeRow: nativeRow) { report in
                    VStack(alignment: .leading, spacing: 0) {
                        if index == 0 {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text("File results").font(.system(size: 14, weight: .semibold))
                                Text(markKey).font(.system(size: 9)).foregroundColor(.secondary)
                            }.padding(.bottom, 10)
                        }
                        VStack(spacing: 0) {
                            if index == 0 { report.pdfManifestHeader }
                            Divider()
                            report.pdfManifestRow(report.rows[rowIndex], showPreview: showPreview)
                        }.padding(.horizontal, 8)
                    }
                }
            }
        }
        return blocks
    }

    /// PDF identity lives outside the manifest so it cannot create an empty last page.
    func pdfPageFooter(page: Int, total: Int) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            pdfIdentity
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Page \(page) of \(total)").font(.system(size: 9)).monospacedDigit().fixedSize()
        }.foregroundColor(.secondary)
    }

    private var pdfIdentity: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Job ID: \(s.jobID.uuidString)").font(.system(size: 8, design: .monospaced))
            if !s.appVersion.isEmpty {
                Text("BitMatch v\(s.appVersion) • \(s.osVersion)").font(.system(size: 8))
            }
            if !s.company.isEmpty { Text(s.company).font(.system(size: 8)) }
        }.fixedSize(horizontal: false, vertical: true)
    }

    /// Unusually large identity text remains ordinary paginated content.
    var pdfPaginatedIdentity: ReportPDFBlock {
        ReportPDFBlock(continuesManifest: false) { report in
            AnyView(VStack(alignment: .leading, spacing: 0) {
                Divider().padding(.vertical, 12)
                report.pdfIdentity.foregroundColor(.secondary)
            })
        }
    }

    private var pdfLocationsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Locations").font(.system(size: 12, weight: .semibold))
            Text("Source: \(s.source)")
                .font(.system(size: 9, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(s.destinations.enumerated()), id: \.offset) { index, path in
                Text("Backup \(index + 1): \(path)")
                    .font(.system(size: 9, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func pdfDestination(for row: ResultRow) -> String {
        ResultPresentation.reportDestination(for: row, destinations: s.destinations)
    }

    private var pdfManifestHeader: some View {
        HStack(spacing: 8) {
            Text("").frame(width: 18)
            Text("File").frame(width: 250, alignment: .leading)
            Text("Destination").frame(width: 150, alignment: .leading)
            Text("Size").frame(width: 70, alignment: .trailing)
        }.font(.system(size: 9, weight: .semibold)).foregroundColor(.secondary).padding(.vertical, 6)
    }

    func pdfNativeManifestRow(_ row: ResultRow, showPreview: Bool) -> ReportPDFNativeRow? {
        if showPreview, thumbnails.images[row.path] != nil { return nil }
        let status = statusPresentation(for: row)
        let source = ResultPathMatch.comparablePath(s.source)
        let path = ResultPathMatch.comparablePath(row.path)
        let display = ResultPathMatch.relativePath(path, under: source) ?? row.fileName
        let native = ReportPDFNativeRow.makeIfFits(
            fileName: display,
            destination: pdfDestination(for: row),
            size: ByteCountPresentation.fileSize(row.size),
            glyph: pdfStatusGlyph(for: status.tone),
            tone: status.tone
        )
        return native ?? ReportPDFNativeRow.makeWrapping(
            fileName: display,
            destination: pdfDestination(for: row),
            size: ByteCountPresentation.fileSize(row.size),
            glyph: pdfStatusGlyph(for: status.tone),
            tone: status.tone
        )
    }

    private func pdfManifestRow(_ row: ResultRow, showPreview: Bool) -> some View {
        let status = statusPresentation(for: row)
        let source = ResultPathMatch.comparablePath(s.source)
        let path = ResultPathMatch.comparablePath(row.path)
        let display = ResultPathMatch.relativePath(path, under: source) ?? row.fileName
        return HStack(spacing: 8) {
            Text(pdfStatusGlyph(for: status.tone)).foregroundColor(status.color)
                .font(.system(size: 10)).frame(width: 18, alignment: .leading)
            HStack(spacing: 8) {
                if showPreview, let data = thumbnails.images[row.path],
                   let source = CGImageSourceCreateWithData(data as CFData, nil),
                   let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 56, height: 32)
                }
                Text(display).font(.system(size: 10, weight: .medium)).lineLimit(2).truncationMode(.middle)
            }.frame(width: 250, alignment: .leading)
            Text(pdfDestination(for: row)).font(.system(size: 9)).foregroundColor(.secondary)
                .lineLimit(2).truncationMode(.middle).frame(width: 150, alignment: .leading)
            Text(ByteCountPresentation.fileSize(row.size)).font(.system(size: 10)).frame(width: 70, alignment: .trailing)
        }.padding(.vertical, 5)
    }

    private func pdfStatusGlyph(for tone: ResultStatusTone) -> String {
        switch tone {
        case .verified: "✓"
        case .unverified: "–"
        case .inProgress: "…"
        case .warning: "!"
        case .failure: "×"
        case .neutral: "?"
        }
    }

    /// Explains the marks that this report's file list uses.
    private func pdfMarkKey(for rowIndices: [Int]) -> String {
        var used: [ResultStatusTone] = []
        for index in rowIndices {
            let tone = statusPresentation(for: rows[index]).tone
            if !used.contains(tone) { used.append(tone) }
        }
        let meanings: [(tone: ResultStatusTone, text: String)] = [
            (.verified, "verified"), (.unverified, "not verified"), (.failure, "failed"),
            (.warning, "warning or excluded"), (.inProgress, "not finished"), (.neutral, "skipped or unknown")
        ]
        return meanings.filter { used.contains($0.tone) }
            .map { "\(pdfStatusGlyph(for: $0.tone)) \($0.text)" }
            .joined(separator: "   ")
    }

    private var pdfOutcomeSection: some View {
        let safe = Self.shouldShowSuccessBadge(safetyState: s.safetyState, photographyJob: s.photographyJob)
        let selected = selectedFilesVerified
        let color: Color = safe ? .green : selected ? .secondary : .orange
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: safe ? "checkmark.circle.fill" : selected ? "checkmark.circle" : "exclamationmark.triangle.fill")
            VStack(alignment: .leading, spacing: 3) {
                Text(safe ? "Safe to erase" : selected ? "Selected files verified" : "NOT SAFE TO ERASE")
                    .font(.system(size: 12, weight: .semibold))
                Text(safe ? "All required copies passed verification." : selected
                    ? (CardFolderScope.isSubfolder(URL(fileURLWithPath: s.source))
                       ? CardFolderScope.guidance : "Every selected file verified on each destination.") : reportUnsafeReason)
                    .font(.system(size: 10))
            }
            Spacer(minLength: 0)
        }.foregroundColor(color).padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    func pdfContinuationHeader(manifest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("BitMatch Verification Report - continued")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)
            if manifest { pdfManifestHeader.padding(.horizontal, 8) }
        }
    }

    /// The card this report is about, or nil when no source was recorded.
    private var cardName: String? {
        guard s.source.hasPrefix("/"), s.source != "/" else { return nil }
        let name = VolumeRoute.cardName(for: URL(fileURLWithPath: s.source))
        return name.isEmpty ? nil : name
    }

    @ViewBuilder
    private var headerSection: some View {
        HStack(alignment: .top) {
            // Left side - Report title and date (take up 60% of width)
            VStack(alignment: .leading, spacing: 6) {
                Text(cardName ?? "BitMatch Verification Report")
                    .font(.system(size: 24, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.5)
                
                Text((cardName == nil ? "" : "BitMatch Verification Report · ")
                     + s.finished.formatted(date: .complete, time: .shortened))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                
                if !s.client.isEmpty || !s.production.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        if !s.client.isEmpty {
                            Text("Client: \(s.client)")
                                .font(.system(size: 12, weight: .medium))
                        }
                        if !s.production.isEmpty {
                            Text("Production: \(s.production)")
                                .font(.system(size: 12, weight: .medium))
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            
            // Right side - Logos (PDF-compatible approach)
            VStack(spacing: 10) {
                // Client Logo
                if let clientLogo = s.clientLogoData {
                    #if os(macOS)
                    if let nsImage = NSImage(data: clientLogo) {
                        RepresentableImageView(nsImage: nsImage)
                            .frame(width: 70, height: 50)
                            .clipped()
                    }
                    #else
                    if let uiImage = UIImage(data: clientLogo) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 70, height: 50)
                            .clipped()
                    }
                    #endif
                }
                
                // Company Logo  
                if let companyLogo = s.companyLogoData {
                    #if os(macOS)
                    if let nsImage = NSImage(data: companyLogo) {
                        RepresentableImageView(nsImage: nsImage)
                            .frame(width: 70, height: 50)
                            .clipped()
                    }
                    #else
                    if let uiImage = UIImage(data: companyLogo) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 70, height: 50)
                            .clipped()
                    }
                    #endif
                }
            }
            .frame(width: 100)
        }
    }
    
    private var pdfSummarySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(s.mode == .copyAndVerify ? "Copy & Verify" : "Check") · \(s.verificationScope.map { "Selected \($0.selectedMode.rawValue)" } ?? s.verificationMethod)")
                .font(.system(size: 12, weight: .semibold))
            if let scope = s.verificationScope {
                let sourceNoun = scope.recordedSelectedSourceFiles == 1 ? "file" : "files"
                let issueNoun = issueCount == 1 ? "file issue" : "file issues"
                // A zero sum with no successful saved rows is not evidence
                // that the source or attempted transfer was empty.
                let byteSuffix = rows.contains(where: \.isSuccessStatus)
                    ? " · \(s.totalBytesProcessed == 0 ? "0 B" : totalSizeFormatted)" : ""
                Text("Saved: \(scope.recordedVerifiedResults)/\(scope.recordedSelectedResults) selected backup results marked verified · \(scope.recordedSelectedSourceFiles) recorded source \(sourceNoun) · \(issueCount) \(issueNoun)\(byteSuffix)")
                    .font(.system(size: 10))
                if let checks = scope.configuredChecks {
                    Text("Check plan: \(checks)")
                        .font(.system(size: 9)).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("\(s.totalFiles) \(s.totalFiles == 1 ? "file" : "files") · \(verifiedFileCount) verified \(verifiedFileCount == 1 ? "copy" : "copies") · \(issueCount) file \(issueCount == 1 ? "issue" : "issues") · \(totalSizeFormatted)")
                    .font(.system(size: 10))
            }
            if rows.contains(where: { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }) {
                if selectedFilesVerified {
                    let count = Set(rows.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }.map(\.path)).count
                    Text("\(count) AppleDouble metadata \(count == 1 ? "file" : "files") intentionally excluded.")
                        .font(.system(size: 9)).foregroundColor(.secondary)
                } else {
                    Text("\(excludedResultCount) intentionally excluded \(excludedResultCount == 1 ? "result" : "results")").font(.system(size: 10))
                }
            }
            if let skipLine = TransferCompletion.finderMetadataSkipSummary(results: rows, skipsProven: s.finderSkipsProven) {
                Text("\(skipLine).").font(.system(size: 9)).foregroundColor(.secondary)
            }
            if let setting = s.verificationScope?.finderViewFilesSettingLine {
                Text(setting).font(.system(size: 9)).foregroundColor(.secondary)
            }
            if let note = s.verificationScopeNote {
                Text(note).font(.system(size: 9)).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if s.hasRecordedTiming {
                Text("Elapsed: \(duration)" + (s.averageSpeed > 0 ? " · \(throughput)" : ""))
                    .font(.system(size: 10)).foregroundColor(.secondary)
            }
            if let phaseDuration {
                Text(phaseDuration).font(.system(size: 10)).foregroundColor(.secondary)
            }
            if let operatorName = s.operatorName, !operatorName.isEmpty {
                Text("Operator: \(operatorName)").font(.system(size: 10)).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Verification Summary")
                .font(.system(size: 14, weight: .semibold))
            
            if let operatorName = s.operatorName, !operatorName.isEmpty {
                Text("Operator: \(operatorName)").font(.system(size: 11))
            }
            Grid(horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow {
                    Text("Mode:").foregroundColor(.secondary).font(.system(size: 11))
                    Text(s.mode == .copyAndVerify ? "Copy & Verify" : "Check")
                        .font(.system(size: 11, weight: .medium))
                    
                    Text("Method:").foregroundColor(.secondary).font(.system(size: 11))
                    Text(s.verificationMethod)
                        .font(.system(size: 11, weight: .medium))
                }
                
                GridRow {
                    Text("Duration:").foregroundColor(.secondary).font(.system(size: 11))
                    Text(duration)
                        .font(.system(size: 11, weight: .medium))
                    
                    Text("Throughput:").foregroundColor(.secondary).font(.system(size: 11))
                    Text(throughput)
                        .font(.system(size: 11, weight: .medium))
                }
                
                GridRow {
                    Text("Total Size:").foregroundColor(.secondary).font(.system(size: 11))
                    Text(totalSizeFormatted)
                        .font(.system(size: 11, weight: .medium))
                    
                    Text("Workers:").foregroundColor(.secondary).font(.system(size: 11))
                    Text(s.workersDescription ?? "—")
                        .font(.system(size: 11, weight: .medium))
                }

                if let phaseDuration {
                    GridRow {
                        Text("Phases:").foregroundColor(.secondary).font(.system(size: 11))
                        Text(phaseDuration).font(.system(size: 11, weight: .medium))
                        EmptyView()
                        EmptyView()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    
    @ViewBuilder
    private var metricsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Performance Metrics")
                .font(.system(size: 14, weight: .semibold))
            
            HStack(spacing: 40) {
                StatBox(title: "Average File Size", value: averageFileSize, color: .blue)
                StatBox(title: "Files / Second",
                        value: filesPerSecond > 0 ? String(format: "%.1f", filesPerSecond) : "—",
                        color: .purple)
                StatBox(title: "Largest File",
                        value: formattedFileSize(largestFile),
                        color: .indigo)
                StatBox(title: "Smallest File",
                        value: formattedFileSize(smallestFile),
                        color: .teal)
            }
        }
    }

    @ViewBuilder
    private var photographyJobSection: some View {
        if let payload = s.photographyJob {
            VStack(alignment: .leading, spacing: 10) {
                Text("Project evidence")
                    .font(.system(size: 14, weight: .semibold))

                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                    GridRow {
                        photographyLabel("Job", payload.jobName)
                        photographyLabel("Client", payload.clientName)
                    }
                    GridRow {
                        photographyLabel("Event", payload.eventType.rawValue)
                        photographyLabel("Event date", payload.eventDate.formatted(date: .long, time: .omitted))
                    }
                    GridRow {
                        photographyLabel("Photographer", payload.card.provenance.photographerName)
                        photographyLabel("Camera", payload.card.provenance.cameraName)
                    }
                    GridRow {
                        photographyLabel("Card", String(format: "Card %03d", payload.card.provenance.cardNumber))
                        photographyLabel(
                            "Verified copies",
                            "\(payload.verifiedDestinationCount) exact / \(payload.requiredLocalCopyCount) required"
                        )
                    }
                    GridRow {
                        photographyLabel("RAW", "\(payload.companionCounts.raw)")
                        photographyLabel("JPEG", "\(payload.companionCounts.jpeg)")
                    }
                    GridRow {
                        photographyLabel("Sidecars", "\(payload.companionCounts.sidecar)")
                        photographyLabel(
                            "Locally safe",
                            payload.locallySafeAt?.formatted(date: .abbreviated, time: .standard) ?? "—"
                        )
                    }
                    GridRow {
                        photographyLabel(
                            "Fully backed up",
                            payload.fullyBackedUpAt?.formatted(date: .abbreviated, time: .standard) ?? "—"
                        )
                        photographyLabel("Off-site targets", "\(payload.remoteBackupEvidence.count)")
                    }
                }

                photographyPath("Package", payload.card.renderedRelativePath)
                photographyPath("Preliminary fingerprint", payload.card.provenance.preliminaryFingerprint ?? "—")
                photographyPath("Confirmed fingerprint", payload.card.provenance.confirmedFingerprint ?? "—")

                ForEach(payload.remoteBackupEvidence) { evidence in
                    VStack(alignment: .leading, spacing: 2) {
                        photographyLabel("Off-site", evidence.status)
                        if let remotePath = evidence.remotePath { photographyPath("Remote path", remotePath) }
                        if let errorSummary = evidence.errorSummary { photographyLabel("Off-site warning", errorSummary) }
                    }
                }

                if let notice = Self.photographerVerificationNotice(for: payload) {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.orange)
                }

                ForEach(Array(payload.warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                }
            }
        }
    }

    private func photographyLabel(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 9)).foregroundColor(.secondary)
            Text(value).font(.system(size: 11, weight: .medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func photographyPath(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(title):")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .frame(width: 110, alignment: .trailing)
            Text(value)
                .font(.system(size: 9, design: .monospaced))
                .textSelection(.enabled)
        }
    }
    
    @ViewBuilder
    private var environmentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Environment & Operator")
                .font(.system(size: 14, weight: .semibold))
            
            Grid(horizontalSpacing: 24, verticalSpacing: 6) {
                GridRow {
                    environmentLabel("Client", value: s.client)
                    environmentLabel("Company", value: s.company)
                }
                GridRow {
                    environmentLabel("App Version", value: s.appVersion)
                    environmentLabel("OS Version", value: s.osVersion)
                }
                GridRow {
                    environmentLabel("Verification", value: s.verificationMethod)
                    environmentLabel("Workers", value: s.workersDescription ?? "—")
                }
            }
        }
    }
    
    @ViewBuilder
    private var technicalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Paths")
                .font(.system(size: 14, weight: .semibold))
            
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Text("Source:")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .frame(width: 60, alignment: .trailing)
                    Text(s.source)
                        .font(.system(size: 10, design: .monospaced))
                        .lineLimit(2)
                }
                
                ForEach(s.destinations, id: \.self) { dest in
                    HStack(alignment: .top, spacing: 8) {
                        Text("Destination:")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .frame(width: 60, alignment: .trailing)
                        Text(dest)
                            .font(.system(size: 10, design: .monospaced))
                            .lineLimit(2)
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private var statisticsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("File Statistics")
                .font(.system(size: 14, weight: .semibold))
            
            HStack(spacing: 40) {
                StatBox(title: "File results", value: "\(reportStatistics.totalFiles)", color: .blue)
                StatBox(title: "Verified", value: "\(verifiedFileCount)", color: isFullyVerified ? .green : .orange)
                StatBox(title: "Issues", value: "\(issueCount)", color: issueCount > 0 ? .orange : .gray)
                StatBox(title: "Success Rate",
                       value: String(format: "%.1f%%", reportStatistics.totalFiles == 0 ? 100 : (Double(verifiedFileCount) / Double(reportStatistics.totalFiles) * 100)),
                       color: isFullyVerified ? .green : .orange)
            }
        }
    }
    
    @ViewBuilder
    private var extensionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Top File Types")
                .font(.system(size: 14, weight: .semibold))
            
            HStack(spacing: 12) {
                ForEach(extensionBreakdown, id: \.ext) { item in
                    StatChip(label: item.ext, value: "\(item.count)")
                }
            }
        }
    }
    
    @ViewBuilder
    private var manifestSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Complete Result Manifest")
                .font(.system(size: 14, weight: .semibold))
            
            if manifestPreview.isEmpty {
                Text("No result rows were recorded in this run.")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            } else {
                VStack(spacing: 0) {
                    manifestHeaderRow()
                    Divider()
                    ForEach(manifestPreview, id: \.id) { row in
                        manifestDataRow(for: row)
                        if row.id != manifestPreview.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.gray.opacity(0.15), lineWidth: 1)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.gray.opacity(0.03))
                        )
                )
            }
            
        }
    }
    
    @ViewBuilder
    private func manifestHeaderRow(compact: Bool = false) -> some View {
        HStack(spacing: compact ? 8 : 12) {
            Text("Status")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: compact ? 32 : 44, alignment: .leading)
            Text("File")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: compact ? 132 : 150, alignment: .leading)
            Text("Source")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: compact ? 132 : 140, alignment: .leading)
            Text("Destination")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: compact ? 132 : 140, alignment: .leading)
            Text("Size")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: compact ? 72 : 65, alignment: .trailing)
        }
        .foregroundColor(.secondary)
        .padding(.vertical, 6)
    }
    
    private func manifestDataRow(for row: ResultRow, compact: Bool = false) -> some View {
        HStack(spacing: compact ? 8 : 12) {
            let status = statusPresentation(for: row)
            Image(systemName: status.symbol)
                .foregroundColor(status.color)
                .font(.system(size: 10))
                .frame(width: compact ? 32 : 44, alignment: .leading)
            Text(row.fileName)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: compact ? 132 : 150, alignment: .leading)
            Text(shortDirectoryPath(for: row.path))
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: compact ? 132 : 140, alignment: .leading)
            Text(destinationDisplay(for: row))
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: compact ? 132 : 140, alignment: .leading)
            Text(ByteCountPresentation.fileSize(row.size))
                .font(.system(size: 10, weight: .medium))
                .frame(width: compact ? 72 : 65, alignment: .trailing)
        }
        .padding(.vertical, 4)
    }
    
    @ViewBuilder
    private var issuesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Issues Detail (\(issueCount))")
                .font(.system(size: 14, weight: .semibold))
            ForEach(sourceIssueWarnings, id: \.self) { warning in
                Text(warning).font(.system(size: 10))
            }
            
            let groups = ResultPresentation.issueGroups(reportIssueRows)
            
            VStack(alignment: .leading, spacing: 12) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        issueGroupHeader(group)
                        
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(group.rows.prefix(Self.issueRowLimit), id: \.id) { row in
                                issueDataRow(row)
                            }
                            
                            if group.rows.count > Self.issueRowLimit {
                                issueOverflowNotice(group)
                            }
                        }
                        .padding(.leading, 16)
                    }
                }
            }
        }
    }
    
    private func issueGroupHeader(_ group: ResultIssueGroup) -> some View {
        issueGroupHeader(status: group.status, count: group.rows.count)
    }

    private func issueGroupHeader(status: String, count: Int) -> some View {
        HStack {
            let presentation = ResultStatusPresentation.make(status: status)
            Image(systemName: presentation.symbol)
                .foregroundColor(presentation.color)
                .font(.system(size: 10))
            Text("\(status) (\(count))")
                .font(.system(size: 11, weight: .medium))
        }
    }

    private func issueDataRow(_ row: ResultRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.fileName)
                .font(.system(size: 10, weight: .medium))
            Text("Source: \(shortDirectoryPath(for: row.path))")
                .font(.system(size: 8, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            let destination = destinationDisplay(for: row)
            if destination != "—" {
                Text("Destination: \(destination)")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let detail = row.failureDetail {
                Text(detail).font(.system(size: 8)).foregroundColor(.secondary)
            }
            if let checksum = row.checksum, !checksum.isEmpty {
                Text("Checksum: \(checksum.prefix(16))…")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func issueOverflowNotice(_ group: ResultIssueGroup) -> some View {
        issueOverflowNotice(count: group.rows.count)
    }

    private func issueOverflowNotice(count: Int) -> some View {
        Text("Showing \(Self.issueRowLimit) of \(count) results. File results lists them all.")
            .font(.system(size: 9))
            .foregroundColor(.secondary)
            .italic()
    }

    @ViewBuilder
    private var successBadge: some View {
        HStack {
            Spacer()
            VStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.green)
                
                Text("Safe to erase")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.green)
                
                Text("All required copies passed verification.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.green.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.green.opacity(0.2), lineWidth: 1)
                    )
            )
            Spacer()
        }
    }

    static func shouldShowSuccessBadge(
        safetyState: CardSafetyState,
        photographyJob: PhotographerReportPayload?
    ) -> Bool {
        safetyState == .safeToErase && (photographyJob?.isLocallySafe ?? true)
    }

    static func unsafeReportReason(
        safetyState: CardSafetyState,
        photographyJob: PhotographerReportPayload?
    ) -> String {
        if let notice = photographerVerificationNotice(for: photographyJob) {
            return "The card is not safe to erase because \(notice.lowercased())"
        }
        switch safetyState {
        case .copiedNotVerified:
            return "The card is not safe to erase because Quick mode copied the files without verifying their contents."
        case .needsAttention:
            return "These results do not establish a complete verified backup. Do not erase the card."
        case .failed:
            return "The card is not safe to erase because the transfer failed."
        case .interrupted:
            return "The card is not safe to erase because the transfer was interrupted."
        case .waiting, .preparing, .copying, .verifying, .finishing:
            return "The card is not safe to erase because verification did not finish."
        case .safeToErase:
            return "Every file on every destination was verified."
        }
    }

    static func photographerVerificationNotice(
        for payload: PhotographerReportPayload?
    ) -> String? {
        guard let payload, !payload.isLocallySafe else { return nil }
        return "Photographer verification incomplete — this card is not locally safe."
    }

    private func incompletePhotographerVerificationSummary(notice: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("VERIFICATION INCOMPLETE")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.orange)
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.orange.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.orange.opacity(0.2), lineWidth: 1)
                )
        )
    }

    private var unsafeSummary: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: s.safetyState == .failed ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(s.safetyState == .failed ? .red : .orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("NOT SAFE TO ERASE")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(s.safetyState == .failed ? .red : .orange)
                Text(reportUnsafeReason)
                    .font(.system(size: 11, weight: .medium))
                if issueCount > 0 {
                    Text("Review the \(issueCount) file \(issueCount == 1 ? "issue" : "issues") in this report before trying again.")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill((s.safetyState == .failed ? Color.red : Color.orange).opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke((s.safetyState == .failed ? Color.red : Color.orange).opacity(0.2))
                )
        )
    }
    
    @ViewBuilder
    private var issuesSummaryTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            summaryTableHeader
            summaryTableContent
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.orange.opacity(0.2), lineWidth: 1)
                )
        )
    }
    
    @ViewBuilder
    private var footerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Job ID: \(s.jobID.uuidString)")
                    .font(.system(size: 8, design: .monospaced))
                
                if !s.appVersion.isEmpty {
                    Text("BitMatch v\(s.appVersion) • \(s.osVersion)")
                        .font(.system(size: 8))
                }
            }
            .foregroundColor(.secondary)
            
            Spacer()
            
            if !s.company.isEmpty {
                Text(s.company)
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.top, 8)
    }
    
    // MARK: - Summary Table Components
    
    @ViewBuilder
    private var summaryTableHeader: some View {
        Text("Issues Summary (\(issueCount))")
            .font(.system(size: 12, weight: .semibold))
    }
    
    @ViewBuilder
    private var summaryTableContent: some View {
        let groups = ResultPresentation.issueGroups(reportIssueRows)
        
        VStack(spacing: 2) {
            ForEach(groups) { group in
                summaryTableRow(for: group.status, count: group.rows.count)
            }
        }
    }
    
    @ViewBuilder
    private func summaryTableRow(for status: String, count: Int) -> some View {
        HStack {
            HStack(spacing: 4) {
                Image(systemName: ResultStatusPresentation.make(status: status).symbol)
                    .font(.system(size: 10))
                Text(status)
                    .font(.system(size: 10))
            }
            .foregroundColor(ResultStatusPresentation.make(status: status).color)
            
            Spacer()
            
            Text("\(count) files")
                .font(.system(size: 10, weight: .medium))
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(ResultStatusPresentation.make(status: status).color.opacity(0.1))
        )
    }
}

struct StatBox: View {
    let title: String
    let value: String
    let color: Color
    
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
            
            Text(value)
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundColor(color)
        }
    }
}

private struct StatChip: View {
    let label: String
    let value: String
    
    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .padding(.vertical, 2)
                .padding(.horizontal, 6)
                .background(
                    Capsule()
                        .fill(Color.blue.opacity(0.12))
                )
            Text(value)
                .font(.system(size: 10, weight: .medium))
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.gray.opacity(0.2), lineWidth: 1)
        )
    }
}

private func formattedFileSize(_ row: ResultRow?) -> String {
    guard let row else { return "—" }
    return ByteCountPresentation.fileSize(row.size)
}

@ViewBuilder
private func environmentLabel(_ title: String, value: String) -> some View {
    HStack(spacing: 6) {
        Text("\(title):")
            .font(.system(size: 10))
            .foregroundColor(.secondary)
            .frame(width: 80, alignment: .trailing)
        Text(value.isEmpty ? "—" : value)
            .font(.system(size: 10, weight: .medium))
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

private extension ReportView {
    func shortDirectoryPath(for path: String, components: Int = 3) -> String {
        var url = URL(fileURLWithPath: path)
        if !url.pathExtension.isEmpty {
            url.deleteLastPathComponent()
        }
        var segments = url.pathComponents.filter { $0 != "/" }
        if segments.isEmpty {
            return url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        }
        if segments.count > components {
            segments = Array(segments.suffix(components))
        }
        return segments.joined(separator: "/")
    }
    
    func destinationDisplay(for row: ResultRow) -> String {
        if let destinationPath = row.destinationPath, !destinationPath.isEmpty {
            return shortDirectoryPath(for: destinationPath)
        }
        if let destination = row.destination, !destination.isEmpty {
            return destination
        }
        if let fallback = s.destinations.first {
            return shortDirectoryPath(for: fallback)
        }
        return "—"
    }
}

// Platform-specific image view for better PDF compatibility with images
#if os(macOS)
struct RepresentableImageView: NSViewRepresentable {
    let nsImage: NSImage
    
    func makeNSView(context: Context) -> NSImageView {
        let imageView = NSImageView()
        imageView.image = nsImage
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.imageFrameStyle = .none
        imageView.wantsLayer = true
        return imageView
    }
    
    func updateNSView(_ nsView: NSImageView, context: Context) {
        nsView.image = nsImage
    }
}
#endif

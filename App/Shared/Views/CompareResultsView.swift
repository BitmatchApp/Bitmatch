import SwiftUI
import UniformTypeIdentifiers
import BitMatchEngine

/// Shared comparison outcome on every platform: names each differing path so a
/// reported difference can be investigated, and exports the complete record.
/// Paths are selectable for copying into issue reports.
struct CompareResultsView: View {
    let stats: CompareStats
    let leftName: String
    let rightName: String
    let verificationMode: VerificationMode

    /// Headline wording and tone come from the shared model, so Quick mode
    /// can only ever say "Sizes match, not verified" (amber), never green.
    private var verdict: CompareVerdictPresentation {
        let outcome = CompareOutcome.completed(stats: stats, mode: verificationMode)
        return CompareVerdictPresentation.make(
            outcome,
            leftName: leftName,
            rightName: rightName,
            mode: verificationMode,
            stats: stats
        )
    }

    private var verifiesContents: Bool {
        CompareCheckPlan.make(for: verificationMode).verifiesContents
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CompareVerdictHeader(verdict: verdict)
            if !stats.comparedNothing {
                Text("\(stats.commonCount) \(verifiesContents ? "matching" : "same size") · \(verificationMode.rawValue) mode")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !stats.isClean {
                Divider()
                CheckPathGroup(
                    title: verifiesContents ? "Content differs" : "Size differs",
                    systemImage: "exclamationmark.triangle",
                    paths: stats.mismatchedPaths
                )
                CheckPathGroup(
                    title: "Couldn’t be read",
                    systemImage: "exclamationmark.triangle",
                    paths: stats.unreadablePaths
                )
                CheckPathGroup(
                    title: "Only in \(leftName)",
                    systemImage: "folder",
                    paths: stats.onlyInLeftPaths
                )
                CheckPathGroup(
                    title: "Only in \(rightName)",
                    systemImage: "folder",
                    paths: stats.onlyInRightPaths
                )
                CheckPathGroup(
                    title: "Not compared (links or special files)",
                    systemImage: "questionmark.circle",
                    paths: stats.notComparedPaths
                )
                Divider()
                Text(ComparePresentation.keepOriginalsMessage)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            CheckPathGroup(
                title: "Hidden Mac files and checksum records only in \(leftName)",
                systemImage: "eye.slash",
                paths: stats.hiddenOnlyInLeftPaths
            )
            CheckPathGroup(
                title: "Hidden Mac files and checksum records only in \(rightName)",
                systemImage: "eye.slash",
                paths: stats.hiddenOnlyInRightPaths
            )
            CheckPathGroup(
                title: "Hidden Mac files that differ",
                systemImage: "eye.slash",
                paths: stats.hiddenDifferPaths
            )
            if !stats.comparedNothing {
                CheckExportMenu(filename: "BitMatch-compare") { asCSV in
                    try CompareReportDocument(
                        stats: stats,
                        leftName: leftName,
                        rightName: rightName,
                        verificationMode: verificationMode,
                        asCSV: asCSV
                    )
                }
            }
        }
        .padding(14)
        .background(WorkflowPanel())
    }
}

/// Saves a finished check as a file list, whether or not it found a problem.
struct CheckExportMenu: View {
    let filename: String
    let makeDocument: (_ asCSV: Bool) throws -> CompareReportDocument
    @State private var exportDocument: CompareReportDocument?
    @State private var showExport = false
    @State private var exportType = UTType.commaSeparatedText
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Menu("Export report", systemImage: "square.and.arrow.up") {
                Button("Spreadsheet (CSV)") { export(asCSV: true) }
                Button("JSON report") { export(asCSV: false) }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            Text(ComparePresentation.reportNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .fileExporter(
            isPresented: $showExport,
            document: exportDocument,
            contentType: exportType,
            defaultFilename: filename
        ) { result in
            if case .failure(let error) = result { errorMessage = error.localizedDescription }
        }
    }

    private func export(asCSV: Bool) {
        errorMessage = nil
        do {
            exportDocument = try makeDocument(asCSV)
            exportType = asCSV ? .commaSeparatedText : .json
            showExport = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// A path is evidence. Show one immediately and keep the same reading
/// order for two folders and for a check against a saved record.
struct CheckPathGroup: View {
    let title: String
    let systemImage: String
    let paths: [String]
    private static let maxListedPaths = 200

    var body: some View {
        if let first = paths.first {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(title) (\(paths.count))").font(.headline)
                    pathLabel(first)
                    if paths.count > 1 {
                        let remaining = paths.prefix(Self.maxListedPaths).dropFirst()
                        DisclosureGroup("Other paths (\(remaining.count))") {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(remaining, id: \.self) { path in pathLabel(path) }
                            }
                        }
                        .frame(minHeight: 44)
                        if paths.count > Self.maxListedPaths {
                            Text("Showing the first \(Self.maxListedPaths) paths. Export includes every path.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pathLabel(_ path: String) -> some View {
        Text(path)
            .font(.system(.callout, design: .monospaced))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

struct CompareReportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .commaSeparatedText] }
    let data: Data
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }

    init(
        stats: CompareStats,
        leftName: String,
        rightName: String,
        verificationMode: VerificationMode,
        exportedAt: Date = Date(),
        asCSV: Bool
    ) throws {
        // Quick reads no file, so it can find a difference but never a match.
        let quick = verificationMode == .quick
        if asCSV {
            data = Self.csv([
                // The first box asks for the backup, so "source" and
                // "destination" would mislead. Name the folders instead.
                ("folder-checked", [leftName]),
                ("compared-with", [rightName]),
                // Problems next, so they are near the top of the spreadsheet.
                ("only in \(leftName)", stats.onlyInLeftPaths),
                ("only in \(rightName)", stats.onlyInRightPaths),
                (quick ? "size-differs" : "content-differs", stats.mismatchedPaths),
                ("not-readable", stats.unreadablePaths),
                ("not-compared", stats.notComparedPaths),
                ("hidden file or record only in \(leftName)", stats.hiddenOnlyInLeftPaths),
                ("hidden file or record only in \(rightName)", stats.hiddenOnlyInRightPaths),
                ("hidden file differs", stats.hiddenDifferPaths),
                (quick ? "same-size-not-verified" : "matches", stats.matchingPaths)
            ])
        } else {
            struct Report: Encodable {
                let left: String
                let right: String
                let verificationMode: String
                let exportedAt: Date
                let clean: Bool
                /// Written as false for Quick, and left out otherwise.
                let contentsVerified: Bool?
                let commonCount: Int
                let onlyInLeftCount: Int
                let onlyInRightCount: Int
                let mismatchedCount: Int
                let onlyInLeft: [String]
                let onlyInRight: [String]
                let mismatched: [String]
                let notCompared: [String]
                let matching: [String]?
                let sameSizeNotVerified: [String]?
                /// Left out when there are none.
                let hiddenOnlyInLeft: [String]?
                let hiddenOnlyInRight: [String]?
                let hiddenDiffer: [String]?
                let notReadable: [String]?
            }
            data = try Self.json(Report(
                left: leftName,
                right: rightName,
                verificationMode: verificationMode.rawValue,
                exportedAt: exportedAt,
                clean: stats.isClean && !quick,
                contentsVerified: quick ? false : nil,
                commonCount: stats.commonCount,
                onlyInLeftCount: stats.onlyInLeftCount,
                onlyInRightCount: stats.onlyInRightCount,
                mismatchedCount: stats.mismatchedCount,
                onlyInLeft: stats.onlyInLeftPaths,
                onlyInRight: stats.onlyInRightPaths,
                mismatched: stats.mismatchedPaths,
                notCompared: stats.notComparedPaths,
                matching: quick ? nil : stats.matchingPaths,
                sameSizeNotVerified: quick ? stats.matchingPaths : nil,
                hiddenOnlyInLeft: stats.hiddenOnlyInLeftPaths.isEmpty ? nil : stats.hiddenOnlyInLeftPaths,
                hiddenOnlyInRight: stats.hiddenOnlyInRightPaths.isEmpty ? nil : stats.hiddenOnlyInRightPaths,
                hiddenDiffer: stats.hiddenDifferPaths.isEmpty ? nil : stats.hiddenDifferPaths,
                notReadable: stats.unreadablePaths.isEmpty ? nil : stats.unreadablePaths
            ))
        }
    }

    /// A check against saved checksums. An unknown `checkedAt` is left out,
    /// never replaced with the time of the export.
    init(saved result: SavedChecksumCheck.Result, checkedAt: Date?, asCSV: Bool) throws {
        if asCSV {
            // Check read a moved file and found the content of a missing one,
            // so its row gives both paths. The old path still counts as missing.
            let oldPaths = Dictionary(result.possibleMoves.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            var rows = [["category", "path", "old-path"]]
            // A record with gaps cannot vouch for the whole folder.
            rows += result.records.filter(\.incompleteReport).map { ["record-incomplete", $0.url.lastPathComponent, ""] }
            rows += result.unreadRecords.map { ["record-not-read", $0.lastPathComponent, ""] }
            rows += result.changedPaths.map { ["changed", $0, ""] }
            rows += result.missingPaths.map { ["missing", $0, ""] }
            rows += result.unreadablePaths.map { ["not-readable", $0, ""] }
            rows += result.newPaths.compactMap { path in oldPaths[path].map { ["possible-move", path, $0] } }
            rows += result.newPaths.filter { oldPaths[$0] == nil }.map { ["new-not-checked", $0, ""] }
            rows += result.matchingPaths.map { ["matches", $0, ""] }
            data = Data(rows.map(EvidenceWriter.csvRow).joined(separator: "").utf8)
        } else {
            struct Report: Encodable {
                let folder: String
                let checkedAt: Date?
                let intact: Bool
                let recordIncomplete: Bool
                let algorithms: [String]
                let recordsUsed: [String]
                let matching: [String]
                let changed: [String]
                let missing: [String]
                let new: [String]
                let possibleMoves: [String: String]
                /// Left out when there are none.
                let recordsNotRead: [String]?
                let notReadable: [String]?
            }
            data = try Self.json(Report(
                folder: result.root.lastPathComponent,
                checkedAt: checkedAt,
                intact: result.isIntact,
                recordIncomplete: result.hasIncompleteReport,
                algorithms: result.recordedAlgorithms.map(\.rawValue),
                recordsUsed: result.records.map(\.url.lastPathComponent),
                matching: result.matchingPaths,
                changed: result.changedPaths,
                missing: result.missingPaths,
                new: result.newPaths,
                possibleMoves: result.possibleMoves,
                recordsNotRead: result.unreadRecords.isEmpty ? nil : result.unreadRecords.map(\.lastPathComponent),
                notReadable: result.unreadablePaths.isEmpty ? nil : result.unreadablePaths
            ))
        }
    }

    private static func csv(_ groups: [(category: String, paths: [String])]) -> Data {
        var text = EvidenceWriter.csvRow(["category", "path"])
        for group in groups {
            for path in group.paths { text += EvidenceWriter.csvRow([group.category, path]) }
        }
        return Data(text.utf8)
    }

    private static func json(_ report: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }
}

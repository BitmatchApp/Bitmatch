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
    @State private var exportDocument: CompareReportDocument?
    @State private var showExport = false
    @State private var exportType = UTType.json
    @State private var errorMessage: String?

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
                Text("Keep the originals until you’ve checked the differences.")
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !stats.isClean {
                Menu("Export differences", systemImage: "square.and.arrow.up") {
                    Button("JSON report") { export(asCSV: false) }
                    Button("CSV paths") { export(asCSV: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                Text("Exports include file paths. Diagnostics omit them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(WorkflowPanel())
        .fileExporter(
            isPresented: $showExport,
            document: exportDocument,
            contentType: exportType,
            defaultFilename: "BitMatch-compare"
        ) { result in
            if case .failure(let error) = result { errorMessage = error.localizedDescription }
        }
    }

    private func export(asCSV: Bool) {
        do {
            exportDocument = try CompareReportDocument(
                stats: stats,
                leftName: leftName,
                rightName: rightName,
                verificationMode: verificationMode,
                asCSV: asCSV
            )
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
    var canExport = true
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
                            Text(canExport
                                ? "Showing the first \(Self.maxListedPaths) paths. Export includes every path."
                                : "Showing the first \(Self.maxListedPaths) of \(paths.count) paths.")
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
        if asCSV {
            func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            let header = "category,path\n"
            var rows: [String] = []
            rows += stats.onlyInLeftPaths.map { ["only-in-source", $0].map(quote).joined(separator: ",") }
            rows += stats.onlyInRightPaths.map { ["only-in-destination", $0].map(quote).joined(separator: ",") }
            let mismatchCategory = verificationMode == .quick ? "size-differs" : "content-differs"
            rows += stats.mismatchedPaths.map { [mismatchCategory, $0].map(quote).joined(separator: ",") }
            rows += stats.notComparedPaths.map { ["not-compared", $0].map(quote).joined(separator: ",") }
            data = Data((header + rows.joined(separator: "\n") + "\n").utf8)
        } else {
            struct Report: Encodable {
                let left: String
                let right: String
                let verificationMode: String
                let exportedAt: Date
                let clean: Bool
                let commonCount: Int
                let onlyInSourceCount: Int
                let onlyInDestinationCount: Int
                let mismatchedCount: Int
                let onlyInSource: [String]
                let onlyInDestination: [String]
                let mismatched: [String]
                let notCompared: [String]
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            data = try encoder.encode(Report(
                left: leftName,
                right: rightName,
                verificationMode: verificationMode.rawValue,
                exportedAt: exportedAt,
                clean: stats.isClean,
                commonCount: stats.commonCount,
                onlyInSourceCount: stats.onlyInLeftCount,
                onlyInDestinationCount: stats.onlyInRightCount,
                mismatchedCount: stats.mismatchedCount,
                onlyInSource: stats.onlyInLeftPaths,
                onlyInDestination: stats.onlyInRightPaths,
                mismatched: stats.mismatchedPaths,
                notCompared: stats.notComparedPaths
            ))
        }
    }
}

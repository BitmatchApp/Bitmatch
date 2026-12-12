import BitMatchEngine
import SwiftUI
import UniformTypeIdentifiers

struct RemoteHistoryView: View {
    @ObservedObject var remote: RemoteCoordinatorView
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [RemoteQueueRow] = []
    @State private var historySnapshot: RemoteSnapshot?
    @State private var hasMore = true
    @State private var loading = false
    @State private var showQueueChange = false
    @State private var status = ""
    @State private var document: TransferHistoryDocument?
    @State private var type: UTType = .json
    @State private var filename = ""
    @State private var exporting = false

    var body: some View {
        NavigationStack {
            List {
                if rows.isEmpty && !loading && !hasMore { Text("No transfers in the Mac’s history.") }
                ForEach(rows, id: \.recordID) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.title).bold()
                        Text(row.stateLabel)
                        Text(row.summary).font(.caption)
                        if row.canRetry == true, let snapshot = historySnapshot {
                            Button("Retry transfer") { Task { await retry(row, from: snapshot) } }
                                .buttonStyle(.borderless)
                        }
                        if row.canExport == true, let snapshot = historySnapshot {
                            Menu("Export report") {
                                ForEach(["pdf", "csv", "json"], id: \.self) { format in
                                    Button(format.uppercased()) { Task { await export(row, format: format, from: snapshot) } }
                                }
                            }
                        }
                    }
                }
                if !status.isEmpty { Text(status) }
                if hasMore { Button(rows.isEmpty ? "Load history" : "Load more") { Task { await page() } } }
            }
            .disabled(loading || remote.connection != .live)
            .navigationTitle("Mac transfer history")
            .toolbar { Button("Done") { dismiss() } }
            .task { await page() }
            .refreshable { await reload() }
            .onChange(of: remote.snapshot?.outcome?.recordID) { _, _ in Task { await reload() } }
            .onChange(of: remote.connection) { _, state in if state != .live { dismiss() } }
            .onChange(of: remote.snapshot?.session) { _, _ in dismiss() }
            .onChange(of: remote.snapshot?.host) { _, _ in dismiss() }
            .alert("The queue changed on the Mac", isPresented: $showQueueChange) {
                Button("Reload history") { Task { await reload() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Review the updated history before trying again.")
            }
            .fileExporter(isPresented: $exporting, document: document, contentType: type, defaultFilename: filename) { result in
                if case .failure(let error) = result { status = error.localizedDescription }
                document = nil
            }
        }
    }

    private func reload() async {
        guard !loading else { return }
        rows = []
        historySnapshot = nil
        hasMore = true
        await page()
    }

    private func page() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        guard let snapshot = historySnapshot ?? remote.snapshot,
              let data = read(await remote.history(after: rows.last?.recordID.uuidString, from: snapshot)) else { return }
        do {
            let next = try JSONDecoder().decode([RemoteQueueRow].self, from: data)
            historySnapshot = snapshot
            rows += next
            hasMore = next.count == 25
        } catch { status = error.localizedDescription }
    }

    private func retry(_ row: RemoteQueueRow, from snapshot: RemoteSnapshot) async {
        guard !loading else { return }
        loading = true
        let outcome = await remote.retryTransferPrepared(row.recordID, from: snapshot)
        loading = false
        if case .done = outcome { await reload() }
        else { _ = read(outcome) }
    }

    private func export(_ row: RemoteQueueRow, format: String, from snapshot: RemoteSnapshot) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        guard let data = read(await remote.export(row.recordID, format: format, from: snapshot)),
              remote.connection == .live else { return }
        document = TransferHistoryDocument(data: data)
        type = format == "pdf" ? .pdf : format == "csv" ? .commaSeparatedText : .json
        filename = "BitMatch-" + row.recordID.uuidString + "." + format
        exporting = true
    }

    private func read(_ outcome: RemoteCommandOutcome) -> Data? {
        switch outcome {
        case .done(let result): status = ""; return result.payload
        case .rejected(.hostRefused(let reason)), .unknown(let reason): status = reason
        case .rejected(.staleRevision): showQueueChange = true
        default: status = "The Mac could not complete this request."
        }
        return nil
    }
}

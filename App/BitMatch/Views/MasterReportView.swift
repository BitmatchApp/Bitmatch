// Views/MasterReportView.swift - Mac adapter over the shared MasterReportScreen
import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The Mac's part of the Master Report: an open panel to choose the drive,
/// a save panel for the PDF (with its JSON beside it), and Show in Finder.
/// Everything else is the screen iPad and iPhone use.
struct MasterReportView: View {
    @ObservedObject var coordinator: SharedAppCoordinator

    var body: some View {
        MasterReportScreen(
            reportSettings: $coordinator.reportSettings,
            platform: Self.platform(journal: coordinator.transferJournal),
            showsInlineAction: false
        )
    }

    static func platform(journal: LocalTransferJournal) -> MasterReportPlatform {
        MasterReportPlatform(
            chooseLocationTitle: MasterReportPresentation.locationTitle,
            locationHint: "Choose the backup drive, or a folder on it, that holds the day's BitMatch reports.",
            scanningHint: nil,
            deliverVerb: "Save",
            chooseLocation: { await MasterReportView.chooseFolder() },
            deliver: { result, suggestedName in
                try await MasterReportView.save(result, suggestedName: suggestedName)
            },
            reveal: { url in NSWorkspace.shared.activateFileViewerSelecting([url]) },
            hasChanged: { journal.laterCheckFailed($0) },
            historyChanges: journal.objectWillChange
        )
    }

    @MainActor
    private static func chooseFolder() async -> URL? {
        await ModalRunner.run {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Scan"
            panel.message = "Choose the backup drive or folder that holds the day's BitMatch reports"
            panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
            return panel.runModal() == .OK ? panel.url : nil
        }
    }

    /// Writes the PDF and its sibling JSON. Throws on any failure, so the
    /// screen shows success only after both files are written.
    @MainActor
    private static func save(_ result: MasterReportResult, suggestedName: String) async throws -> MasterReportDelivery? {
        let chosen: URL? = await ModalRunner.run {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            panel.allowedContentTypes = [.pdf]
            panel.message = "A JSON copy of the report is saved beside the PDF."
            return panel.runModal() == .OK ? panel.url : nil
        }
        guard let url = chosen else { return nil }
        try write(pdf: result.pdfData, json: result.jsonData, to: url)
        return .saved(url)
    }

    static func write(pdf: Data, json: Data, to url: URL) throws {
        let jsonURL = url.deletingPathExtension().appendingPathExtension("json")
        // The panel asked about replacing this PDF, and its JSON goes with it.
        // Any other JSON of that name belongs to something else.
        if FileManager.default.fileExists(atPath: url.path), isMasterReport(jsonURL) {
            try pdf.write(to: url, options: .atomic)
            try json.write(to: jsonURL, options: .atomic)
            return
        }
        do {
            try json.write(to: jsonURL, options: .withoutOverwriting)
        } catch CocoaError.fileWriteFileExists {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey:
                "\(jsonURL.lastPathComponent) is already in that folder, and BitMatch won't replace it. Save the report under another name."])
        }
        do {
            try pdf.write(to: url, options: .atomic)
        } catch {
            if (try? Data(contentsOf: jsonURL)) == json { try? FileManager.default.removeItem(at: jsonURL) }
            throw error
        }
    }

    private static func isMasterReport(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return ["cameras", "generatedAt", "totalTransfers", "verificationRate"].allSatisfy { report[$0] != nil }
    }
}

import Foundation
import Testing
@testable import BitMatchEngine

/// A link or pipe that appears beside unchanged clips. BitMatch never copies
/// one, and comparing regular files cannot see it, so each guard needs its own
/// check: the scan at the end of a run, and the later live check of the card.
struct LateUnsupportedEntryTests {
    enum Entry: CaseIterable, Sendable {
        case link, pipe

        func add(to card: URL) throws {
            let path = card.appendingPathComponent("extra").path
            switch self {
            case .link: try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "clip.mov")
            case .pipe: try #require(mkfifo(path, 0o600) == 0)
            }
        }
    }

    private func folders() throws -> (root: URL, card: URL, backups: [URL]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-late-entry-\(UUID().uuidString)", isDirectory: true)
        let card = root.appendingPathComponent("CARD", isDirectory: true)
        let backups = ["BACKUP_A", "BACKUP_B"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in [card] + backups {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("camera data".utf8).write(to: card.appendingPathComponent("clip.mov"))
        return (root, card, backups)
    }

    private func copy(_ card: URL, to backups: [URL], hooks: DestinationWriter.FanOutHooks? = nil) async throws -> FileOperation {
        try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
            .performFileOperation(
                sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
    }

    @Test(arguments: Entry.allCases)
    func anEntryAddedDuringTheCopyFailsEveryRow(_ entry: Entry) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            // The card's only clip is opened once, after the first scan.
            let hooks = DestinationWriter.FanOutHooks(beforeSourceOpen: { _ in try entry.add(to: card) })
            let operation = try await copy(card, to: backups, hooks: hooks)
            try #require(try CardSource.enumerateSource(base: card).unsupported.count == 1)
            #expect(operation.results.count == 2)
            #expect(operation.results.allSatisfy {
                !$0.success && $0.failureReason == ResultFailureReason.sourceUnstable.rawValue
            })
            #expect(operation.liveEvidence == nil)
        }
    }

    @Test(arguments: Entry.allCases)
    func anEntryAddedAfterTheCopyWithdrawsTheLiveCheck(_ entry: Entry) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            let operation = try await copy(card, to: backups)
            let evidence = try #require(operation.liveEvidence)
            let source = try LocalTransferResource(url: card)
            let destinations = try backups.map { try LocalTransferResource(url: $0) }
            // Unchanged first, so only the new entry can explain the refusal.
            try #require(try evidence.unchanged(source: source, destinations: destinations, checkCancellation: {}))
            try entry.add(to: card)
            #expect(try !evidence.unchanged(source: source, destinations: destinations, checkCancellation: {}))
        }
    }
}

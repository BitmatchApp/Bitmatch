import BitMatchEngine
import Foundation

/// A consumer of the public engine API. It accepts no paths or external media.
@main
struct EngineClient {
    enum ExampleError: Error {
        case missingNotices, incompleteTransfer, unexpectedOutput, missedConflict
    }

    static func main() async throws {
        guard EngineLicenseNotices.bitMatch != nil, EngineLicenseNotices.xxHash != nil else {
            throw ExampleError.missingNotices
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("EngineClient-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let source = root.appendingPathComponent("Card", isDirectory: true)
        let backups = ["Shuttle A", "Shuttle B"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in [source] + backups {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let clip = source.appendingPathComponent("A001.bin")
        let original = Data("take one".utf8)
        try original.write(to: clip, options: .withoutOverwriting)

        // LocalFileAccess assumes the host already has access to all three folders.
        let pipeline = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
        func transfer() async throws -> FileOperation {
            try await pipeline.performFileOperation(
                sourceURL: source,
                destinationURLs: backups,
                verificationMode: .standard,
                settings: CameraLabelSettings(),
                progressCallback: { _ in },
                onFileResult: nil
            )
        }

        // Even when the async call returns normally, individual files can fail.
        var outputs: Set<String> = []
        for repeatRun in [false, true] {
            let operation = try await transfer()
            guard completed(operation), operation.results.count == backups.count,
                  operation.results.allSatisfy({ $0.outcome == .verified && $0.wasReused == repeatRun }),
                  try Data(contentsOf: clip) == original
            else { throw ExampleError.incompleteTransfer }

            for backup in backups {
                let prefix = backup.path + "/"
                guard let row = operation.results.first(where: {
                    $0.destinationURL.resolvingSymlinksInPath().path.hasPrefix(prefix)
                }), try Data(contentsOf: row.destinationURL) == original
                else { throw ExampleError.unexpectedOutput }
                outputs.insert(row.destinationURL.path)
            }
            guard outputs.count == backups.count else { throw ExampleError.unexpectedOutput }
        }

        // A different synthetic take has the same name and length. Neither
        // existing backup may be overwritten or accepted as the new take.
        let changed = Data("take two".utf8)
        try changed.write(to: clip, options: .atomic)
        let conflict = try await transfer()
        guard !completed(conflict), conflict.results.count == backups.count,
              Set(conflict.results.map { $0.destinationURL.path }) == outputs,
              conflict.results.allSatisfy({
                  !$0.wasReused && $0.outcome == .failed &&
                  $0.failureReason == ResultFailureReason.existingDestinationContentDiffers.rawValue
              }),
              try Data(contentsOf: clip) == changed
        else { throw ExampleError.missedConflict }
        for row in conflict.results {
            guard try Data(contentsOf: row.destinationURL) == original else {
                throw ExampleError.missedConflict
            }
        }
        print("Two copies verified, both rechecked on retry, both preserved on conflict.")
    }

    /// The sample requests no reports, handoff files or project persistence.
    /// This evaluates one run. It never grants permission to erase a card.
    static func completed(_ operation: FileOperation) -> Bool {
        TransferCompletion.verdict(
            rows: TransferCompletion.rows(from: operation),
            sourceFiles: operation.sourceManifest,
            destinations: operation.destinationURLs,
            source: operation.sourceURL,
            settings: operation.settings,
            mode: operation.verificationMode,
            generateASCMHL: false,
            handoffIssues: [],
            reportIssue: nil,
            project: .init(didPersist: true, locallySafe: nil),
            skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths
        ).success
    }
}

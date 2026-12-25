import Foundation
import Testing
@testable import BitMatchEngine

/// A folder that cannot be made on one backup is not a file. A row for it
/// broke the saved plan, which threw away the backup that was fine.
struct BlockedFolderTests {
    /// Plant: report the folder through `onError` in `createDirectoryTreeSafely`.
    @Test func aBlockedFolderFailsOnlyItsFilesOnThatBackup() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try DisposableTransferFixture(seed: 37, fileCount: 2, bytesPerFile: 64)
            defer { fixture.cleanup() }
            let settings = CameraLabelSettings()
            let blocked = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[0], settings: settings)
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
            // A file sits where the card's DCIM folder has to go.
            try Data("in the way".utf8).write(to: blocked.appendingPathComponent("DCIM"))

            let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                .performFileOperation(
                    sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                    settings: settings, estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)

            #expect(operation.results.count == fixture.manifest.count * 2)
            let blockedPath = PathContainment.comparablePath(blocked.path)
            let onBlocked = operation.results.filter {
                PathContainment.isWithin(PathContainment.comparablePath($0.destinationURL.path), root: blockedPath)
            }
            #expect(onBlocked.count == fixture.manifest.count)
            #expect(onBlocked.filter { !$0.success }.count == 2)
            let onOther = operation.results.count - onBlocked.count
            #expect(onOther == fixture.manifest.count)
            #expect(operation.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == onOther + 1)
        }
    }

    /// No file sits below an empty folder, so no row would fail by itself.
    /// Plant: remove the `missingEmptyFolders` loop from the pipeline.
    @Test func aBlockedEmptyFolderFailsThatBackupOnly() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try DisposableTransferFixture(seed: 38, fileCount: 2, bytesPerFile: 64)
            defer { fixture.cleanup() }
            let settings = CameraLabelSettings()
            let blocked = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[0], settings: settings)
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
            let inTheWay = blocked.appendingPathComponent("EMPTY_SIDECARS")
            try Data("in the way".utf8).write(to: inTheWay)

            let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                .performFileOperation(
                    sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                    settings: settings, estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)

            // No extra row, so the saved plan still fits.
            #expect(operation.results.count == fixture.manifest.count * 2)
            let failed = operation.results.filter { !$0.success }
            #expect(failed.count == fixture.manifest.count)
            #expect(failed.allSatisfy {
                $0.destinationURL.path.contains("/DEST_A/")
                    && $0.failureReason == ResultFailureReason.destinationCheckFailed.rawValue
                    && $0.error?.localizedDescription.contains("EMPTY_SIDECARS") == true
            })
            #expect(operation.liveEvidence == nil)
            #expect(try Data(contentsOf: inTheWay) == Data("in the way".utf8))
        }
    }
}

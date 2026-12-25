import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

/// On a backup that links finished files, the last name needs one more full
/// flush before the run may count as verified.
struct FinalNameFlushTests {
    private func copy(_ fixture: DisposableTransferFixture, hooks: DestinationWriter.FanOutHooks) async throws -> FileOperation {
        try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
            .performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
    }

    /// Plant: remove the `flushPublishedNames` loop from the pipeline.
    @Test func eachLinkingBackupIsFlushedOnceAfterItsLastFile() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try DisposableTransferFixture(seed: 13, fileCount: 2, bytesPerFile: 64)
            defer { fixture.cleanup() }
            let published = Mutex<[Int: Int]>([:])
            let publishedAtFlush = Mutex<[[Int]]>([])
            var hooks = DestinationWriter.FanOutHooks(
                // The second backup publishes directly and flushes its own status file.
                forceDirectFinalPublication: { $0 == 1 },
                afterPublish: { index, _ in published.withLock { $0[index, default: 0] += 1 } })
            hooks.beforeFinalNameFlush = { index in
                let count = published.withLock { $0[index] ?? 0 }
                publishedAtFlush.withLock { $0.append([index, count]) }
            }
            let operation = try await copy(fixture, hooks: hooks)
            #expect(operation.results.allSatisfy { $0.success })
            let flushes = publishedAtFlush.withLock { $0 }
            #expect(flushes == [[0, fixture.manifest.count]])
        }
    }

    @Test func aFailedFlushFailsThatBackupOnly() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try DisposableTransferFixture(seed: 14, fileCount: 2, bytesPerFile: 64)
            defer { fixture.cleanup() }
            var hooks = DestinationWriter.FanOutHooks()
            hooks.beforeFinalNameFlush = { index in
                if index == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            }
            let operation = try await copy(fixture, hooks: hooks)
            let failed = operation.results.filter { !$0.success }
            #expect(failed.count == fixture.manifest.count)
            #expect(failed.allSatisfy {
                $0.destinationURL.path.contains("/DEST_B/")
                    && $0.failureReason == ResultFailureReason.destinationCheckFailed.rawValue
                    && $0.recordedChecksumBeforeFailure != nil
            })
            #expect(operation.liveEvidence == nil)
        }
    }
}

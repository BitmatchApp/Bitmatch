#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

@MainActor
struct ReturningCardLineTests {
    /// Plant: in `SetupPresentation.make(coordinator:)`, always pass
    /// `alreadyBackedUpLine`. Second half: drop the record comparison in
    /// `returningCardLine`.
    @Test func theSameEarlierTransferIsMentionedOnce() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let fingerprint = SourceFingerprint.make(try CardSource.enumerateRegularFiles(base: folders.source))
        func enqueue() throws -> UUID {
            try journal.enqueue(sourceURL: folders.source, destinationURLs: [folders.primary],
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        }
        let id = try enqueue()
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        try journal.finish(id: id, results: [ResultRow(
            path: folders.source.appendingPathComponent("A.ARW").path,
            status: ResultOutcome.verified.statusText, size: 4, checksum: "verified",
            destination: folders.primary.lastPathComponent,
            destinationPath: folders.primary.appendingPathComponent("A.ARW").path
        )], summary: "Verified", hadIssues: false, sourceFingerprint: fingerprint)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults
        )
        defer { coordinator.returningCardCheck.stop() }
        coordinator.sourceURL = folders.source
        try #require(await waitUntil(timeout: .seconds(15)) {
            coordinator.coveragePrompt != nil && coordinator.alreadyBackedUpLine != nil
        })

        let line = try #require(coordinator.alreadyBackedUpLine)
        #expect(SetupPresentation.returningCardLine(coordinator: coordinator) == line)
        #expect(SetupPresentation.make(coordinator: coordinator).informationalLines.isEmpty)

        // A later, cancelled transfer of the same card is what the panel
        // now describes, so the verified one keeps its own line.
        let later = try enqueue()
        try journal.markRunning(id: later)
        try journal.cancel(id: later)
        try #require(await waitUntil(timeout: .seconds(15)) {
            if case .previous(let selection) = coordinator.coveragePrompt { return selection.record.id == later }
            return false
        })
        #expect(SetupPresentation.returningCardLine(coordinator: coordinator) == nil)
        #expect(SetupPresentation.make(coordinator: coordinator).informationalLines == [line])
    }
}
#endif

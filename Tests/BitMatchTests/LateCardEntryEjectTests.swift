import BitMatchEngine
import Darwin
import Foundation
import Testing
@testable import BitMatch

/// A verified card that gains a link or pipe afterwards holds something no
/// backup has. The clips still match, so the tap on Eject must look again.
@MainActor
@Suite(.serialized)
struct LateCardEntryEjectTests {
    enum Entry: CaseIterable, Sendable { case none, link, pipe }

    @Test(arguments: Entry.allCases)
    func ejectIsRefusedOnceTheCardHoldsALinkOrPipe(_ entry: Entry) async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let app = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations:
                TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(),
            sourceEjectability: { _ in true })
        let card = try f.physicalCardRoot()
        app.sourceURL = card
        app.destinationURLs = [f.primary]
        app.verificationMode = .standard
        app.generateASCMHL = false
        app.reportSettings.makeReport = false
        try #require(await waitUntil(timeout: .seconds(25)) {
            app.transferReadiness.isReady && !app.isAnalysingSource
        })
        await app.startOperation()
        let verified = try #require(journal.records.first)
        try #require(verified.state == .completed)
        try #require(await waitUntil(timeout: .seconds(10)) { journal.hasLiveCheck(verified.id) })

        let extra = card.appendingPathComponent("extra").path
        switch entry {
        case .none: break
        case .link: try FileManager.default.createSymbolicLink(atPath: extra, withDestinationPath: "A.ARW")
        case .pipe: try #require(mkfifo(extra, 0o600) == 0)
        }
        let result = await app.ejectQueueSource(verified.id, using: { _ in "mock ejector reached" })
        #expect((result == "mock ejector reached") == (entry == .none))
    }
}

import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// Real verified transfers in disposable folders. No physical media or vendor IPC.
@MainActor
@Suite(.serialized)
struct CartVerdictProbeTests {
    enum Scenario: String, CaseIterable, Sendable {
        case unchanged, additionalFile, sameSizeSourceChange, sameSizeBackupChange
        case changedBeforeTap, unchangedBeforeTap, restoreQueue, failedThenVerified, idleChange, idleBackupChange, mountRemoved
    }

    @Test func aFileAddedDuringReportSettlementPreventsSuccess() async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        let root = try f.physicalCardRoot()
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let added = root.appendingPathComponent("B.ARW")
        let app = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations:
                TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeFinalReportSettlement: { try Data("unverified".utf8).write(to: added) })
        app.sourceURL = root
        app.destinationURLs = [f.primary]
        app.verificationMode = .standard
        app.generateASCMHL = false
        app.reportSettings.makeReport = true
        try #require(await waitUntil(timeout: .seconds(25)) {
            app.transferReadiness.isReady && !app.isAnalysingSource
        })
        await app.startOperation()
        try #require(try Data(contentsOf: added) == Data("unverified".utf8))
        let record = try #require(journal.records.first)
        #expect(record.state != .completed)
        #expect(!journal.hasLiveCheck(record.id))
        #expect(app.queuePresentation.rows.first?.safetyState != .safeToErase)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: journal.records) != .safeToErase)
    }

    /// Plant: in `RemoteSnapshotBuilder`, require a chosen source for every claim.
    @Test(arguments: Scenario.allCases, [true, false])
    func liveClaimMustMatchCurrentEvidence(_ scenario: Scenario, choosingTheCardAgain: Bool) async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let app = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations:
                TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(),
            sourceEjectability: { _ in true })
        let root = try f.physicalCardRoot()
        let host = RemoteHostState()
        let media = MediaIncarnation(volumeIdentity: try #require(LocalTransferResource(url: root).volumeID),
                                     mountGeneration: 1)
        host.registerCard(RemoteCardSummary(id: "test", name: "card", capacityBytes: nil,
            detectedCamera: nil, hasAccess: true, media: media), url: root, registeredAt: Date())
        let remote = RemoteSnapshotBuilder(surface: app, host: host, hostName: "cart", session: SessionID())
        func claim() -> RemoteSafetyClaim? { remote.snapshot(now: Date()).safetyClaim }
        app.sourceURL = root
        app.destinationURLs = [f.primary]
        app.verificationMode = .standard
        app.generateASCMHL = false
        app.reportSettings.makeReport = false
        try #require(await waitUntil(timeout: .seconds(25)) {
            app.transferReadiness.isReady && !app.isAnalysingSource
        })
        await app.startOperation()
        // A one-time copy clears the source picker. The card's verdict must
        // not wait for someone to select the same still-mounted card again.
        try #require(app.sourceURL == nil)
        if choosingTheCardAgain { app.sourceURL = root }
        let verified = try #require(journal.records.first)
        try #require(verified.state == .completed)
        try #require(await waitUntil(timeout: .seconds(10)) { claim()?.isSafeToErase == true })
        let original = try #require(verified.results.first?.destinationPath)
        try #require(try Data(contentsOf: URL(fileURLWithPath: original)) == Data("card".utf8))
        let secondFile = root.appendingPathComponent("B.ARW")
        if scenario == .idleChange || scenario == .idleBackupChange {
            if scenario == .idleChange {
                try Data("new".utf8).write(to: secondFile)
            } else {
                let backupPath = try f.physicalDirectory(URL(fileURLWithPath: original))
                let primaryPath = try f.physicalDirectory(f.primary)
                try #require(backupPath.hasPrefix(primaryPath + "/"))
                try Data("diff".utf8).write(to: URL(fileURLWithPath: backupPath))
            }
            try #require(await waitUntil(timeout: .seconds(8)) { journal.liveChecks[verified.id] == nil })
            #expect(claim()?.isSafeToErase != true)
            return
        }
        if scenario == .mountRemoved {
            app.markQueueSourceRemoved(volumeID: media.volumeIdentity)
            app.refreshSourceAvailability()
            #expect(!app.hasLiveCardCheck(verified.id))
            #expect(claim()?.isSafeToErase != true)
            return
        }
        if scenario == .restoreQueue {
            // Simulate a cold launch from the saved bytes. The live instance
            // still owns its own writer lock, so use a separate journal path.
            let saved = f.root.appendingPathComponent("restart/history.json")
            try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: f.journalURL, to: saved)
            let restored = LocalTransferJournal(fileURL: saved)
            try #require(restored.records.contains { $0.id == verified.id && $0.state == .completed })
            #expect(!restored.hasLiveCheck(verified.id))
            return
        }
        if scenario == .changedBeforeTap || scenario == .unchangedBeforeTap {
            // No selection change or background refresh between the mutation and the tap.
            if scenario == .changedBeforeTap {
                try Data("new".utf8).write(to: secondFile)
            }
            let result = await app.ejectQueueSource(verified.id, using: { _ in "mock ejector reached" })
            #expect((result == "mock ejector reached") == (scenario == .unchangedBeforeTap))
            return
        }
        if scenario == .sameSizeSourceChange || scenario == .sameSizeBackupChange {
            // Only touch the files created in this test's own temporary directories.
            let sourceFile = root.appendingPathComponent("A.ARW")
            let backupPath = try f.physicalDirectory(URL(fileURLWithPath: original))
            let backupFile = URL(fileURLWithPath: backupPath)
            let primaryPath = try f.physicalDirectory(f.primary)
            try #require(backupPath.hasPrefix(primaryPath + "/"))
            let changed = scenario == .sameSizeSourceChange ? sourceFile : backupFile
            let modified = try #require(changed.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            try Data("diff".utf8).write(to: changed)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: changed.path)
            if choosingTheCardAgain {
                app.sourceURL = nil
                app.sourceURL = root
                try #require(await waitUntil(timeout: .seconds(25)) {
                    app.sourceFolderInfo?.fileCount == 1 && !app.isAnalysingSource
                })
            } else {
                try #require(await waitUntil(timeout: .seconds(8)) { journal.liveChecks[verified.id] == nil })
            }
            let sourceBytes = try Data(contentsOf: sourceFile)
            let backupBytes = try Data(contentsOf: backupFile)
            try #require(sourceBytes.count == backupBytes.count && sourceBytes != backupBytes)
            try #require(await waitUntil { journal.pendingChecks.isEmpty })
            #expect(claim()?.isSafeToErase != true, "The only backup and the selected source differ")
            let result = await app.ejectQueueSource(verified.id, using: { _ in "mock ejector reached" })
            #expect(result != "mock ejector reached")
            return
        }
        let addClip = scenario == .additionalFile
        if addClip {
            // Simulate another program adding material to the same mounted scratch folder.
            try Data("not backed up".utf8).write(to: secondFile)
            try #require(!FileManager.default.fileExists(atPath:
                URL(fileURLWithPath: original).deletingLastPathComponent().appendingPathComponent("B.ARW").path))
            if choosingTheCardAgain {
                app.sourceURL = nil
                app.sourceURL = root
                try #require(await waitUntil(timeout: .seconds(25)) {
                    app.sourceFolderInfo?.fileCount == 2 && !app.isAnalysingSource
                })
            } else {
                try #require(await waitUntil(timeout: .seconds(8)) { journal.liveChecks[verified.id] == nil })
            }
            try #require(await waitUntil { journal.pendingChecks.isEmpty })
            #expect(claim()?.isSafeToErase != true, "A new clip has no backup")
        }
        let second = try app.enqueue(source: root, destinations: [f.secondary], verificationMode: .standard)
        try #require(claim() == nil)
        try journal.markRunning(id: second)
        try journal.interrupt(id: second, summary: "Simulated read failure", reason: .sourceReadFailed)
        try #require(claim()?.isSafeToErase != true)
        let blocked = await app.ejectQueueSource(verified.id, using: { _ in "mock ejector reached" })
        #expect(blocked != "mock ejector reached", "A later source error should stop an old row from ejecting")
        try app.removeFinishedQueueRow(second)
        try #require(journal.records.contains { $0.id == second && $0.state == .interrupted })
        #expect(claim()?.isSafeToErase != true, "Hiding an interrupted attempt must not revive an older verdict")
        let old = try #require(app.queuePresentation.rows.first { $0.id == verified.id })
        #expect(old.safetyState != .safeToErase && old.action != .eject)
        #expect(old.outcome?.safetyState != .safeToErase)
        #expect(TransferLibraryPresentation.safetyState(for: verified, in: journal.records) == .safeToErase)
        if scenario == .failedThenVerified {
            app.sourceURL = root
            app.destinationURLs = [f.secondary]
            try #require(await waitUntil(timeout: .seconds(20)) {
                app.transferReadiness.isReady && !app.isAnalysingSource
            })
            // The card was added again, not retried. Its read failure still counts.
            await app.startOperation()
            app.sourceURL = root
            let again = try #require(journal.records.first)
            try #require(again.id != verified.id && again.id != second && again.state == .completed)
            #expect(TransferLibraryPresentation.safetyStateIgnoringLineage(for: again) == .safeToErase)
            #expect(TransferLibraryPresentation.safetyState(for: again, in: journal.records) == .needsAttention)
            #expect(claim()?.isSafeToErase != true)
            #expect(!journal.hasLiveCheck(verified.id))
        }
        if addClip { #expect(try Data(contentsOf: secondFile) == Data("not backed up".utf8)) }
        #expect(try Data(contentsOf: root.appendingPathComponent("A.ARW")) == Data("card".utf8))
    }
}

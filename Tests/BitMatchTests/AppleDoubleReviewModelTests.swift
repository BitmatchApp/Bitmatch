import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch

@MainActor
struct AppleDoubleReviewModelTests {
    /// A `._.DS_Store` is skipped together with its `.DS_Store`, so Setup and
    /// Settings must not say that it was left out and costs the verdict.
    /// Plant: count every companion, or keep the first answer when the switch changes.
    @Test func aFinderFilesCompanionIsNotCountedWhileFinderFilesAreSkipped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("clip".utf8).write(to: root.appendingPathComponent("A001.mov"))
        try CopyVerifyExecutorIntegrityTests.finderViewFile().write(to: root.appendingPathComponent(".DS_Store"))
        try Self.companion.write(to: root.appendingPathComponent("._.DS_Store"))
        let suite = "BitMatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppleDoubleReviewModel(defaults: defaults)
        model.refresh(source: root)
        for _ in 0..<500 where model.isReviewing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.paths == [])
        #expect(!model.leavesOutFilesOfChosenCard)
        #expect(model.summaryLine == nil)
        model.skipsFinderFiles = false
        #expect(model.paths == ["._.DS_Store"])
        #expect(model.leavesOutFilesOfChosenCard)
    }

    /// Plant: let the model keep its own idea of the setting.
    @Test func theModelFollowsTheFinderFileSetting() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        folders.defaults.set(false, forKey: GeneralSettings.skipFinderViewFilesKey)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        #expect(!coordinator.appleDoubleSelection.skipsFinderFiles)
        coordinator.generalSettings.skipFinderViewFiles = true
        #expect(coordinator.appleDoubleSelection.skipsFinderFiles)
    }

    private static let companion: Data = {
        var bytes = [UInt8](repeating: 0, count: 70)
        bytes.replaceSubrange(0..<8, with: [0, 5, 0x16, 7, 0, 2, 0, 0])
        bytes[25] = 1
        bytes.replaceSubrange(26..<38, with: [0, 0, 0, 9, 0, 0, 0, 38, 0, 0, 0, 32])
        return Data(bytes)
    }()
}

#if os(macOS)
import Foundation
import Testing
@testable import BitMatchEngine

/// A retry asks only for the space its missing files need. The large files
/// are sparse and never read: the run stops at the first step after the
/// space check.
struct RetrySpaceCheckTests {
    private static let clip = "DCIM/A001.bin"
    /// 1 PiB, more than any test machine has free.
    private static let clipBytes: UInt64 = 1 << 50

    private struct Fixture {
        let root: URL
        let source: URL
        let destinations: [URL]

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitmatch-retry-space-\(UUID().uuidString)", isDirectory: true)
            source = root.appendingPathComponent("CARD", isDirectory: true)
            destinations = ["BACKUP_A", "BACKUP_B"].map { [root] in
                root.appendingPathComponent($0, isDirectory: true)
            }
            for destination in destinations {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            }
            try sparseFile(at: source.appendingPathComponent(RetrySpaceCheckTests.clip), bytes: RetrySpaceCheckTests.clipBytes)
        }

        func planned(_ index: Int) -> URL {
            SafetyValidator.resolvedDestinationRoot(
                source: source, destination: destinations[index], settings: CameraLabelSettings()
            ).appendingPathComponent(RetrySpaceCheckTests.clip)
        }

        func sparseFile(at url: URL, bytes: UInt64) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: bytes)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private enum Outcome: Equatable {
        case passedSpaceCheck
        case refused(String)
        case other(String)
    }

    private func run(_ fixture: Fixture, mode: VerificationMode = .standard,
                     settings: CameraLabelSettings = CameraLabelSettings()) async -> Outcome {
        await FileOperationsTestLock.shared.run {
            let reachedSetup = Locked(false)
            let pipeline = TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                destinationSetupHook: { _ in
                    reachedSetup.set(true)
                    throw CancellationError()
                }
            )
            do {
                _ = try await pipeline.performFileOperation(
                    sourceURL: fixture.source, destinationURLs: fixture.destinations,
                    verificationMode: mode, settings: settings, estimatedTotalBytes: nil,
                    progressCallback: { _ in }, onFileResult: nil)
                return .other("finished")
            } catch FileOperationError.insufficientSpace(let path, _, _) {
                return .refused(URL(fileURLWithPath: path).lastPathComponent)
            } catch {
                return reachedSetup.value ? .passedSpaceCheck : .other("\(error)")
            }
        }
    }

    @Test func filesAlreadyOnEveryBackupNeedNoMoreSpace() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(await run(fixture) == .refused("BACKUP_A"))
        for index in 0...1 { try fixture.sparseFile(at: fixture.planned(index), bytes: Self.clipBytes) }
        #expect(await run(fixture) == .passedSpaceCheck)
    }

    @Test func oneBackupsFilesNeverCountForAnother() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.sparseFile(at: fixture.planned(0), bytes: Self.clipBytes)
        #expect(await run(fixture) == .refused("BACKUP_B"))
    }

    @Test func quickStillNeedsTheWholeCard() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for index in 0...1 { try fixture.sparseFile(at: fixture.planned(index), bytes: Self.clipBytes) }
        #expect(await run(fixture, mode: .quick) == .refused("BACKUP_A"))
    }

    @Test func aDifferentSizeOrALinkDoesNotCount() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.sparseFile(at: fixture.planned(1), bytes: Self.clipBytes)
        let planned = fixture.planned(0)
        try fixture.sparseFile(at: planned, bytes: Self.clipBytes - 1)
        #expect(await run(fixture) == .refused("BACKUP_A"))

        try FileManager.default.removeItem(at: planned)
        let elsewhere = fixture.root.appendingPathComponent("elsewhere.bin")
        try fixture.sparseFile(at: elsewhere, bytes: Self.clipBytes)
        try FileManager.default.createSymbolicLink(at: planned, withDestinationURL: elsewhere)
        #expect(await run(fixture) == .refused("BACKUP_A"))
    }

    /// The saved folder identity no longer matches, so nothing in it counts.
    @Test func aReplacedReservedFolderDoesNotCount() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for index in 0...1 { try fixture.sparseFile(at: fixture.planned(index), bytes: Self.clipBytes) }
        var settings = CameraLabelSettings()
        settings.outputReservation = OffloadFolderReservation(
            components: SafetyValidator.destinationRootComponents(source: fixture.source, settings: settings),
            directories: [])
        #expect(await run(fixture, settings: settings) == .refused("BACKUP_A"))
    }

    /// Plant: drop the shared-space loop from `validateAvailableSpace`.
    @Test func backupsThatShareFreeSpaceMustFitTogether() async throws {
        let folders = ["A", "B"].map { URL(fileURLWithPath: "/Volumes/RAID/\($0)", isDirectory: true) }
        let headroom = SafetyValidator.requiredHeadroomBytes
        func check(free: Int64, present: Int64 = 0, shared: Bool = true) async throws {
            try await SafetyValidator.validateAvailableSpace(
                sourceSizeBytes: 1_000, destinations: folders,
                bytesAlreadyOnBackup: { $0 == 0 ? present : 0 }, freeSpace: { _ in free },
                sharedSpace: { shared ? "RAID" : $0.path })
        }
        await #expect(throws: FileOperationError.self) { try await check(free: 2_000 + headroom) }
        try await check(free: 2_000 + headroom + 1)
        // Two drives are each checked on their own.
        try await check(free: 1_000 + headroom + 1, shared: false)
        // Files already on one backup take no more room.
        try await check(free: 1_400 + headroom + 1, present: 600)
        await #expect(throws: FileOperationError.self) { try await check(free: 1_400 + headroom, present: 600) }
    }

    @Test func setupSaysSoBeforeTheCopyStarts() {
        let folders = ["A", "B"].map { URL(fileURLWithPath: "/Volumes/RAID/\($0)", isDirectory: true) }
        func blockers(free: Int64, isRetry: Bool = false) -> [String] {
            TransferReadiness.assess(
                source: URL(fileURLWithPath: "/Volumes/CARD", isDirectory: true), sourceFileCount: 1, sourceBytes: 1_000,
                isAnalysingSource: false, destinations: folders, settings: CameraLabelSettings(), verificationMode: .standard,
                isRetry: isRetry, availableBytes: { _ in free }, sharedSpace: { _ in "RAID" }, isWritable: { _ in true }
            ).blockers.filter { $0.contains("space") }
        }
        let headroom = SafetyValidator.requiredHeadroomBytes
        #expect(blockers(free: 2_000 + headroom) == ["Not enough space for RAID/A and RAID/B together. They are on the same drive."])
        #expect(blockers(free: 2_000 + headroom + 1).isEmpty)
        // Part of a retried card may already be there; the copy counts that.
        #expect(blockers(free: 1_000 + headroom + 1, isRetry: true).isEmpty)
    }

    /// Plant: use the disk name for every format, or the volume for APFS.
    @Test func onlyAPFSVolumesShareSpaceAcrossVolumes() {
        func key(_ type: String, _ device: String, _ root: String) -> String {
            SafetyValidator.sharedSpaceKey(fileSystem: type, device: device, mountRoot: root)
        }
        #expect(key("apfs", "/dev/disk5s1", "/Volumes/A") == key("apfs", "/dev/disk5s2", "/Volumes/B"))
        #expect(key("apfs", "/dev/disk5s1", "/Volumes/A") != key("apfs", "/dev/disk6s1", "/Volumes/B"))
        #expect(key("hfs", "/dev/disk5s1", "/Volumes/A") != key("hfs", "/dev/disk5s2", "/Volumes/B"))
        #expect(key("exfat", "/dev/disk5s1", "/Volumes/A") == key("exfat", "/dev/disk5s1", "/Volumes/A"))
    }

    @Test func onlyTheMissingBytesAndTheHeadroomAreRequired() async throws {
        let backup = URL(fileURLWithPath: "/Volumes/BACKUP_A", isDirectory: true)
        let limit = 100 + SafetyValidator.requiredHeadroomBytes
        try await SafetyValidator.validateAvailableSpace(
            sourceSizeBytes: 1_000, destinations: [backup],
            bytesAlreadyOnBackup: { _ in 900 }, freeSpace: { _ in limit + 1 })
        await #expect(throws: FileOperationError.self) {
            try await SafetyValidator.validateAvailableSpace(
                sourceSizeBytes: 1_000, destinations: [backup],
                bytesAlreadyOnBackup: { _ in 900 }, freeSpace: { _ in limit })
        }
        // More than the whole card never eats into the headroom.
        await #expect(throws: FileOperationError.self) {
            try await SafetyValidator.validateAvailableSpace(
                sourceSizeBytes: 1_000, destinations: [backup],
                bytesAlreadyOnBackup: { _ in 5_000 },
                freeSpace: { _ in SafetyValidator.requiredHeadroomBytes })
        }
    }
}
#endif

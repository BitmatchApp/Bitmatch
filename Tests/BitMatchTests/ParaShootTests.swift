import BitMatchEngine
import Darwin
import Foundation
import Synchronization
import Testing
@testable import BitMatch

extension CoordinatorFolders {
    // Bookmark resolution changes /var into /private/var. Simulate a
    // real mount by using the physical path throughout the fixture.
    func physicalDirectory(_ root: URL) throws -> String {
        let path = try #require(realpath(root.path, nil))
        defer { free(path) }
        return String(cString: path)
    }

    func physicalCardRoot() throws -> URL {
        URL(fileURLWithPath: try physicalDirectory(source), isDirectory: true)
    }
}

@MainActor
@Suite(.serialized)
struct ParaShootTests {
    @Test func existingEjectChoiceSurvivesAndParaShootIsLocalOptIn() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let defaults = folders.defaults
        #expect(GeneralSettings(defaults: defaults).verifiedCardAction == .none)
        defaults.set(true, forKey: GeneralSettings.autoEjectKey)
        let settings = GeneralSettings(defaults: defaults)
        #expect(settings.verifiedCardAction == .eject)
        settings.verifiedCardAction = .paraShoot
        settings.autoEjectWhenSafe = true
        #expect(!settings.autoEjectWhenSafe)
        #expect(!defaults.bool(forKey: GeneralSettings.autoEjectKey))
        #expect(GeneralSettings(defaults: defaults).verifiedCardAction == .paraShoot)
        settings.verifiedCardAction = .none
        #expect(GeneralSettings(defaults: defaults).verifiedCardAction == .none)
    }

    @Test func protocolAllowsOnlyASingleUnambiguousMount() throws {
        let path = "/Volumes/Caméra A"
        #expect(try ParaShootPipe.request(for: path) == Data((path + "\n").utf8))
        for invalid in ["/", "/Volumes/", "/Volumes/..", "/Volumes/.", "/tmp/Card", "/Volumes/A/DCIM",
                        "/Volumes/A|{}", "/Volumes/A\n/Volumes/B", "/Volumes/A\r", "/Volumes/A\0B",
                        "/Volumes/ A", "/Volumes/A ", "/Volumes/" + String(repeating: "A", count: 513)] {
            #expect(throws: ParaShootPipe.Failure.self) { try ParaShootPipe.request(for: invalid) }
        }
    }

    @Test func pipeRequiresAnExistingListenerAndDoesNotFollowOrCreateFiles() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let base = try folders.physicalDirectory(folders.root)
        let path = base + "/test-pipe"
        func openPipe(_ name: String) throws -> ParaShootPipe {
            try ParaShootPipe(path: name, mount: "/Volumes/Demo")
        }
        #expect(throws: ParaShootPipe.Failure.self) { try openPipe(path) }
        #expect(throws: ParaShootPipe.Failure.self) { try ParaShootPipe.inspectEndpoint(at: path) }
        #expect(!FileManager.default.fileExists(atPath: path))
        let regular = folders.source.appendingPathComponent("A.ARW")
        #expect(throws: ParaShootPipe.Failure.self) { try openPipe(regular.path) }
        #expect(try Data(contentsOf: regular) == Data("card".utf8))
        try #require(mkfifo(path, 0o600) == 0)
        // The Settings probe must work without a reader, unlike sending a card.
        _ = try ParaShootPipe.inspectEndpoint(at: path)
        #expect(throws: ParaShootPipe.Failure.self) { try openPipe(path) }
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        try #require(reader >= 0)
        defer { close(reader) }
        try #require(symlink(path, base + "/alias") == 0)
        #expect(throws: ParaShootPipe.Failure.self) { try ParaShootPipe.inspectEndpoint(at: base + "/alias") }
        #expect(throws: ParaShootPipe.Failure.self) { try openPipe(base + "/alias") }
        try #require(symlink(base, base + "/parent") == 0)
        #expect(throws: ParaShootPipe.Failure.self) { try openPipe(base + "/parent/test-pipe") }
        let pipe = try openPipe(path)
        try pipe.send()
        var received = [UInt8](repeating: 0, count: 512)
        let count = read(reader, &received, received.count)
        try #require(count > 0)
        #expect(Data(received.prefix(count)) == Data("/Volumes/Demo\n".utf8))
    }

    // Plant: trust the descriptor indefinitely. A reader may remain open
    // even though its FIFO disappeared during the last card check.
    @Test(arguments: [true, false])
    func oneAttemptPerStillLinkedPipe(unlinkBeforeSend: Bool) throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let path = try folders.physicalDirectory(folders.root) + "/receiver"
        try #require(mkfifo(path, 0o600) == 0)
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        try #require(reader >= 0)
        defer { close(reader) }
        let pipe = try ParaShootPipe(path: path, mount: "/Volumes/Scratch")
        if unlinkBeforeSend {
            try #require(unlink(path) == 0)
            try #require(mkfifo(path, 0o600) == 0)
        } else {
            try pipe.send()
        }
        #expect(throws: ParaShootPipe.Failure.self) { try pipe.send() }
        var bytes = [UInt8](repeating: 0, count: 512)
        let count = read(reader, &bytes, bytes.count)
        if unlinkBeforeSend {
            #expect(count <= 0)
        } else {
            #expect(Data(bytes.prefix(max(count, 0))) == Data("/Volumes/Scratch\n".utf8))
        }
    }

    @Test func losingTheReaderCannotTerminateBitMatch() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let path = try folders.physicalDirectory(folders.root) + "/receiver"
        try #require(mkfifo(path, 0o600) == 0)
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        try #require(reader >= 0)
        let pipe = try ParaShootPipe(path: path, mount: "/Volumes/Test")
        close(reader)
        #expect(throws: ParaShootPipe.Failure.self) { try pipe.send() }
        // Even if a replacement reader arrives, there is no replay.
        let replacement = open(path, O_RDONLY | O_NONBLOCK)
        try #require(replacement >= 0)
        defer { close(replacement) }
        #expect(throws: ParaShootPipe.Failure.self) { try pipe.send() }
        var byte: UInt8 = 0
        #expect(read(replacement, &byte, 1) <= 0)
    }

    @Test func rejectsAnUnrelatedRunningProcessAndAnOrdinaryFolder() throws {
        #expect(throws: ParaShootPipe.Failure.self) { try ParaShootPipe.verifyReceiver(pid: getpid()) }
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let resource = try LocalTransferResource(url: folders.source)
        #expect(throws: (any Error).self) { try ParaShootHandoff.validateMount(resource, at: folders.source) }
    }

    enum Scenario: CaseIterable {
        case verified, queued, disabled, quick, folder, replaced, preferenceChanged, noListener, wrongVolume, stillQueued
        case newFile, changedBackup, laterReadFailure, reentered, stalledPreparation, stalledCheck, cancelAfterCommit, refreshing
    }

    @Test(arguments: Scenario.allCases)
    func onlyTheOriginalVerifiedWholeCardIsHandedOff(_ scenario: Scenario) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let source = try folders.physicalCardRoot()
        let volumeID = try #require(LocalTransferResource(url: source).volumeID)
        func card() -> ParaShootHandoff.Card {
            .init(url: scenario == .folder ? folders.root : source, name: "Test", capacity: 1_000,
                  available: 500, type: .cameraCard, cameraInfo: "Test", devicePath: "mock",
                  volumeUUID: scenario == .wrongVolume ? "Other" : volumeID)
        }
        var detected = card()
        let release = DispatchSemaphore(value: 0)
        let returned = Mutex(false)
        defer { release.signal() }
        var preparations = 0
        var sent: [URL] = []
        let stalls = scenario == .stalledPreparation || scenario == .stalledCheck
        coordinator.paraShoot = ParaShootHandoff(cards: { [detected] },
            timeout: stalls ? .milliseconds(500) : .seconds(5)) { [weak coordinator] _, url in
            preparations += 1
            let record = try #require(coordinator?.transferJournal.records.first)
            #expect(record.state == .completed)
            if scenario == .cancelAfterCommit {
                #expect(coordinator?.cancellationTargetID == nil)
                coordinator?.cancelOperation()
                if case .cancelled = coordinator?.operationState { Issue.record("Cancelled a settled transfer") }
            }
            if scenario == .refreshing, let coordinator {
                let journal = coordinator.transferJournal
                journal.refreshLiveChecks(using: coordinator.selectionWorker)
                #expect(!coordinator.hasLiveCardCheck(record.id))
            }
            if scenario == .noListener { throw ParaShootPipe.Failure.unavailable }
            if scenario == .reentered, preparations == 1, let coordinator {
                // A second callback arrives before the first preparation returns.
                _ = await coordinator.paraShoot?.finish(record.id, original: detected, coordinator: coordinator)
            }
            if scenario == .stalledPreparation { try await Task.sleep(for: .seconds(8)) }
            if scenario == .stalledCheck {
                coordinator?.transferJournal.liveChecks[record.id] = LiveCardCheck { _, _ in
                    // A blocked filesystem call ignores cancellation and reports
                    // success after the caller has already moved on.
                    _ = release.wait(timeout: .now() + 8)
                    returned.withLock { $0 = true }
                    return true
                }
            }
            if scenario == .stillQueued {
                _ = try coordinator?.transferJournal.enqueue(
                    sourceURL: source, destinationURLs: [folders.secondary],
                    verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
            }
            if scenario == .newFile {
                try Data("new".utf8).write(to: source.appendingPathComponent("B.ARW"))
            }
            if scenario == .changedBackup {
                let backup = try #require(record.results.first?.destinationPath)
                let path = try folders.physicalDirectory(URL(fileURLWithPath: backup))
                let primary = try folders.physicalDirectory(folders.primary)
                try #require(path.hasPrefix(primary + "/"))
                try Data("diff".utf8).write(to: URL(fileURLWithPath: path))
            }
            if scenario == .laterReadFailure {
                let journal = try #require(coordinator?.transferJournal)
                let next = try journal.enqueue(sourceURL: source, destinationURLs: [folders.secondary],
                    verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
                try journal.markRunning(id: next)
                try journal.interrupt(id: next, summary: "Read failed", reason: .sourceReadFailed)
            }
            if scenario == .replaced { detected = card() }
            if scenario == .preferenceChanged { coordinator?.generalSettings.verifiedCardAction = .none }
            return { sent.append(url) }
        }
        coordinator.generalSettings.verifiedCardAction = scenario == .disabled ? .none : .paraShoot
        coordinator.sourceURL = source
        coordinator.destinationURLs = [folders.primary]
        coordinator.verificationMode = scenario == .quick ? .quick : .standard
        coordinator.generateASCMHL = false
        try #require(await waitUntil(timeout: .seconds(20)) {
            coordinator.transferReadiness.isReady && !coordinator.isAnalysingSource
        })
        if scenario == .queued {
            _ = try await coordinator.startSetupTransfersPrepared()
            try #require(await waitUntil(timeout: .seconds(20)) {
                !coordinator.queueIsRunning && !coordinator.isOperationInProgress
                    && coordinator.transferJournal.records.first?.endedAt != nil
            })
        } else {
            await coordinator.startOperation()
        }
        let record = try #require(coordinator.transferJournal.records.first { $0.endedAt != nil && $0.failureReason != ResultFailureReason.sourceReadFailed.rawValue })
        let verdict = TransferLibraryPresentation.safetyState(for: record, in: coordinator.transferJournal.records)
        #expect(verdict == (scenario == .quick ? .copiedNotVerified : .safeToErase))
        if scenario == .stalledCheck {
            #expect(!returned.withLock { $0 })
            release.signal()
            #expect(await waitUntil { returned.withLock { $0 } })
        }
        if stalls { #expect(coordinator.paraShootNotices[record.id]?.contains("timed out") == true) }
        #expect(sent == ([.verified, .queued, .reentered, .refreshing].contains(scenario) ? [source] : []))
        let skipped: Set<Scenario> = [.disabled, .quick, .folder, .wrongVolume]
        #expect(preparations == (skipped.contains(scenario) ? 0 : 1))
        let message = coordinator.paraShootNotices[record.id]
        if scenario == .quick || scenario == .disabled { #expect(message == nil) }
        else { #expect(message != nil) }
        #expect(try Data(contentsOf: source.appendingPathComponent("A.ARW")) == Data("card".utf8))
        #expect(coordinator.ejectedQueueSourceIDs.isEmpty)
        if scenario == .verified {
            // A history refresh, reconnect or late callback cannot replay a settled attempt.
            _ = await coordinator.paraShoot?.finish(record.id, original: detected, coordinator: coordinator)
            #expect(preparations == 1)
            #expect(sent == [source])
        }
    }

    /// The handoff checks the card again after the verdict was saved. The
    /// notice and the sound come after that check.
    /// Plant: in `executeOperation`, call the handoff after
    /// `handleAttemptTerminal`.
    @Test(arguments: CoordinatorFolders.Start.allCases)
    func aChangeTheHandoffFindsIsNotAnnouncedAsSafe(start: CoordinatorFolders.Start) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let source = try folders.physicalCardRoot()
        let card = ParaShootHandoff.Card(url: source, name: "Test", capacity: 1_000, available: 500,
            type: .cameraCard, cameraInfo: "Test", devicePath: "mock",
            volumeUUID: try #require(LocalTransferResource(url: source).volumeID))
        var sent: [URL] = []
        coordinator.paraShoot = ParaShootHandoff(cards: { [card] }) { _, url in
            try Data("new".utf8).write(to: source.appendingPathComponent("B.ARW"))
            return { sent.append(url) }
        }
        coordinator.generalSettings.verifiedCardAction = .paraShoot
        let heard = HeardAnnouncements(coordinator)
        try await folders.runCard(in: coordinator, start)
        try await heard.settle()
        let record = try #require(coordinator.transferJournal.records.first)
        #expect(sent.isEmpty)
        #expect(coordinator.transferJournal.changedIDs.contains(record.id))
        heard.expectOne(safe: false)
    }

    /// A drive with backups on it can look like a card. The run itself is
    /// fine, but ParaShoot would erase those backups.
    /// Plant: in `ParaShootHandoff.finish`, drop the `usedAsBackup` guard.
    @Test func aDriveUsedAsABackupIsNotHandedOff() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: folders.defaults)
        let source = try folders.physicalCardRoot()
        let volumeID = try #require(LocalTransferResource(url: source).volumeID)
        let card = ParaShootHandoff.Card(url: source, name: "Test", capacity: 1_000, available: 500,
            type: .cameraCard, cameraInfo: "Test", devicePath: "mock", volumeUUID: volumeID)
        var sent: [URL] = []
        coordinator.paraShoot = ParaShootHandoff(cards: { [card] }) { _, url in return { sent.append(url) } }
        coordinator.generalSettings.verifiedCardAction = .paraShoot

        try await folders.runCard(in: coordinator, .direct)
        let id = try #require(journal.records.first?.id)
        try #require(sent == [source])

        // An earlier card was backed up to this same volume.
        let other = folders.root.appendingPathComponent("other-card")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: other.appendingPathComponent("C.ARW"))
        let earlier = try journal.enqueue(sourceURL: other, destinationURLs: [folders.secondary],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try journal.markRunning(id: earlier)
        try journal.interrupt(id: earlier, summary: "Stopped", reason: nil)
        let message = await coordinator.paraShoot?.finish(id, original: card, coordinator: coordinator)
        #expect(message == ParaShootPipe.Failure.usedAsBackup.message)
        #expect(sent == [source])
    }
}

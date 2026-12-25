import BitMatchEngine
import dnssd
import Network
import Synchronization
import XCTest
@testable import BitMatch

/// The cart walkthrough's first command is Start. Lose its reply after the
/// Mac has accepted it, leaving snapshots and subsequent history replies intact.
private final class LostStartReplyLink: RemoteLink {
    private let link: NetworkRemoteLink
    private let dropped = Mutex(false)
    var didDrop: Bool { dropped.withLock { $0 } }

    init(_ connection: NWConnection) { link = NetworkRemoteLink(connection) }
    var incoming: AsyncStream<RemoteEnvelope> { link.incoming }
    func close() { link.close() }

    func send(_ envelope: RemoteEnvelope) async throws {
        if case .outcome(_, .done) = envelope.message, !didDrop {
            dropped.withLock { $0 = true }
            return
        }
        try await link.send(envelope)
    }
}

/// Change an actual station preference between receipt and admission.
/// Forward the original authenticated command and require a real refusal.
private final class ChangedPlanLink: RemoteLink {
    private let link: NetworkRemoteLink
    let incoming: AsyncStream<RemoteEnvelope>

    init(_ connection: NWConnection, beforeStart: @escaping @MainActor @Sendable () -> Void) {
        let transport = NetworkRemoteLink(connection)
        let (stream, output) = AsyncStream<RemoteEnvelope>.makeStream(bufferingPolicy: .bufferingOldest(32))
        link = transport
        incoming = stream
        Task { @MainActor in
            defer { output.finish(); transport.close() }
            for await envelope in transport.incoming {
                if case .command(let command) = envelope.message, case .start = command.body { beforeStart() }
                guard case .enqueued = output.yield(envelope) else { return }
            }
        }
    }

    func send(_ envelope: RemoteEnvelope) async throws { try await link.send(envelope) }
    func close() { link.close() }
}

@MainActor
final class RemoteNetworkTests: XCTestCase {
    func testMacHostDeclaresTheAdvertisedServiceAndLocalNetworkPrompt() throws {
        let serviceTypes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String])
        XCTAssertTrue(serviceTypes.contains(RemoteNetworkKey.service))
        let reason = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String)
        XCTAssertFalse(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func testPermissionGuidanceRequiresALocalNetworkSignal() {
        XCTAssertTrue(RemoteSocket.needsLocalNetworkAccess(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        XCTAssertTrue(RemoteSocket.needsLocalNetworkAccess(.posix(.ENETDOWN), reason: .localNetworkDenied))
        XCTAssertFalse(RemoteSocket.needsLocalNetworkAccess(.posix(.EPERM)))
        XCTAssertFalse(RemoteSocket.needsLocalNetworkAccess(.posix(.ENETDOWN)))
    }

    func testListenerCreationFailureOnlyDelaysTheAffectedDevice() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        let first = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "Phone")
        let second = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "iPad")
        let scheduler = ManualRemoteScheduler(start: Date())
        var attempts = 0
        var listeners: [NWListener] = []
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { [first, second] }, savePairs: { _ in }, retryScheduler: scheduler,
            makeListener: { parameters in
                attempts += 1
                switch attempts {
                case 1: throw NWError.posix(.ENETDOWN)
                case 3: throw NWError.dns(Int32(kDNSServiceErr_PolicyDenied))
                case 5: throw NWError.posix(.EPERM)
                default: return try NWListener(using: parameters)
                }
            }, startListener: { listeners.append($0) })
        station.enable(alias: "Cart")
        defer { station.disable() }
        XCTAssertTrue(station.enabled)
        XCTAssertTrue(folders.defaults.bool(forKey: "BitMatchRemoteEnabled"))
        XCTAssertEqual(listeners.count, 1)
        XCTAssertTrue(listeners.first?.service?.name == second.key.name)
        XCTAssertTrue(station.networkMessage?.contains("restarting") == true)
        scheduler.advance(by: 3)
        XCTAssertTrue(station.networkMessage?.contains("Privacy") == true)
        scheduler.advance(by: 5)
        XCTAssertEqual(attempts, 3)
        scheduler.advance(by: 1)
        XCTAssertEqual(listeners.count, 2)
        XCTAssertTrue(listeners.last?.service?.name == first.key.name)
        listeners.last?.stateUpdateHandler?(.ready)
        XCTAssertNil(station.networkMessage)
        station.invite()
        XCTAssertNotNil(station.invitation)
        XCTAssertTrue(station.networkMessage?.contains("restarting") == true)
        station.endInvitation()
        scheduler.advance(by: 45)
        XCTAssertEqual(attempts, 5)
        XCTAssertNil(station.networkMessage)
    }

    /// Plant: leave `status = ""` out of `invite()`.
    func testTheStationSaysWhatIsWrongAndForgetsItAgain() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        let pairs = (1...12).map { RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "iPad \($0)") }
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes, loadPairs: { pairs }, savePairs: { _ in },
                                       retryScheduler: ManualRemoteScheduler(start: Date()), startListener: { _ in })
        defer { station.disable() }
        station.enable(alias: "  ")
        XCTAssertEqual(station.status, "Enter a name for this Mac first.")
        station.enable(alias: String(repeating: "n", count: 61))
        XCTAssertEqual(station.status, "That name is too long. Use a shorter one.")
        XCTAssertFalse(station.enabled)
        station.enable(alias: String(repeating: "n", count: 60))
        XCTAssertTrue(station.enabled)
        XCTAssertEqual(station.status, "")

        station.invite()
        XCTAssertNil(station.invitation)
        XCTAssertEqual(station.status, "Remove a paired device before adding another.")
        station.revoke(pairs[0])
        XCTAssertEqual(station.status, "")
        station.invite()
        func step() -> PairingSheetStep {
            .make(code: station.invitation?.code, requestedName: station.requestedName, problem: station.invitationMessage)
        }
        let code = try XCTUnwrap(station.invitation).code
        XCTAssertEqual(step(), .code(code))
        // The two minutes, a decline and closing the sheet all end here.
        station.endInvitation()
        XCTAssertEqual(step(), .ended)
    }

    /// The sheet is the only place that can say it: closing it ends the code,
    /// and the reason goes with it.
    /// Plant: leave `problem` out of `PairingSheetStep.make`.
    func testTheCodeSaysWhyNoDeviceCanUseItUntilTheSheetCloses() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        var listeners: [NWListener] = []
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes, loadPairs: { [] }, savePairs: { _ in },
                                       retryScheduler: ManualRemoteScheduler(start: Date()),
                                       startListener: { listeners.append($0) })
        defer { station.disable() }
        station.enable(alias: "Cart")
        station.invite()
        let code = try XCTUnwrap(station.invitation).code
        func step() -> PairingSheetStep {
            .make(code: station.invitation?.code, requestedName: station.requestedName, problem: station.invitationMessage)
        }
        XCTAssertEqual(step(), .code(code))
        listeners.last?.stateUpdateHandler?(.waiting(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        let reason = try XCTUnwrap(station.invitationMessage)
        XCTAssertTrue(reason.contains("Local Network"))
        XCTAssertEqual(step(), .code(code, problem: reason))
        listeners.last?.stateUpdateHandler?(.ready)
        XCTAssertEqual(step(), .code(code))
        listeners.last?.stateUpdateHandler?(.waiting(.posix(.ENETDOWN)))
        XCTAssertNotNil(station.invitationMessage)
        station.endInvitation()
        XCTAssertNil(station.invitationMessage)
        XCTAssertEqual(step(), .ended)
    }

    /// Plant: return `networkMessage` from `invitationMessage`.
    func testTheCodeSaysOnlyWhatIsWrongWithItself() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        let pair = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "Cart iPad")
        let scheduler = ManualRemoteScheduler(start: Date())
        var listeners: [NWListener] = []
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes, loadPairs: { [pair] }, savePairs: { _ in },
                                       retryScheduler: scheduler, startListener: { listeners.append($0) })
        defer { station.disable() }
        station.enable(alias: "Cart")
        station.invite()
        XCTAssertEqual(listeners.count, 2)
        listeners[1].stateUpdateHandler?(.ready)
        listeners[0].stateUpdateHandler?(.failed(.posix(.ENETDOWN)))
        XCTAssertTrue(station.networkMessage?.contains("restarting") == true)
        XCTAssertNil(station.invitationMessage)

        listeners[1].stateUpdateHandler?(.failed(.posix(.ENETDOWN)))
        XCTAssertEqual(station.invitationMessage, SettingsText.codeNotReady)
        scheduler.advance(by: 3)
        let name = try XCTUnwrap(station.invitation).name
        let replacement = try XCTUnwrap(listeners.dropFirst(2).first { $0.service?.name == name })
        replacement.stateUpdateHandler?(.ready)
        XCTAssertNil(station.invitationMessage)
    }

    func testPairingReplySurvivesDelayedDiscoveryOfTheNewPair() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        let scheduler = ManualRemoteScheduler(start: Date())
        var stored: [RemotePair] = []
        var attempts = 0
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { stored }, savePairs: { stored = $0 }, retryScheduler: scheduler,
            makeListener: { parameters in
                attempts += 1
                if attempts == 2 { throw NWError.posix(.ENETDOWN) }
                return try NWListener(using: parameters)
            })
        station.enable(alias: "Pairing fixture")
        defer { station.disable() }
        station.invite()
        let invitation = try XCTUnwrap(station.invitation)
        let socket = NWConnection(to: invitation.endpoint, using: invitation.parameters())
        socket.start(queue: .main)
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            socket.cancel()
        }
        defer { deadline.cancel(); socket.cancel() }
        try await RemoteWire.write("Cart iPad", on: socket)
        try await waitFor { station.requestedName == "Cart iPad" }
        station.approve()
        XCTAssertEqual(stored.count, 1)
        XCTAssertTrue(station.networkMessage?.contains("restarting") == true)
        let pair = try await RemoteWire.read(RemotePair.self, on: socket)
        XCTAssertTrue(stored == [pair])
        scheduler.advance(by: 3)
        try await waitFor { station.networkMessage == nil }
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(station.invitation)
        XCTAssertTrue(station.pairs == [pair])
    }

    func testStationRecoversOneAdvertisementWithoutReopeningRevokedOrExpiredAccess() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        let pair = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "Cart")
        let scheduler = ManualRemoteScheduler(start: Date())
        var listeners: [NWListener] = []
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { [pair] }, savePairs: { _ in }, retryScheduler: scheduler,
            startListener: { listeners.append($0) })
        station.enable(alias: "Network fixture")
        defer { station.disable() }
        let first = try XCTUnwrap(listeners.first?.stateUpdateHandler)
        first(.waiting(.posix(.ENETDOWN)))
        XCTAssertTrue(station.networkMessage?.contains("Waiting") == true)
        scheduler.advance(by: 35)
        XCTAssertEqual(listeners.count, 1)
        first(.waiting(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        XCTAssertTrue(station.networkMessage?.contains("Privacy") == true)
        station.invite()
        let invitation = try XCTUnwrap(listeners.last?.stateUpdateHandler)
        invitation(.ready)
        XCTAssertTrue(station.networkMessage?.contains("Privacy") == true)
        first(.ready)
        XCTAssertNil(station.networkMessage)

        first(.failed(.posix(.ENETDOWN)))
        first(.ready) // Late event cannot clear a replacement's warning.
        XCTAssertTrue(station.networkMessage?.contains("restarting") == true)
        scheduler.advance(by: 2)
        XCTAssertEqual(listeners.count, 2)
        scheduler.advance(by: 1)
        XCTAssertEqual(listeners.count, 3)
        let retry = try XCTUnwrap(listeners.last?.stateUpdateHandler)
        retry(.failed(.posix(.ENETDOWN)))
        scheduler.advance(by: 5)
        XCTAssertEqual(listeners.count, 3)
        scheduler.advance(by: 1)
        XCTAssertEqual(listeners.count, 4)
        let recovered = try XCTUnwrap(listeners.last?.stateUpdateHandler)
        recovered(.ready)
        XCTAssertNil(station.networkMessage)

        invitation(.failed(.posix(.ENETDOWN)))
        station.endInvitation()
        recovered(.failed(.posix(.ENETDOWN)))
        station.revoke(pair)
        scheduler.advance(by: 60)
        XCTAssertEqual(listeners.count, 4)
        XCTAssertNil(station.networkMessage)
        station.invite()
        let final = try XCTUnwrap(listeners.last?.stateUpdateHandler)
        final(.failed(.posix(.ENETDOWN)))
        station.disable()
        scheduler.advance(by: 60)
        XCTAssertEqual(listeners.count, 5)
        XCTAssertNil(station.networkMessage)
    }

    #if DEBUG
    func testPathDiagnosticPreservesAmbiguityDuringHandoff() {
        XCTAssertEqual(RemotePathDiagnostic.interfaces { _ in false }, "unknown")
        XCTAssertEqual(RemotePathDiagnostic.interfaces { $0 == .other }, "other")
        XCTAssertEqual(RemotePathDiagnostic.interfaces { $0 == .wiredEthernet }, "ethernet")
        XCTAssertEqual(RemotePathDiagnostic.interfaces { $0 == .wifi || $0 == .wiredEthernet }, "wifi,ethernet")
    }
    #endif

    /// Companion to the opt-in mobile UI test. The directory is created
    /// privately by the local runner and contains only a short-lived invitation.
    func testStationForMobileWalkthrough() async throws {
        let path = try XCTUnwrapOrSkip(ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_INVITATION_FILE"])
        let invitationFile = URL(fileURLWithPath: path)
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        var savedPairs: [RemotePair] = []
        let loseReply = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_DROP_START_REPLY"] == "1"
        let changePlan = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_CHANGE_PLAN"] == "1"
        var startCount = 0
        var lossyLink: LostStartReplyLink?
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { savedPairs }, savePairs: { savedPairs = $0 }, makeLink: { socket in
                if changePlan {
                    return ChangedPlanLink(socket) {
                        startCount += 1
                        if startCount == 1 { coordinator.generateASCMHL = false }
                        XCTAssertTrue(journal.records.isEmpty)
                    }
                }
                guard loseReply, lossyLink?.didDrop != true else { return NetworkRemoteLink(socket) }
                let link = LostStartReplyLink(socket)
                lossyLink = link
                return link
            })
        station.enable(alias: "Cart walkthrough")
        defer { station.disable() }
        // Both backup folders have the same name. Only the second has
        // an earlier card, so the shared suffix must account for both.
        let targets = try [folders.primary, folders.secondary].map { parent in
            let folder = parent.appendingPathComponent("Shoot", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder.resolvingSymlinksInPath()
        }
        let previousFolder = targets[1].appendingPathComponent(folders.source.lastPathComponent)
        try FileManager.default.createDirectory(at: previousFolder, withIntermediateDirectories: false)
        let original = previousFolder.appendingPathComponent("A.ARW")
        try Data("first card".utf8).write(to: original)
        let source = try folders.physicalCardRoot()
        coordinator.sourceURL = source
        coordinator.destinationURLs = targets
        coordinator.generateASCMHL = changePlan
        // Use an in-memory receiver only. Never connect a UI
        // walkthrough to ParaShoot or any mounted test or camera volume.
        let receiver = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_PARASHOOT"]
        let stalled = receiver == "timeout"
        let simulate = stalled || receiver == "1"
        var requests: [URL] = []
        if simulate {
            let card = ParaShootHandoff.Card(
                url: source, name: "card", capacity: 1024, available: 1000, type: .cameraCard,
                cameraInfo: "Simulated", devicePath: "test", volumeUUID: try LocalTransferResource(url: source).volumeID)
            coordinator.generalSettings.verifiedCardAction = .paraShoot
            coordinator.paraShoot = ParaShootHandoff(cards: { [card] }) { _, root in
                if stalled { try await Task.sleep(for: .seconds(12)) }
                return { requests.append(root) }
            }
        }
        // The simulator signals after launch. A device runner signals before starting Xcode.
        let ready = invitationFile.appendingPathExtension("ready")
        try await waitFor(seconds: 210) { FileManager.default.fileExists(atPath: ready.path) }
        station.invite()
        let key = try XCTUnwrap(station.invitation)
        try Data(key.code.utf8).write(to: invitationFile, options: .atomic)
        defer { try? FileManager.default.removeItem(at: invitationFile) }
        try await waitFor(seconds: 117) { station.requestedName != nil }
        station.approve()
        try await waitFor(seconds: 60) { journal.records.first?.state == .completed }
        XCTAssertEqual(journal.records.count, 1)
        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: journal.records), .safeToErase)
        XCTAssertEqual(record.outputReservation?.components, [source.lastPathComponent + "-02"])
        XCTAssertEqual(try Data(contentsOf: original), Data("first card".utf8))
        XCTAssertEqual(record.results.count, 2)
        XCTAssertFalse(record.generateASCMHL)
        if changePlan { XCTAssertEqual(startCount, 2) }
        for backup in targets {
            let clip = backup.appendingPathComponent(source.lastPathComponent + "-02/A.ARW")
            XCTAssertEqual(try Data(contentsOf: clip), Data("card".utf8))
        }
        if loseReply { try await waitFor { lossyLink?.didDrop == true } }
        // Keep the station offline long enough for the controller to render the loss.
        station.disable()
        try await Task.sleep(for: .seconds(8))
        station.enable(alias: "Cart walkthrough")
        try await waitFor(seconds: 45) { !station.connected.isEmpty }
        try await waitFor(seconds: 45) { station.connected.isEmpty }
        XCTAssertEqual(journal.records.count, 1)
        XCTAssertEqual(requests, simulate && !stalled ? [source] : [])
        if stalled {
            XCTAssertEqual(coordinator.paraShootNotices[record.id], ParaShootPipe.Failure.timeout.message)
        }
    }

    private func XCTUnwrapOrSkip(_ value: String?) throws -> String {
        guard let value, !value.isEmpty else { throw XCTSkip("Requires the companion mobile walkthrough.") }
        return value
    }

    func testCancellingPairingWithdrawsTheRequestBeforeMacApproval() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        var stored: [RemotePair] = []
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { stored }, savePairs: { stored = $0 })
        station.enable(alias: "Pairing fixture")
        defer { station.disable() }
        station.invite()
        let invitation = try XCTUnwrap(station.invitation)
        let socket = NWConnection(to: invitation.endpoint, using: invitation.parameters())
        socket.start(queue: .main)
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            socket.cancel()
        }
        defer { deadline.cancel(); socket.cancel() }
        try await RemoteWire.write("Cart iPad", on: socket)
        try await waitFor { station.requestedName == "Cart iPad" }
        socket.cancel()
        try await waitFor(seconds: 5) { station.requestedName == nil && station.invitation == nil }
        station.approve()
        XCTAssertTrue(stored.isEmpty)
        XCTAssertTrue(station.connected.isEmpty)
        station.invite()
        let next = try XCTUnwrap(station.invitation)
        XCTAssertNotEqual(next, invitation)
        let replacement = NWConnection(to: next.endpoint, using: next.parameters())
        replacement.start(queue: .main)
        let nextDeadline = Task {
            try await Task.sleep(for: .seconds(15))
            replacement.cancel()
        }
        defer { nextDeadline.cancel(); replacement.cancel() }
        try await RemoteWire.write("New iPad", on: replacement)
        try await waitFor { station.requestedName == "New iPad" }
        station.approve()
        let pair = try await RemoteWire.read(RemotePair.self, on: replacement)
        XCTAssertEqual(stored, [pair])
        XCTAssertEqual(pair.name, "New iPad")
    }

    func testApprovedPairControlsARealCopyAndLosesAccessOnRevocation() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        var stored: [RemotePair] = []
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { stored }, savePairs: { stored = $0 })
        station.enable(alias: "Fixture cart")
        defer { station.disable() }
        station.invite()
        let invitation = try XCTUnwrap(station.invitation)
        let enrollment = NWConnection(to: invitation.endpoint, using: invitation.parameters())
        enrollment.start(queue: .main)
        defer { enrollment.cancel() }
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            enrollment.cancel()
        }
        defer { deadline.cancel() }
        try await RemoteWire.write("Fixture iPad", on: enrollment)
        try await waitFor { station.requestedName == "Fixture iPad" }
        XCTAssertTrue(stored.isEmpty)
        station.approve()
        let pair = try await RemoteWire.read(RemotePair.self, on: enrollment)
        XCTAssertEqual(stored, [pair])
        XCTAssertNil(station.invitation)
        let socket = NWConnection(to: pair.key.endpoint, using: pair.key.parameters())
        let mirror = RemoteCoordinatorView()
        var client: RemoteClientCore?
        RemoteSocket.start(socket) { socket in
            client = RemoteClientCore(view: mirror, link: NetworkRemoteLink(socket), client: pair.client)
            client?.start()
        } onEnd: { _ in }
        defer { client?.stop(); socket.cancel() }
        let occupied = folders.primary.appendingPathComponent(folders.source.lastPathComponent)
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
        let earlier = occupied.appendingPathComponent("A.ARW")
        try Data("earlier card".utf8).write(to: earlier)
        coordinator.sourceURL = folders.source
        coordinator.destinationURLs = [folders.primary]
        coordinator.generateASCMHL = false
        let expectedFolder = folders.source.lastPathComponent + "-02"
        try await waitFor { mirror.snapshot?.readinessStatus == "ready" && mirror.snapshot?.readinessWording.contains(expectedFolder) == true }
        guard case .done = await mirror.startSetupTransfersPrepared() else { return XCTFail("Remote Start refused") }
        try await waitFor { journal.records.first?.state == .completed }
        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(journal.records.count, 1)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: journal.records), .safeToErase)
        let output = try XCTUnwrap(record.results.first?.destinationPath)
        let copied = URL(fileURLWithPath: output)
        let outputURL = copied.lastPathComponent == "A.ARW" ? copied : copied.appendingPathComponent("A.ARW")
        XCTAssertEqual(record.outputReservation?.components, [expectedFolder])
        XCTAssertEqual(try Data(contentsOf: earlier), Data("earlier card".utf8))
        XCTAssertEqual(try Data(contentsOf: outputURL), try Data(contentsOf: folders.source.appendingPathComponent("A.ARW")))
        guard case .done(let result) = await mirror.export(record.id, format: "json") else { return XCTFail("Export refused") }
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(result.payload)) as? [String: Any])
        XCTAssertEqual(report["savedSafeToErase"] as? Bool, true)
        station.revoke(pair)
        try await waitFor { mirror.connection == .disconnected }
        XCTAssertTrue(stored.isEmpty)
        XCTAssertTrue(station.connected.isEmpty)
    }

    private func waitFor(seconds: Int = 12, _ predicate: @MainActor () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(seconds)
        while !predicate(), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(30)) }
        _ = try XCTUnwrap(predicate() ? true : nil, "Timed out waiting for the station")
    }

    func testRemoteProjectStartReturnsAtJournalAdmission() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let station = fixture.coordinator
        try station.configureRemoteProject(.enable(true))
        try station.configureRemoteProject(.prepare(job: nil, client: "Fixture", title: "Cart",
            date: Date(), contributor: "Operator", camera: "Camera A", preset: FolderRecipe.wedding.id))
        await fixture.jobs.waitForSetupForTesting()
        XCTAssertTrue(station.remoteProjectState.prepared, station.remoteProjectState.setupMessage ?? "")
        let accepted = expectation(description: "Remote Start answers before the copy finishes")
        var started = false
        Task { @MainActor in
            started = await station.startRemoteProject()
            accepted.fulfill()
        }
        await fulfillment(of: [accepted], timeout: 10)
        XCTAssertTrue(started)
        XCTAssertEqual(station.transferJournal.records.first?.state, .running)
        await fixture.cleanup()
    }

    func testTLSConnectionDeliversSnapshotAndExecutesCommand() async throws {
        let key = RemoteNetworkKey()
        XCTAssertEqual(RemoteNetworkKey(code: key.code), key)
        XCTAssertNotEqual(key.name, key.code)
        let parameters = key.parameters()
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let listening = expectation(description: "Loopback listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let surface = FakeRemoteSurface()
        let host = RemoteHostCore(surface: surface, host: RemoteHostState(),
            admission: try RemoteAdmissionStore(fileURL: directory.appendingPathComponent("admission.json")),
            hostName: "Test cart", safeToErase: { _, _ in false })
        let client = ClientID()
        let session = SessionID()
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                RemoteSocket.start(connection) { connection in
                    host.attach(NetworkRemoteLink(connection), session: session, authenticatedClient: client)
                } onEnd: { _ in }
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel(); host.detach(session: session) }
        await fulfillment(of: [listening], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let socket = NWConnection(host: "127.0.0.1", port: port, using: key.parameters())
        let mirror = RemoteCoordinatorView()
        var remote: RemoteClientCore?
        RemoteSocket.start(socket) { connection in
            remote = RemoteClientCore(view: mirror, link: NetworkRemoteLink(connection), client: client)
            remote?.start()
        } onEnd: { _ in }
        defer { remote?.stop(); socket.cancel() }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(6)
        while mirror.snapshot == nil, clock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        let snapshot = try XCTUnwrap(mirror.snapshot)
        XCTAssertEqual(snapshot.hostName, "Test cart")
        guard case .done = await mirror.saveVerificationMode(.paranoid) else { return XCTFail("Command refused") }
        XCTAssertEqual(surface.verificationMode, .paranoid)
        host.detach(session: session)
        let disconnectDeadline = clock.now + .seconds(2)
        while mirror.connection == .live, clock.now < disconnectDeadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(mirror.connection, .disconnected)
        guard case .rejected = await mirror.startSetupTransfersPrepared() else { return XCTFail("Offline command accepted") }
    }
}

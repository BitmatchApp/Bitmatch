import BitMatchEngine
import Network
import XCTest
@testable import BitMatch

/// These two fixtures exercise different transports. Both use a single
/// ephemeral test identity and disposable Mac folders, with no receiver.
@MainActor
final class RemoteCableTests: XCTestCase {
    func testBonjourStation() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let code = env["BITMATCH_USB_CART_KEY"], let key = RemoteNetworkKey(code: code),
              let raw = env["BITMATCH_USB_CART_CLIENT"].flatMap(UUID.init(uuidString:)),
              let expectedInterface = env["BITMATCH_USB_CART_NCM"] else {
            throw XCTSkip("Requires the isolated cart controller and a USB network interface.")
        }
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        let pair = RemotePair(client: ClientID(raw), key: key, name: "Route fixture")
        var routes: [String] = []
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { [pair] }, savePairs: { _ in }, makeLink: { socket in
                if let path = socket.currentPath {
                    let wired = path.usesInterfaceType(.wiredEthernet)
                    let wifi = path.usesInterfaceType(.wifi)
                    let known = expectedInterface.components(separatedBy: ",")
                    let candidates = path.availableInterfaces.filter { $0.type == .wiredEthernet }
                    var cable = candidates.count == 1 && known.contains(candidates[0].name)
                    if case .hostPort(let host, _) = path.localEndpoint, let scoped = host.interface {
                        cable = known.contains(scoped.name)
                    }
                    if wired { print("USB interface matched: \(cable), wired candidates: \(candidates.count)") }
                    routes.append(wired && cable && !wifi ? "usb" : (wifi && !wired ? "wifi" : "ambiguous"))
                    print("BitMatch station route \(routes.last ?? "unknown")")
                }
                return NetworkRemoteLink(socket)
            })
        station.enable(alias: "Route fixture")
        defer { station.disable() }
        coordinator.sourceURL = try folders.physicalCardRoot()
        coordinator.destinationURLs = [folders.primary]
        coordinator.generateASCMHL = false
        print("BitMatch Bonjour station ready")
        let limit = ContinuousClock.now + .seconds(100)
        while journal.records.first?.state != .completed, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(routes, ["usb", "wifi", "usb"])
        try verifyCopy(journal, folders: folders)
    }

    /// Here the Mac dials the loopback forwarder. No Bonjour advertisement.
    func testUSBStation() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let code = env["BITMATCH_USB_CART_KEY"], let key = RemoteNetworkKey(code: code),
              let raw = env["BITMATCH_USB_CART_CLIENT"].flatMap(UUID.init(uuidString:)),
              let port = env["BITMATCH_USB_CART_PORT"].flatMap(NWEndpoint.Port.init) else {
            throw XCTSkip("Requires the isolated cart controller and a USB-only forwarder.")
        }
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: folders.defaults)
        coordinator.sourceURL = try folders.physicalCardRoot()
        coordinator.destinationURLs = [folders.primary]
        coordinator.generateASCMHL = false
        let store = try RemoteAdmissionStore(fileURL: folders.journalURL.deletingLastPathComponent()
            .appendingPathComponent("commands.json"))
        let core = RemoteHostCore(surface: coordinator, host: RemoteHostState(), admission: store,
            hostName: "USB fixture", safeToErase: { _, _ in false })
        let session = SessionID()
        let parameters = key.parameters()
        parameters.includePeerToPeer = false
        let socket = NWConnection(host: "127.0.0.1", port: port, using: parameters)
        defer { core.detach(session: session); socket.cancel() }
        RemoteSocket.start(socket) { connection in
            core.attach(NetworkRemoteLink(connection), session: session, authenticatedClient: ClientID(raw))
        } onEnd: { _ in }
        let limit = ContinuousClock.now + .seconds(35)
        while journal.records.first?.state != .completed, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        try verifyCopy(journal, folders: folders)
    }

    private func verifyCopy(_ journal: LocalTransferJournal, folders: CoordinatorFolders) throws {
        XCTAssertEqual(journal.records.count, 1)
        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(record.state, .completed)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: journal.records), .safeToErase)
        let path = try XCTUnwrap(record.results.first?.destinationPath)
        let copied = URL(fileURLWithPath: path)
        let output = copied.lastPathComponent == "A.ARW" ? copied : copied.appendingPathComponent("A.ARW")
        let source = try Data(contentsOf: folders.source.appendingPathComponent("A.ARW"))
        XCTAssertEqual(source, Data("card".utf8))
        XCTAssertEqual(try Data(contentsOf: output), source)
    }
}

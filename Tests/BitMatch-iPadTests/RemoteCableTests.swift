import BitMatchEngine
import Network
import XCTest
@testable import BitMatch_iPad

/// An opt-in hardware experiment. Only this isolated test host listens, and
/// only on loopback. The shipping app remains a Bonjour client.
@MainActor
final class RemoteCableTests: XCTestCase {
    /// Drop only the fixture’s socket. The actual session handles
    /// loss, retries and fresh snapshots without changing system settings.
    func testBonjourRouteChanges() async throws {
        let env = ProcessInfo.processInfo.environment
        guard Bundle.main.bundleIdentifier == "BitMatchiOS.BitMatch-iPad.CartTest",
              let code = env["BITMATCH_USB_CART_KEY"], let key = RemoteNetworkKey(code: code),
              let raw = env["BITMATCH_USB_CART_CLIENT"].flatMap(UUID.init(uuidString:)) else {
            throw XCTSkip("Requires the isolated cart host and a paired Mac fixture.")
        }
        let pair = RemotePair(client: ClientID(raw), key: key, name: "Route fixture")
        var socket: NWConnection?
        let session = MobileRemoteSession(loadPairs: { [pair] }, startSocket: { attempt, ready, end in
            socket = attempt
            RemoteSocket.start(attempt, onReady: ready, onEnd: end)
        })
        session.resume()
        defer { session.suspend() }
        var previous: SessionID?
        for (index, type) in [NWInterface.InterfaceType.wiredEthernet, .wifi, .wiredEthernet].enumerated() {
            if index > 0 { socket?.cancel() }
            let start = ContinuousClock.now
            let limit = start + .seconds(25)
            while (session.view.connection != .live || session.view.snapshot?.session == previous),
                  ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let snapshot = session.view.snapshot, snapshot.session != previous, session.view.connection == .live else {
                return XCTFail("No fresh snapshot on route \(index + 1). \(session.message)")
            }
            previous = snapshot.session
            let path = try XCTUnwrap(socket?.currentPath)
            XCTAssertTrue(path.usesInterfaceType(type))
            XCTAssertFalse(path.usesInterfaceType(type == .wifi ? .wiredEthernet : .wifi))
            let shown = session.networkPath
            XCTAssertEqual(shown.interfaces, RemotePathDiagnostic.interfaces(using: path.usesInterfaceType))
            XCTAssertTrue(shown.label.contains(type == .wifi ? "Wi-Fi" : "Wired network"))
            let reply = await session.view.history(after: nil)
            guard RemoteConnectionCheck.receivedHistory(reply) else {
                return XCTFail("No Mac reply on route \(index + 1)")
            }
            XCTAssertEqual(session.view.snapshot?.session, previous)
            XCTAssertEqual(session.networkPath, shown)
            print("BitMatch live route \(index + 1) after \(start.duration(to: .now))")
            if index == 2 {
                guard case .done = await session.view.startSetupTransfersPrepared() else {
                    return XCTFail("Mac did not accept the wired Start")
                }
            }
        }
    }

    @MainActor
    private final class Endpoint {
        var client: RemoteClientCore?
        var accepted: NWConnection?
    }

    func testUSBController() async throws {
        let env = ProcessInfo.processInfo.environment
        guard Bundle.main.bundleIdentifier == "BitMatchiOS.BitMatch-iPad.CartTest",
              let code = env["BITMATCH_USB_CART_KEY"], let key = RemoteNetworkKey(code: code),
              let raw = env["BITMATCH_USB_CART_CLIENT"].flatMap(UUID.init(uuidString:)),
              let port = env["BITMATCH_USB_CART_PORT"].flatMap(NWEndpoint.Port.init) else {
            throw XCTSkip("Requires the isolated cart host and a USB-only forwarder.")
        }
        let parameters = key.parameters()
        parameters.includePeerToPeer = false
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        let mirror = RemoteCoordinatorView()
        let endpoint = Endpoint()
        listener.stateUpdateHandler = { state in
            if case .ready = state { print("BitMatch USB listener ready") }
        }
        listener.newConnectionHandler = { socket in
            MainActor.assumeIsolated {
                guard endpoint.accepted == nil else { socket.cancel(); return }
                endpoint.accepted = socket
                RemoteSocket.start(socket) { connection in
                    endpoint.client = RemoteClientCore(view: mirror, link: NetworkRemoteLink(connection), client: ClientID(raw))
                    endpoint.client?.start()
                } onEnd: { _ in }
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel(); endpoint.client?.stop(); endpoint.accepted?.cancel() }
        let limit = ContinuousClock.now + .seconds(50)
        while mirror.snapshot?.readinessStatus != "ready", ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard mirror.snapshot?.readinessStatus == "ready" else { return XCTFail("No live Mac setup over USB") }
        guard case .done(let reply) = await mirror.history(after: nil), reply.payload != nil else {
            return XCTFail("No authenticated Mac history reply")
        }
        guard case .done = await mirror.startSetupTransfersPrepared() else {
            return XCTFail("Mac did not accept the USB Start")
        }
    }
}

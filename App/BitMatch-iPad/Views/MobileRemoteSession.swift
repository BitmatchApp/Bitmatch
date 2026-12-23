import BitMatchEngine
import Foundation
import Network

/// A Bonjour advertisement is a routing hint only. Authenticate the socket
/// with the saved key and wait for a fresh snapshot on every new connection.
enum MobileRemoteRoute {
    case wired, wifi, automatic

    func next(connected: Bool) -> Self {
        switch self {
        case .wired: connected ? .wifi : .automatic
        case .wifi: connected ? .wired : .automatic
        case .automatic: .wired
        }
    }

    @MainActor
    static func prepare(_ preferred: Self, key: RemoteNetworkKey) async throws -> (NWConnection, Self) {
        let interface = try await preferred.discover(key)
        try Task.checkCancellation()
        let parameters = key.parameters()
        let endpoint: NWEndpoint
        if let interface {
            parameters.requiredInterface = interface
            endpoint = .service(name: key.name, type: RemoteNetworkKey.service, domain: "local.", interface: interface)
        } else {
            endpoint = key.endpoint
        }
        return (NWConnection(to: endpoint, using: parameters), interface == nil ? .automatic : preferred)
    }

    /// Scope both the service lookup and the connection to the same
    /// advertised interface. Requiring Ethernet by type alone can resolve
    /// the service over Wi-Fi and leave the wired connection waiting.
    @MainActor
    func discover(_ key: RemoteNetworkKey) async throws -> NWInterface? {
        guard self != .automatic else { return nil }
        let type: NWInterface.InterfaceType = self == .wired ? .wiredEthernet : .wifi
        let discovery = NWParameters()
        discovery.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: RemoteNetworkKey.service, domain: "local."), using: discovery)
        browser.start(queue: .main)
        defer { browser.cancel() }
        // Never require a cable. If discovery is slow or the preferred
        // interface is absent, let Network choose, including peer-to-peer.
        let deadline = ContinuousClock.now + .milliseconds(350)
        repeat {
            for result in browser.browseResults {
                guard case .service(let name, _, _, _) = result.endpoint, name == key.name else { continue }
                if let match = result.interfaces.first(where: { $0.type == type }) { return match }
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        return nil
    }
}

/// Only expose the interface types used by the paired socket. A wired
/// network can be a dock or adapter, so it doesn't establish USB use.
struct MobileRemotePath: Equatable {
    var interfaces = "unknown"
    var revision: UInt64 = 0

    var label: String {
        interfaces.split(separator: ",").map { type in
            switch type {
            case "wifi": "Wi-Fi"
            case "ethernet": "Wired network"
            case "unknown": "Network type unknown"
            default: type.capitalized
            }
        }.joined(separator: ", ")
    }
}

@MainActor
final class MobileRemoteSession: ObservableObject {
    // The presenting screen keeps this session across closing and reopening
    // Remote. Pending Start requests belong only to the original pairing.
    private(set) var view = RemoteCoordinatorView()
    @Published private(set) var saved: RemotePair?
    @Published private(set) var message = ""
    @Published private(set) var networkPath = MobileRemotePath()
    @Published private(set) var pairing = false
    typealias StartSocket = @MainActor (NWConnection, @escaping @MainActor (NWConnection) -> Void,
                                        @escaping @MainActor (String) -> Void) -> Void

    private let scheduler: any RemoteScheduler
    private let loadPairs: () throws -> [RemotePair]
    typealias PrepareSocket = @MainActor (MobileRemoteRoute, RemoteNetworkKey) async throws -> (NWConnection, MobileRemoteRoute)
    private let prepareSocket: PrepareSocket
    private let startSocket: StartSocket
    private var routeDeadline: RemoteScheduledAction?
    private var pairingDeadline: RemoteScheduledAction?
    private var connection: NWConnection?
    private var retry: Task<Void, Never>?
    private var core: RemoteClientCore?
    private var active = false

    init(scheduler: any RemoteScheduler = RemoteTaskScheduler(),
         loadPairs: @escaping () throws -> [RemotePair] = RemotePairStore.load,
         prepareSocket: @escaping PrepareSocket = MobileRemoteRoute.prepare,
         startSocket: @escaping StartSocket = RemoteSocket.start) {
        self.scheduler = scheduler
        self.loadPairs = loadPairs
        self.prepareSocket = prepareSocket
        self.startSocket = startSocket
    }

    func resume() {
        guard !active else { return }
        active = true
        do {
            let restored = try loadPairs().first
            if restored != saved {
                core = nil
                view = RemoteCoordinatorView()
                saved = restored
                message = ""
            }
            if let saved { connect(saved) }
        } catch { message = error.localizedDescription }
    }

    func suspend() {
        active = false
        if pairing { message = "Pairing stopped. Request a new invitation on the Mac." }
        resetConnection()
        view.noteBackgrounded()
    }

    private func resetConnection() {
        routeDeadline?.cancel()
        routeDeadline = nil
        pairingDeadline?.cancel()
        pairingDeadline = nil
        retry?.cancel()
        retry = nil
        let previous = connection
        connection = nil
        updatePath(nil)
        previous?.cancel()
        core?.stop()
        view.noteDisconnected()
        pairing = false
    }

    func cancelPairing() {
        guard pairing else { return }
        resetConnection()
        message = "Pairing cancelled. Request a new invitation on the Mac."
    }

    func pair(code: String, name: String) {
        guard active, saved == nil, !pairing else { return }
        guard let key = RemoteNetworkKey(code: code) else {
            message = "Enter the 32 characters shown on the Mac."
            return
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 60 else { message = "Enter a device name of up to 60 bytes."; return }
        resetConnection()
        pairing = true
        message = "Pairing with the Mac…"
        let socket = NWConnection(to: key.endpoint, using: key.parameters())
        connection = socket
        // RemoteSocket stops its timer after TLS. Bound the name write and
        // approval read as well, even if a half-open Mac never closes the link.
        pairingDeadline = scheduler.schedule(after: 120) { [weak self, weak socket] in
            guard let self, let socket, self.connection === socket, self.pairing else { return }
            self.resetConnection()
            self.message = "Pairing timed out. Request a new invitation on the Mac and try again."
        }
        startSocket(socket, { [weak self] socket in
            Task { @MainActor in
                guard let self, self.connection === socket else { return }
                do {
                    try await RemoteWire.write(name, on: socket)
                    guard self.connection === socket, self.active else { return }
                    self.message = "Approve this device in BitMatch Settings on the Mac."
                    let pair = try await RemoteWire.read(RemotePair.self, on: socket)
                    guard self.connection === socket, self.active, pair.key.bytes.count == 16 else { return }
                    try RemotePairStore.save([pair])
                    self.saved = pair
                    self.core = nil
                    self.message = ""
                    self.connect(pair)
                } catch {
                    guard self.connection === socket else { return }
                    self.resetConnection()
                    self.message = "Pairing did not finish. " + error.localizedDescription
                    SharedLogger.warning("Remote enrollment failed: " + String(describing: (error as NSError).domain) + " " + String((error as NSError).code))
                }
            }
        }, { [weak self, weak socket] error in
            guard let self, let socket, self.connection === socket else { return }
            self.resetConnection()
            self.message = "Pairing did not finish. " + error
        })
    }

    private func updatePath(_ path: NWPath?) {
        let types = path.map { RemotePathDiagnostic.interfaces(using: $0.usesInterfaceType) } ?? "unknown"
        guard types != networkPath.interfaces else { return }
        networkPath = MobileRemotePath(interfaces: types, revision: networkPath.revision &+ 1)
    }

    func forget() {
        do {
            try RemotePairStore.save([])
            resetConnection()
            saved = nil
            core = nil
            view = RemoteCoordinatorView()
            message = ""
        } catch { message = error.localizedDescription }
    }

    private func connect(_ pair: RemotePair, preferring route: MobileRemoteRoute = .wired) {
        // Keep the last failure in sight through each retry.
        resetConnection()
        retry = Task { [weak self, prepareSocket] in
            guard let (socket, selected) = try? await prepareSocket(route, pair.key) else { return }
            guard !Task.isCancelled, let self, self.active, self.saved == pair else {
                socket.cancel()
                return
            }
            self.retry = nil
            self.open(pair, socket: socket, route: selected)
        }
    }

    private func open(_ pair: RemotePair, socket: NWConnection, route: MobileRemoteRoute) {
        var connected = false
        connection = socket
        // RemoteSocket starts on the main queue. Discard late path changes
        // from the old socket after a reconnect.
        socket.pathUpdateHandler = { [weak self, weak socket] path in
            MainActor.assumeIsolated {
                guard let self, let socket, self.connection === socket else { return }
                self.updatePath(path)
            }
        }
        if route != .automatic {
            // A Bonjour result can advertise an interface that cannot reach
            // this Mac. Bound only the preference, never a live connection
            // or first-time pairing. Let Network choose the fallback.
            routeDeadline = scheduler.schedule(after: 2) { [weak self, weak socket] in
                guard let self, let socket, self.connection === socket, !connected,
                      self.active, self.saved == pair else { return }
                self.connect(pair, preferring: .automatic)
            }
        }
        startSocket(socket, { [weak self] socket in
            guard let self, self.connection === socket, self.active else { socket.cancel(); return }
            connected = true
            self.message = ""
            self.updatePath(socket.currentPath)
            self.routeDeadline?.cancel()
            self.routeDeadline = nil
            let link = NetworkRemoteLink(socket)
            if let core = self.core { core.replaceLink(link) }
            else { self.core = RemoteClientCore(view: self.view, link: link, client: pair.client) }
            self.core?.start()
        }, { [weak self, weak socket] error in
            guard let self, let socket, self.connection === socket else { return }
            let next = route.next(connected: connected)
            if !connected, route != .automatic {
                self.connect(pair, preferring: next)
                return
            }
            self.view.noteDisconnected()
            self.message = connected ? error
                : error + "\nIf this device was removed on the Mac, forget this Mac and pair again."
            self.retry = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard self.active, self.connection === socket, self.saved == pair else { return }
                self.connect(pair, preferring: next)
            }
        })
    }
}

import BitMatchEngine
import Combine
import Foundation
import Network

@MainActor
final class MacRemoteStation: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var pairs: [RemotePair] = []
    @Published private(set) var invitation: RemoteNetworkKey?
    @Published private(set) var connected: Set<ClientID> = []
    @Published private(set) var status = ""
    private let coordinator: SharedAppCoordinator
    private let volumes: MacVolumeAccessModel
    private let loadPairs: () throws -> [RemotePair]
    private let savePairs: ([RemotePair]) throws -> Void
    private let makeLink: (NWConnection) -> any RemoteLink
    private var state = RemoteHostState()
    private var core: RemoteHostCore?
    private var listeners: [String: NWListener] = [:]
    private var sockets: [ObjectIdentifier: (key: String, connection: NWConnection)] = [:]
    private var sessions: [ClientID: SessionID] = [:]
    private var expiry: Task<Void, Never>?
    private var expiresAt: ContinuousClock.Instant?
    @Published private(set) var requestedName: String?
    private var enrollment: NWConnection?
    private var attempts = 0
    private var subscriptions = Set<AnyCancellable>()
    private var backupIDs: [URL: String] = [:]
    private var generation = 0

    init(coordinator: SharedAppCoordinator, volumes: MacVolumeAccessModel,
         loadPairs: @escaping () throws -> [RemotePair] = RemotePairStore.load,
         savePairs: @escaping ([RemotePair]) throws -> Void = RemotePairStore.save,
         makeLink: @escaping (NWConnection) -> any RemoteLink = NetworkRemoteLink.init) {
        self.makeLink = makeLink
        self.loadPairs = loadPairs
        self.savePairs = savePairs
        self.coordinator = coordinator
        self.volumes = volumes
    }

    func enable(alias: String) {
        guard !enabled else { return }
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 60 else {
            status = "Enter a station name of up to 60 bytes."
            return
        }
        do {
            pairs = try loadPairs()
            let directory = coordinator.transferJournal.fileURL.deletingLastPathComponent()
                .appendingPathComponent("Remote", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = try RemoteAdmissionStore(fileURL: directory.appendingPathComponent("commands.json"))
            let identifier = coordinator.defaults.string(forKey: "BitMatchRemoteHostID").flatMap(UUID.init(uuidString:)) ?? UUID()
            coordinator.defaults.set(identifier.uuidString, forKey: "BitMatchRemoteHostID")
            let state = RemoteHostState(id: HostID(identifier))
            self.state = state
            let builder = RemoteSnapshotBuilder(surface: coordinator, host: state, hostName: name, session: SessionID())
            core = RemoteHostCore(surface: coordinator, host: state, admission: store, hostName: name) { record, media in
                let claim = builder.snapshot(now: Date()).safetyClaim
                return claim?.recordID == record && claim?.media == media && claim?.isSafeToErase == true
            }
            core?.reconcilePendingAtLaunch { _, _ in nil }
            enabled = true
            status = ""
            observeStation()
            for pair in pairs { try listen(key: pair.key, paired: pair) }
            coordinator.defaults.set(true, forKey: "BitMatchRemoteEnabled")
            coordinator.defaults.set(name, forKey: "BitMatchStationAlias")
        } catch { disable(); status = error.localizedDescription }
    }

    func disable() {
        coordinator.defaults.set(false, forKey: "BitMatchRemoteEnabled")
        enabled = false
        endInvitation()
        subscriptions.removeAll()
        listeners.values.forEach { $0.cancel() }
        listeners.removeAll()
        sockets.values.forEach { $0.connection.cancel() }
        sockets.removeAll()
        for session in sessions.values { core?.detach(session: session, revoked: true) }
        sessions.removeAll()
        connected.removeAll()
        core = nil
        backupIDs.removeAll()
        status = ""
    }

    func invite() {
        guard enabled, pairs.count < 12 else { status = "Remove a paired device before adding another."; return }
        endInvitation()
        let key = RemoteNetworkKey()
        do {
            try listen(key: key, paired: nil)
            attempts = 0
            invitation = key
            expiresAt = .now + .seconds(120)
            expiry = Task {
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                endInvitation()
            }
        } catch { status = error.localizedDescription }
    }

    func revoke(_ pair: RemotePair) {
        do {
            let remaining = pairs.filter { $0.client != pair.client }
            try savePairs(remaining)
            pairs = remaining
            close(key: pair.key)
            if let session = sessions.removeValue(forKey: pair.client) { core?.detach(session: session, revoked: true) }
            connected.remove(pair.client)
        } catch { status = error.localizedDescription }
    }

    private func close(key: RemoteNetworkKey) {
        listeners.removeValue(forKey: key.name)?.cancel()
        for socket in sockets.values where socket.key == key.name { socket.connection.cancel() }
    }

    func endInvitation() {
        expiry?.cancel()
        expiry = nil
        expiresAt = nil
        requestedName = nil
        enrollment = nil
        if let invitation { close(key: invitation) }
        invitation = nil
    }

    private func listen(key: RemoteNetworkKey, paired: RemotePair?) throws {
        let listener = try NWListener(using: key.parameters())
        listener.service = NWListener.Service(name: key.name, type: RemoteNetworkKey.service)
        listeners[key.name] = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listeners[key.name] === listener else { return }
                switch state {
                case .failed(let error), .waiting(let error):
                    self.status = "Remote needs local network access. " + error.localizedDescription
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listeners[key.name] === listener,
                      self.sockets.count < 24 else { connection.cancel(); return }
                if paired == nil {
                    self.attempts += 1
                    guard self.attempts <= 5 else { self.endInvitation(); connection.cancel(); return }
                }
                self.accept(connection, key: key, paired: paired)
            }
        }
        listener.start(queue: .main)
    }

    private func accept(_ connection: NWConnection, key: RemoteNetworkKey, paired: RemotePair?) {
        let id = ObjectIdentifier(connection)
        let session = SessionID()
        sockets[id] = (key.name, connection)
        RemoteSocket.start(connection) { [weak self] connection in
            guard let self, self.enabled, self.listeners[key.name] != nil else { connection.cancel(); return }
            if let paired, self.pairs.contains(paired) {
                if let old = self.sessions[paired.client] { self.core?.detach(session: old) }
                self.sessions[paired.client] = session
                self.connected.insert(paired.client)
                self.core?.attach(self.makeLink(connection), session: session, authenticatedClient: paired.client)
            } else if paired == nil, self.invitation == key {
                Task { await self.enroll(connection, key: key) }
            } else { connection.cancel() }
        } onEnd: { [weak self] _ in
            guard let self else { return }
            self.sockets[id] = nil
            if self.enrollment === connection { self.endInvitation() }
            if let paired, self.sessions[paired.client] == session {
                self.sessions[paired.client] = nil
                self.connected.remove(paired.client)
                self.core?.detach(session: session)
            }
        }
    }

    private func enroll(_ connection: NWConnection, key: RemoteNetworkKey) async {
        do {
            let name = try await RemoteWire.read(String.self, on: connection)
            guard invitation == key, let expiresAt, ContinuousClock.now < expiresAt,
                  !name.isEmpty, name.utf8.count <= 60 else { connection.cancel(); return }
            guard enrollment == nil else { connection.cancel(); return }
            enrollment = connection
            requestedName = name
            // After the name, the controller only waits for approval. Keep a
            // read outstanding so a cancelled controller's EOF withdraws its
            // request. Extra client data is also invalid at this stage.
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] _, _, _, _ in
                MainActor.assumeIsolated {
                    guard let self, let connection, self.invitation == key,
                          self.enrollment === connection else { return }
                    self.endInvitation()
                }
            }
        } catch {
            connection.cancel()
            guard invitation == key else { return }
            status = "Pairing did not finish. " + error.localizedDescription
        }
    }

    func approve() {
        guard let connection = enrollment, let name = requestedName, let expiresAt,
              ContinuousClock.now < expiresAt else { endInvitation(); return }
        sockets.removeValue(forKey: ObjectIdentifier(connection))
        endInvitation()
        let pair = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: name)
        do {
            try savePairs(pairs + [pair])
            pairs.append(pair)
            try listen(key: pair.key, paired: pair)
            Task {
                defer { connection.cancel() }
                do { try await RemoteWire.write(pair, on: connection) }
                catch { status = "The device lost the pairing reply. Revoke it and pair again." }
            }
        } catch { connection.cancel(); status = error.localizedDescription }
    }

    private func observeStation() {
        volumes.$detectedCameraCards.sink { [weak self] cards in self?.register(cards) }.store(in: &subscriptions)
        volumes.$detectedBackupDrives.combineLatest(coordinator.$destinationURLs)
            .sink { [weak self] drives, selected in self?.register(drives, selected: selected) }.store(in: &subscriptions)
        coordinator.liveProgress.$progress
            .map { [weak self] progress -> RemoteProgressSample? in
                guard let progress, let id = self?.coordinator.stateService.currentOperationId else { return nil }
                return RemoteProgressSample(operationID: id, hostTime: Date(), progress: progress)
            }
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] sample in
                guard let self, var sample, !self.connected.isEmpty,
                      self.coordinator.stateService.currentOperationId == sample.operationID else { return }
                let display = TransferProgressPresentation.make(coordinator: self.coordinator)
                sample.display = RemoteProgressDisplay(title: display.displayHeading, fraction: display.fraction,
                    speed: display.speed, timeRemaining: display.timeRemaining, issue: display.issueLine,
                    destinations: display.destinations.map { [$0.name, $0.stateLabel, $0.countText].compactMap { $0 }.joined(separator: " · ") })
                self.core?.publishProgress(sample)
            }.store(in: &subscriptions)
    }

    private func register(_ cards: [VolumeMonitorService.DetectedVolume]) {
        let ids = Set(cards.map { $0.id.uuidString })
        for id in state.cards.keys where !ids.contains(id) { state.removeCard(id: id) }
        for card in cards where state.cards[card.id.uuidString] == nil {
            generation += 1
            let media = MediaIncarnation(volumeIdentity: card.volumeUUID ?? card.id.uuidString, mountGeneration: generation)
            state.registerCard(RemoteCardSummary(id: card.id.uuidString, name: card.name,
                capacityBytes: card.capacity, detectedCamera: card.cameraInfo, hasAccess: true, media: media),
                url: card.url, registeredAt: Date())
        }
    }

    private func register(_ drives: [VolumeMonitorService.DetectedVolume], selected: [URL]) {
        let urls = Set(selected + drives.map(\.url))
        for (url, id) in backupIDs where !urls.contains(url) { state.removeBackup(id: id); backupIDs[url] = nil }
        for url in urls {
            let drive = drives.first { $0.url == url }
            let id = drive?.id.uuidString ?? backupIDs[url] ?? UUID().uuidString
            if let old = backupIDs[url], old != id { state.removeBackup(id: old) }
            backupIDs[url] = id
            let backup = RemoteBackupSummary(id: id, name: drive?.name ?? url.lastPathComponent,
                freeBytes: drive?.available, policyVerdict: "Checked on the Mac when selected")
            if state.backups[id] != backup { state.registerBackup(backup, url: url) }
        }
    }
}

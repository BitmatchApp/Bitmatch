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
    /// The Mac's own folders that paired devices may look through.
    let sharedFolders: MacRemoteFolders
    let browser: RemoteFolderBrowser
    /// Off unless chosen: an idle Mac that sleeps cannot be reached.
    @Published var keepsAwake: Bool {
        didSet {
            coordinator.defaults.set(keepsAwake, forKey: "BitMatchRemoteKeepsAwake")
            updateKeepAwake()
        }
    }
    private let sleepPreventer: any TransferSleepPreventing
    private var awake: TransferKeepAwake?
    private let coordinator: SharedAppCoordinator
    private let volumes: MacVolumeAccessModel
    private let loadPairs: () throws -> [RemotePair]
    private let savePairs: ([RemotePair]) throws -> Void
    private let makeLink: (NWConnection) -> any RemoteLink
    private(set) var state = RemoteHostState()
    private var core: RemoteHostCore?
    private enum ListenerIssue { case permission, waiting, retrying }
    @Published private var listenerIssues: [String: ListenerIssue] = [:]
    var networkMessage: String? {
        if listenerIssues.values.contains(.permission) { return Self.needsPermission }
        if listenerIssues.values.contains(.retrying) { return "Remote is restarting. Paired devices will try to reconnect." }
        return listenerIssues.isEmpty ? nil : Self.waitsForNetwork
    }
    /// What keeps devices from using the code. The connections of devices that
    /// are already paired say nothing about it.
    var invitationMessage: String? {
        switch invitation.flatMap({ listenerIssues[$0.name] }) {
        case .permission: Self.needsPermission
        case .waiting: Self.waitsForNetwork
        case .retrying: SettingsText.codeNotReady
        case nil: nil
        }
    }
    private static let needsPermission = "Allow BitMatch in System Settings → Privacy & Security → Local Network on this Mac."
    private static let waitsForNetwork = "Waiting for a local network. Check the network connection on this Mac."
    private let retryScheduler: any RemoteScheduler
    private let makeListener: (NWParameters) throws -> NWListener
    private let startListener: (NWListener) -> Void
    private var retries: [String: (ticket: UUID, action: RemoteScheduledAction)] = [:]
    private var retryDelays: [String: TimeInterval] = [:]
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
         retryScheduler: any RemoteScheduler = RemoteTaskScheduler(),
         sleepPreventer: any TransferSleepPreventing = ProcessInfoSleepPreventer(),
         makeListener: @escaping (NWParameters) throws -> NWListener = { try NWListener(using: $0) },
         startListener: @escaping (NWListener) -> Void = { $0.start(queue: .main) },
         makeLink: @escaping (NWConnection) -> any RemoteLink = NetworkRemoteLink.init) {
        self.retryScheduler = retryScheduler
        self.makeListener = makeListener
        self.startListener = startListener
        self.makeLink = makeLink
        self.loadPairs = loadPairs
        self.savePairs = savePairs
        self.coordinator = coordinator
        self.volumes = volumes
        self.sleepPreventer = sleepPreventer
        keepsAwake = coordinator.defaults.bool(forKey: "BitMatchRemoteKeepsAwake")
        sharedFolders = MacRemoteFolders(defaults: coordinator.defaults,
            worker: DriveAccessWorker(maxConcurrent: 3, maxQueued: 12, useBlockingThreads: true))
        browser = RemoteFolderBrowser(identity: VolumeMonitorService.selectionIdentity)
    }

    private func updateKeepAwake() {
        guard enabled, keepsAwake else {
            awake?.release()
            awake = nil
            return
        }
        guard awake == nil else { return }
        awake = TransferKeepAwake(preventer: sleepPreventer, reason: "Remote control is on")
    }

    func enable(alias: String) {
        guard !enabled else { return }
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { status = "Enter a name for this Mac first."; return }
        guard name.utf8.count <= 60 else { status = "That name is too long. Use a shorter one."; return }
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
            core = RemoteHostCore(surface: coordinator, host: state, admission: store, hostName: name, folders: browser) { record, media in
                let claim = builder.snapshot(now: Date()).safetyClaim
                return claim?.recordID == record && claim?.media == media && claim?.isSafeToErase == true
            }
            core?.reconcilePendingAtLaunch { _, _ in nil }
            enabled = true
            status = ""
            observeStation()
            updateKeepAwake()
            Task { await sharedFolders.load() }
            for pair in pairs { listen(key: pair.key, paired: pair) }
            coordinator.defaults.set(true, forKey: "BitMatchRemoteEnabled")
            coordinator.defaults.set(name, forKey: "BitMatchStationAlias")
        } catch { disable(); status = error.localizedDescription }
    }

    func disable() {
        coordinator.defaults.set(false, forKey: "BitMatchRemoteEnabled")
        enabled = false
        updateKeepAwake()
        endInvitation()
        subscriptions.removeAll()
        retries.values.forEach { $0.action.cancel() }
        retries.removeAll()
        retryDelays.removeAll()
        listenerIssues.removeAll()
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
        status = ""
        let key = RemoteNetworkKey()
        attempts = 0
        invitation = key
        expiresAt = .now + .seconds(120)
        expiry = Task {
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            endInvitation()
        }
        listen(key: key, paired: nil)
    }

    func revoke(_ pair: RemotePair) {
        do {
            let remaining = pairs.filter { $0.client != pair.client }
            try savePairs(remaining)
            pairs = remaining
            close(key: pair.key)
            if let session = sessions.removeValue(forKey: pair.client) { core?.detach(session: session, revoked: true) }
            connected.remove(pair.client)
            status = ""
        } catch { status = error.localizedDescription }
    }

    private func close(key: RemoteNetworkKey) {
        retries.removeValue(forKey: key.name)?.action.cancel()
        retryDelays[key.name] = nil
        listenerIssues[key.name] = nil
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

    // A waiting listener can become ready on its own. A failed one is
    // terminal. Replace only that advertisement and leave live copies,
    // existing sockets and the original invitation expiry alone.
    private func retryListener(key: RemoteNetworkKey, paired: RemotePair?) {
        let name = key.name
        guard retries[name] == nil else { return }
        let delay = retryDelays[name] ?? 3
        retryDelays[name] = min(30, delay * 2)
        let ticket = UUID()
        let action = retryScheduler.schedule(after: delay) { [weak self] in
            guard let self, self.enabled, self.retries[name]?.ticket == ticket else { return }
            self.retries[name] = nil
            if let paired {
                guard self.pairs.contains(paired) else { return }
            } else {
                guard self.invitation == key, let expires = self.expiresAt, ContinuousClock.now < expires else { return }
            }
            self.listen(key: key, paired: paired)
        }
        retries[name] = (ticket, action)
    }

    // A transient creation failure is equivalent to a failed listener.
    // It must not disable other pairings or interrupt an approval reply
    // after the new key is already saved.
    private func listenerFailed(_ error: Error, key: RemoteNetworkKey, paired: RemotePair?) {
        let denied = (error as? NWError).map { RemoteSocket.needsLocalNetworkAccess($0) } ?? false
        listenerIssues[key.name] = denied ? .permission : .retrying
        retryListener(key: key, paired: paired)
    }

    private func listen(key: RemoteNetworkKey, paired: RemotePair?) {
        let listener: NWListener
        do {
            listener = try makeListener(key.parameters())
        } catch {
            listenerFailed(error, key: key, paired: paired)
            return
        }
        listener.service = NWListener.Service(name: key.name, type: RemoteNetworkKey.service)
        listeners[key.name] = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listeners[key.name] === listener else { return }
                switch state {
                case .ready:
                    self.retryDelays[key.name] = nil
                    self.listenerIssues[key.name] = nil
                case .waiting(let error):
                    self.listenerIssues[key.name] = RemoteSocket.needsLocalNetworkAccess(error) ? .permission : .waiting
                case .failed(let error):
                    self.listeners[key.name] = nil
                    listener.cancel()
                    self.listenerFailed(error, key: key, paired: paired)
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
        startListener(listener)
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
            listen(key: pair.key, paired: pair)
            Task {
                defer { connection.cancel() }
                do { try await RemoteWire.write(pair, on: connection) }
                catch { status = "The device didn’t get the answer. Remove it and pair again." }
            }
        } catch { connection.cancel(); status = error.localizedDescription }
    }

    private func observeStation() {
        volumes.$detectedCameraCards.sink { [weak self] cards in self?.register(cards) }.store(in: &subscriptions)
        volumes.$detectedBackupDrives.combineLatest(coordinator.$destinationURLs, sharedFolders.$folders)
            .sink { [weak self] drives, selected, shared in self?.register(drives, selected: selected, shared: shared) }.store(in: &subscriptions)
        volumes.volumeMonitor.$connectedVolumes
            .combineLatest(volumes.$needsDriveAccess, sharedFolders.$folders)
            .sink { [weak self] drives, needsAccess, shared in
                guard let self else { return }
                if browser.setRoots(Self.roots(drives: needsAccess ? [] : drives, shared: shared),
                                    needsDriveAccess: needsAccess) { state.folderListChanged() }
            }.store(in: &subscriptions)
        // A shared folder can be on a drive that was just connected.
        volumes.volumeMonitor.$connectedVolumes.map { $0.map(\.url) }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in Task { await self?.sharedFolders.load() } }.store(in: &subscriptions)
        // A blocked call sends no progress ticks. Refresh on the quiet
        // deadline, pause/resume and reconnect even if no new bytes arrive.
        coordinator.liveProgress.$progress
            .combineLatest(coordinator.liveProgress.$waitingForProgress, coordinator.operationStatePublisher, $connected)
            .map { [weak self] progress, _, _, clients -> RemoteProgressSample? in
                guard !clients.isEmpty else { return nil }
                guard let progress, let id = self?.coordinator.stateService.currentOperationId else { return nil }
                return RemoteProgressSample(operationID: id, hostTime: Date(), progress: progress)
            }
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] sample in
                guard let self, var sample, !self.connected.isEmpty,
                      self.coordinator.stateService.currentOperationId == sample.operationID else { return }
                let display = TransferProgressPresentation.make(coordinator: self.coordinator)
                sample.display = Self.remoteProgressDisplay(display)
                self.core?.publishProgress(sample)
            }.store(in: &subscriptions)
    }

    static func roots(drives: [ConnectedDrivesPresentation.Volume], shared: [MacRemoteFolders.Shared]) -> [RemoteFolderRoot] {
        let shares: [(name: String, url: URL)] = shared.compactMap { folder in folder.url.map { (folder.name, $0) } }
        // The Mac mounts a second "Untitled" as "Untitled 1", which can be
        // another card's own name. Mounted names never repeat, so with any
        // repeat every drive goes by its mounted name.
        let repeats = Set(drives.map(\.name)).count < drives.count
        return drives.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { drive in
            RemoteFolderRoot(kind: .drive, name: repeats ? drive.url.lastPathComponent : drive.name, url: drive.url,
                                    freeBytes: drive.freeBytes, totalBytes: drive.totalBytes,
                                    isCard: drive.cameraName != nil, volumeID: drive.volumeID)
        } + shares.map { share in
            RemoteFolderRoot(kind: .shared, name: distinctName(of: share, among: shares), url: share.url)
        }
    }

    /// Adds as many enclosing folders as it takes to tell two apart.
    private static func distinctName(of share: (name: String, url: URL), among all: [(name: String, url: URL)]) -> String {
        let same = all.filter { $0.name == share.name && $0.url != share.url }.map { Array($0.url.pathComponents.dropLast()) }
        guard !same.isEmpty else { return share.name }
        let parents = Array(share.url.pathComponents.dropLast())
        let depth = (1...max(1, parents.count)).first { depth in
            same.allSatisfy { $0.suffix(depth) != parents.suffix(depth) }
        } ?? parents.count
        return "\(share.name) (in \(parents.suffix(depth).filter { $0 != "/" }.joined(separator: " › ")))"
    }

    static func remoteProgressDisplay(_ display: TransferProgressPresentation) -> RemoteProgressDisplay {
        let notices = [display.waitingForProgress ? display.detail : nil, display.issueLine].compactMap { $0 }
        return RemoteProgressDisplay(title: display.displayHeading, fraction: display.fraction,
            speed: display.speed, timeRemaining: display.timeRemaining,
            issue: notices.isEmpty ? nil : notices.joined(separator: "\n"),
            destinations: display.destinations.map { [$0.name, $0.stateLabel, $0.countText].compactMap { $0 }.joined(separator: " · ") })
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

    /// A folder on an external drive leaves the list with its drive. Judge by
    /// the detected drives, so this never touches a volume.
    static func staysOffered(_ folder: URL, drives: [URL]) -> Bool {
        let path = folder.standardizedFileURL.path
        guard path.hasPrefix("/Volumes/") else { return true }
        return drives.contains { path.hasPrefix($0.standardizedFileURL.path + "/") }
    }

    /// The paired device sees no paths, so an unselected folder cannot be told
    /// apart from another backup with the same name on the same drive.
    static func isAmbiguous(_ folder: URL, among backups: [(name: String, url: URL)]) -> Bool {
        let drive = DestinationVolumeLabel.mountedVolumeName(for: folder)
        return backups.contains {
            $0.url != folder && $0.name == folder.lastPathComponent
                && DestinationVolumeLabel.mountedVolumeName(for: $0.url) == drive
        }
    }

    private func register(_ drives: [VolumeMonitorService.DetectedVolume], selected: [URL], shared: [MacRemoteFolders.Shared]) {
        let current = selected + drives.map(\.url)
        let currentPaths = Set(current.map { $0.standardizedFileURL.path })
        // Keep an unselected folder under the same ID, so the paired device
        // can select it again.
        let unselected = backupIDs.keys.filter {
            !currentPaths.contains($0.standardizedFileURL.path) && Self.staysOffered($0, drives: drives.map(\.url))
                && !sharedFolders.stoppedSharing($0, shared: shared)
        }
        let candidates = (current + unselected).map { url in
            (name: drives.first { $0.url == url }?.name ?? url.lastPathComponent, url: url)
        }
        let urls = Set(current + unselected.filter { !Self.isAmbiguous($0, among: candidates) })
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

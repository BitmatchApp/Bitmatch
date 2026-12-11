import BitMatchEngine
import Foundation
import Network

@MainActor
final class MobileRemoteSession: ObservableObject {
    // The presenting screen keeps this session across closing and reopening
    // Remote. Pending Start requests belong only to the original pairing.
    private(set) var view = RemoteCoordinatorView()
    @Published private(set) var saved: RemotePair?
    @Published private(set) var message = ""
    @Published private(set) var pairing = false
    private var connection: NWConnection?
    private var retry: Task<Void, Never>?
    private var core: RemoteClientCore?
    private var active = false

    func resume() {
        guard !active else { return }
        active = true
        do {
            let restored = try RemotePairStore.load().first
            if restored != saved {
                core = nil
                view = RemoteCoordinatorView()
                saved = restored
            }
            if let saved { connect(saved) }
        } catch { message = error.localizedDescription }
    }

    func suspend() {
        active = false
        resetConnection()
        view.noteBackgrounded()
    }

    private func resetConnection() {
        retry?.cancel()
        retry = nil
        let previous = connection
        connection = nil
        previous?.cancel()
        core?.stop()
        view.noteDisconnected()
        pairing = false
    }

    func pair(code: String, name: String) {
        guard active, let key = RemoteNetworkKey(code: code) else {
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
        RemoteSocket.start(socket) { [weak self] socket in
            Task { @MainActor in
                guard let self, self.connection === socket else { return }
                do {
                    try await RemoteWire.write(name, on: socket)
                    self.message = "Approve this device in BitMatch Settings on the Mac."
                    let pair = try await RemoteWire.read(RemotePair.self, on: socket)
                    guard self.connection === socket, self.active, pair.key.bytes.count == 16 else { return }
                    try RemotePairStore.save([pair])
                    self.saved = pair
                    self.core = nil
                    self.connect(pair)
                } catch {
                    guard self.connection === socket else { return }
                    self.resetConnection()
                    self.message = "Pairing did not finish. " + error.localizedDescription
                    SharedLogger.warning("Remote enrollment failed: " + String(describing: (error as NSError).domain) + " " + String((error as NSError).code))
                }
            }
        } onEnd: { [weak self, weak socket] error in
            guard let self, let socket, self.connection === socket else { return }
            self.pairing = false
            self.message = error
        }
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

    private func connect(_ pair: RemotePair) {
        resetConnection()
        message = ""
        let socket = NWConnection(to: pair.key.endpoint, using: pair.key.parameters())
        connection = socket
        RemoteSocket.start(socket) { [weak self] socket in
            guard let self, self.connection === socket, self.active else { socket.cancel(); return }
            let link = NetworkRemoteLink(socket)
            if let core = self.core { core.replaceLink(link) }
            else { self.core = RemoteClientCore(view: self.view, link: link, client: pair.client) }
            self.core?.start()
        } onEnd: { [weak self, weak socket] error in
            guard let self, let socket, self.connection === socket else { return }
            self.view.noteDisconnected()
            self.message = error
            self.retry = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard self.active, self.connection === socket, self.saved == pair else { return }
                self.connect(pair)
            }
        }
    }
}

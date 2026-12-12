import dnssd
import Foundation
import Network
import Security

/// Use the connection only after the platform negotiated the PSK suite.
/// The deadline covers discovery, permission prompts and the TLS handshake.
@MainActor
enum RemoteSocket {
    static func needsLocalNetworkAccess(_ error: NWError, reason: NWPath.UnsatisfiedReason? = nil) -> Bool {
        if reason == .localNetworkDenied { return true }
        if case .dns(let code) = error { return Int(code) == kDNSServiceErr_PolicyDenied }
        return false
    }

    private static var accessMessage: String {
        #if os(macOS)
        "In System Settings → Privacy & Security → Local Network, allow BitMatch on this Mac."
        #else
        "On this device, open Settings → Privacy & Security → Local Network and allow BitMatch."
        #endif
    }

    static func start(_ connection: NWConnection,
                      onReady: @escaping @MainActor (NWConnection) -> Void,
                      onEnd: @escaping @MainActor (String) -> Void) {
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            connection.cancel()
        }
        var ready: (@MainActor (NWConnection) -> Void)? = onReady
        var end: (@MainActor (String) -> Void)? = onEnd
        var waitingForPermission = false
        connection.stateUpdateHandler = { [weak connection] state in
            MainActor.assumeIsolated {
                guard let connection else { return }
                switch state {
                case .waiting(let error):
                    // The first system prompt may still be open. Keep waiting
                    // for ready and offer guidance only if the attempt ends.
                    waitingForPermission = needsLocalNetworkAccess(error, reason: connection.currentPath?.unsatisfiedReason)
                case .ready:
                    waitingForPermission = false
                    deadline.cancel()
                    guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                          sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata)
                            == RemoteNetworkKey.cipherSuite else { connection.cancel(); return }
                    ready?(connection)
                    ready = nil
                case .failed(let error):
                    deadline.cancel()
                    ready = nil
                    connection.cancel()
                    let denied = waitingForPermission || needsLocalNetworkAccess(error, reason: connection.currentPath?.unsatisfiedReason)
                    end?(denied ? accessMessage : error.localizedDescription)
                    end = nil
                case .cancelled:
                    deadline.cancel()
                    ready = nil
                    end?(waitingForPermission ? accessMessage : "Connection ended. Check that Remote is enabled on the Mac and Local Network access is allowed.")
                    end = nil
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }
}

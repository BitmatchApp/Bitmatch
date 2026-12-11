import Foundation
import Network
import Security

/// Use the connection only after the platform negotiated the PSK suite.
/// The deadline covers discovery, permission prompts and the TLS handshake.
@MainActor
enum RemoteSocket {
    static func start(_ connection: NWConnection,
                      onReady: @escaping @MainActor (NWConnection) -> Void,
                      onEnd: @escaping @MainActor (String) -> Void) {
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            connection.cancel()
        }
        var ready: (@MainActor (NWConnection) -> Void)? = onReady
        var end: (@MainActor (String) -> Void)? = onEnd
        connection.stateUpdateHandler = { [weak connection] state in
            MainActor.assumeIsolated {
                guard let connection else { return }
                switch state {
                case .ready:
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
                    end?(error.localizedDescription)
                    end = nil
                case .cancelled:
                    deadline.cancel()
                    ready = nil
                    end?("Connection ended. Check that Remote is enabled on the Mac and Local Network access is allowed.")
                    end = nil
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }
}

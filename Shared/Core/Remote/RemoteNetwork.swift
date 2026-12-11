import CryptoKit
import Foundation
import Network
#if DEBUG
import OSLog
#endif
import Security
import BitMatchEngine

/// Each invitation and each paired device gets its own random TLS key and
/// Bonjour endpoint. Only the fingerprint is advertised. An invitation
/// authenticates enrollment only, and never authenticates a command.
struct RemoteNetworkKey: Codable, Equatable, Sendable {
    let bytes: Data

    init() {
        bytes = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }

    init?(code: String) {
        let hex = code.filter { !$0.isWhitespace && $0 != "-" }
        guard hex.utf8.count == 32, hex.allSatisfy(\.isHexDigit) else { return nil }
        var result = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<end], radix: 16) else { return nil }
            result.append(byte)
            index = end
        }
        bytes = result
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let data = try container.decode(Data.self, forKey: .bytes)
        guard data.count == 16 else {
            throw DecodingError.dataCorruptedError(forKey: .bytes, in: container, debugDescription: "Invalid pairing key.")
        }
        bytes = data
    }

    var code: String { bytes.map { String(format: "%02X", $0) }.joined() }
    var name: String {
        "BitMatch-" + SHA256.hash(data: bytes).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    static let cipherSuite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!
    static let service = "_bitmatch._tcp"
    var endpoint: NWEndpoint { .service(name: name, type: Self.service, domain: "local.", interface: nil) }

    func parameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(name.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, Self.cipherSuite)
        let parameters = NWParameters(tls: tls)
        parameters.includePeerToPeer = true
        return parameters
    }
}

struct RemotePair: Codable, Equatable, Sendable {
    let client: ClientID
    let key: RemoteNetworkKey
    let name: String
}

/// Keychain holds the complete set atomically. Secrets stay on this device.
enum RemotePairStore {
    static func load() throws -> [RemotePair] {
        var query = base
        query[kSecReturnData] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return [] }
        try check(status)
        guard let data = item as? Data else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode([RemotePair].self, from: data)
    }

    static func save(_ pairs: [RemotePair]) throws {
        let data = try JSONEncoder().encode(pairs)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = base
            item[kSecValueData] = data
            #if os(iOS)
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            #endif
            try check(SecItemAdd(item as CFDictionary, nil))
        } else { try check(status) }
    }

    private static var base: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "BitMatch.Remote.v1",
         kSecAttrAccount: "paired-devices"]
    }
    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

enum RemoteWireError: LocalizedError {
    case disconnected, invalidFrame
    var errorDescription: String? {
        switch self {
        case .disconnected: "The connection to BitMatch ended."
        case .invalidFrame: "The other device sent an unsupported Remote message."
        }
    }
}

/// All frame reads are serialized by the owner. Bound before allocating,
/// and reject truncated messages. TLS authenticates the complete channel.
enum RemoteWire {
    static let maximumFrame = 1_048_576
    static func read<T: Decodable>(_ type: T.Type, on connection: NWConnection) async throws -> T {
        let header = try await readBytes(4, on: connection)
        let size = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...maximumFrame).contains(size) else { throw RemoteWireError.invalidFrame }
        return try JSONDecoder().decode(type, from: try await readBytes(size, on: connection))
    }

    private static func readBytes(_ count: Int, on connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: RemoteWireError.disconnected) }
            }
        }
    }

    static func write<T: Encodable>(_ value: T, on connection: NWConnection) async throws {
        let body = try JSONEncoder().encode(value)
        guard body.count <= maximumFrame else { throw RemoteWireError.invalidFrame }
        var length = UInt32(body.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }
}

#if DEBUG
/// The path can include several eligible interfaces or a tunnel. Record only
/// the types at receipt, never an endpoint, interface name or pairing data.
enum RemotePathDiagnostic {
    private static let log = Logger(subsystem: "com.bitmatch.app", category: "RemotePath")

    static func interfaces(using uses: (NWInterface.InterfaceType) -> Bool) -> String {
        let types: [(NWInterface.InterfaceType, String)] = [
            (.wifi, "wifi"), (.wiredEthernet, "ethernet"), (.cellular, "cellular"),
            (.loopback, "loopback"), (.other, "other")
        ]
        let matches = types.compactMap { uses($0.0) ? $0.1 : nil }
        return matches.isEmpty ? "unknown" : matches.joined(separator: ",")
    }

    static func received(_ envelope: RemoteEnvelope, on connection: NWConnection) {
        let event: String
        switch envelope.message {
        case .snapshot: event = "snapshot"
        case .command: event = "command"
        case .outcome: event = "reply"
        default: return
        }
        let types = connection.currentPath.map { interfaces(using: $0.usesInterfaceType) } ?? "unknown"
        log.notice("received=\(event, privacy: .public) interfaces=\(types, privacy: .public)")
    }
}
#endif

final class NetworkRemoteLink: RemoteLink {
    let incoming: AsyncStream<RemoteEnvelope>
    private let output: AsyncStream<RemoteEnvelope>.Continuation
    private let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
        (incoming, output) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(32))
        Task { [connection, output] in
            defer { output.finish(); connection.cancel() }
            do {
                while true {
                    let message = try await RemoteWire.read(RemoteEnvelope.self, on: connection)
                    #if DEBUG
                    RemotePathDiagnostic.received(message, on: connection)
                    #endif
                    guard case .enqueued = output.yield(message) else { return }
                }
            } catch { return }
        }
    }

    func send(_ envelope: RemoteEnvelope) async throws {
        try await withTaskCancellationHandler {
            try await RemoteWire.write(envelope, on: connection)
        } onCancel: { self.close() }
    }

    func close() { output.finish(); connection.cancel() }
}

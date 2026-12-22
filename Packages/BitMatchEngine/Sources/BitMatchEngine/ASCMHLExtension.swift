import CryptoKit
import Darwin
import Foundation

/// BitMatch adds its own entry to the copy of a card's ASC MHL chain, so the
/// backup's chain is longer than the card's. The entry goes in just before the
/// closing tag and nothing else changes: taking it out gives back the card's
/// exact file. Every later check of that file uses this one rule.
public enum ASCMHLExtension {
    private static let closing = Data("</ascmhldirectory>".utf8)

    static func isChain(_ relativePath: String) -> Bool {
        relativePath == "ascmhl/ascmhl_chain.xml" || relativePath.hasSuffix("/ascmhl/ascmhl_chain.xml")
    }

    /// Nil when the chain is written in a form this cannot add to exactly.
    static func adding(_ name: String, c4: String, to chain: Data) -> Data? {
        guard let items = try? ASCMHLChainValidator.items(in: chain), !items.isEmpty,
              items.count < ASCMHLChainValidator.maxGenerations,
              let end = chain.range(of: closing, options: .backwards)?.lowerBound else { return nil }
        let entry = "  <hashlist sequencenr=\"\(items.count + 1)\"><path>\(name)</path><c4>\(c4)</c4></hashlist>\n"
        let extended = chain[..<end] + Data(entry.utf8) + chain[end...]
        guard extended.count <= ASCMHLChainValidator.maxChainBytes,
              original(in: extended, size: Int64(chain.count), sha256: hex(SHA256.hash(data: chain))) == chain else { return nil }
        return extended
    }

    /// The card's own chain, if `extended` is exactly that file with later
    /// entries added. Anything else returns nil and stays a difference.
    static func original(in extended: Data, size: Int64, sha256: String) -> Data? {
        guard size > 0, extended.count > size, extended.count <= ASCMHLChainValidator.maxChainBytes,
              let end = extended.range(of: closing, options: .backwards)?.lowerBound else { return nil }
        let tail = extended[end...]
        let kept = Int(size) - tail.count
        guard kept > 0, extended.startIndex + kept < end else { return nil }
        let original = Data(extended.prefix(kept) + tail)
        guard hex(SHA256.hash(data: original)) == sha256.lowercased(),
              let before = try? ASCMHLChainValidator.items(in: original),
              let after = try? ASCMHLChainValidator.items(in: extended),
              !before.isEmpty, before.count < after.count, Array(after.prefix(before.count)) == before,
              after.enumerated().allSatisfy({ $1.sequence == $0 + 1 }) else { return nil }
        return original
    }

    /// The card's own chain from a backup's longer one, for a later check or
    /// upload that only knows the card's size and checksum. Nil for any other
    /// file, and whenever the two do not agree exactly.
    public static func original(at url: URL, relativePath: String, size: Int64, sha256: String) throws -> Data? {
        guard isChain(relativePath) else { return nil }
        let file = try ClassicMHLFile(url: url)
        guard file.identity.size > size else { return nil }
        let bytes = try file.boundedData(maxBytes: ASCMHLChainValidator.maxChainBytes)
        return original(in: bytes, size: size, sha256: sha256)
    }

    /// Reads a small open file whole. Nil when it is too large to be a chain.
    static func bytes(_ handle: FileHandle, size: Int64) throws -> Data? {
        guard size >= 0, size <= ASCMHLChainValidator.maxChainBytes else { return nil }
        var data = Data()
        while data.count <= Int(size) {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: Int(size) + 1 - data.count), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        return data.count == Int(size) ? data : nil
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// The checksum a card's record already holds for one file, and a hasher for
/// it when the copy's own readback did not produce that kind.
struct ASCMHLRecordedDigest {
    let algorithm: SavedChecksumCheck.Algorithm
    let value: String

    /// The copy already read back MD5 and SHA-256, so prefer those.
    init?(_ digests: [SavedChecksumCheck.Digest]) {
        let choice = digests.first { $0.algorithm == .md5 } ?? digests.first { $0.algorithm == .sha256 } ?? digests.first
        guard let choice else { return nil }
        algorithm = choice.algorithm
        value = choice.value
    }

    /// The standard's element name. It has none for SHA-256.
    var element: String {
        switch algorithm {
        case .sha1: "sha1"
        case .c4: "c4"
        case .xxh64: "xxh64"
        case .xxh3: "xxh3"
        case .xxh128: "xxh128"
        case .md5, .sha256: "md5"
        }
    }

    var needsRead: Bool { algorithm != .md5 && algorithm != .sha256 }

    final class Hasher {
        private var sha1: Insecure.SHA1?
        private var sha512: SHA512?
        private var xxh64: XXH64.State?
        private var xxh3: ASCXXHash?

        init(_ algorithm: SavedChecksumCheck.Algorithm) throws {
            switch algorithm {
            case .sha1: sha1 = .init()
            case .c4: sha512 = .init()
            case .xxh64: xxh64 = .init()
            case .xxh3: xxh3 = try .init(.short)
            case .xxh128: xxh3 = try .init(.long)
            case .md5, .sha256: break
            }
        }
        func update(_ data: Data) throws {
            sha1?.update(data: data)
            sha512?.update(data: data)
            xxh64?.update(data)
            try xxh3?.update(data)
        }
        func finish() -> String? {
            if let sha1 { return ASCMHLExtension.hex(sha1.finalize()) }
            if let sha512 { return ASCMHLGenerator.c4(digest: sha512.finalize()) }
            if let xxh64 { return String(format: "%016llx", xxh64.finalize()) }
            return xxh3?.hex
        }
    }
}

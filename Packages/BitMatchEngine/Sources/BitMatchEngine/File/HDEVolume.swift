import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct HDEVolumeError: LocalizedError, Equatable, Sendable {
    enum Reason: Sendable { case unsupported, preparing, unknownSize, needsStandard }
    let reason: Reason

    public init() { reason = .unsupported }
    init(_ reason: Reason) { self.reason = reason }

    public var errorDescription: String? {
        switch reason {
        case .unsupported: Self.unsupported
        case .preparing: "CODEX does not say this HDE volume is ready. Wait until it is, then try again."
        case .unknownSize: "This CODEX HDE volume does not say how large its clips are, so BitMatch can’t tell whether the backups have room. Choose the original card volume."
        case .needsStandard: "CODEX HDE clips can only be read once, so they need Standard verification. Choose Standard, or choose the original card volume."
        }
    }

    private static let unsupported =
        "This looks like a CODEX HDE volume. Its files are made while they are read, so BitMatch can’t check them. Choose the original card volume, or use a copy app that supports HDE."
}

/// Turns HDE copying on. The root is only given by tests; otherwise it is
/// where the source's volume is mounted.
struct HDECopying: Sendable {
    var volumeRoot: URL?
}

/// CODEX shows a card a second time as `<card>_hde`. Those files announce
/// zero bytes and are encoded as they are read, so every size and checksum
/// check would fail and blame a good card.
enum HDEVolume {
    struct Mount: Sendable {
        var type: String
        var path: String
    }

    static func matches(_ files: [FileEntry], mount: Mount?,
                        announcesHDE: (URL) -> Bool = HDEVolume.announcesHDE) -> Bool {
        var hasEmptyClip = false
        for file in files where file.size == 0 {
            if announcesHDE(file.url) { return true }
            if isClip(file) { hasEmptyClip = true }
        }
        // CODEX also shows ordinary ARRIRAW through FUSE, and any card can hold
        // a broken empty clip, so neither is enough without the name.
        guard hasEmptyClip, let mount, mount.type.lowercased().contains("fuse") else { return false }
        // macOS adds " 1" when the name is taken.
        let name = (mount.path as NSString).lastPathComponent.lowercased()
        return name.range(of: #"_hde( \d+)?$"#, options: .regularExpression) != nil
    }

    private static func isClip(_ file: FileEntry) -> Bool { ["mxf", "arx"].contains(file.url.pathExtension.lowercased()) }

    /// Kept with every HDE copy, whatever became of it: the checks reach back
    /// to what CODEX gave, not to everything on the card.
    static let concern = "CODEX encodes these clips while they are read. BitMatch can check backups only against that, not against the original clips. Keep the original card."

    /// Marks the clips that are encoded while they are read and gives each the
    /// size to plan with. The unencoded size is used: the encoded one is only
    /// an estimate, and too little room is found out hours later.
    static func prepared(_ files: [FileEntry], volumeRoot: URL) throws -> [FileEntry] {
        guard isBuilt(volumeRoot.appendingPathComponent(".codexvfs")) else { throw HDEVolumeError(.preparing) }
        return try files.map { file in
            guard file.size == 0, isClip(file) || announcesHDE(file.url) else { return file }
            guard let size = attribute("codex.decodedSize", of: file.url) else { throw HDEVolumeError(.unknownSize) }
            var file = file
            file.plannedStreamSize = max(size, attribute("codex.estimatedHDESize", of: file.url) ?? 0)
            return file
        }
    }

    /// CODEX documents the status, but its file has not been seen here. Only a
    /// status that can't be read any other way counts.
    private static func isBuilt(_ status: URL) -> Bool {
        guard let bytes = try? ClassicMHLFile(url: status).boundedData(maxBytes: 1 << 20) else { return false }
        if let json = try? JSONSerialization.jsonObject(with: bytes) {
            return (json as? [String: Any])?["status"] as? String == "built"
        }
        let xml = StatusReader(), parser = XMLParser(data: bytes)
        parser.delegate = xml
        if parser.parse() { return xml.values == ["built"] && xml.isPlain }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "built"
    }

    /// The text of every `status` element. One holding anything else, such as
    /// another element, is not plain.
    private final class StatusReader: NSObject, XMLParserDelegate {
        var values: [String] = []
        var isPlain = true
        private var isInside = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if isInside { isPlain = false }
            if name == "status" { isInside = true; values.append("") }
        }
        func parser(_ parser: XMLParser, foundCharacters text: String) { if isInside { values[values.count - 1] += text } }
        func parser(_ parser: XMLParser, foundCDATA block: Data) { if isInside { isPlain = false } }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "status" { isInside = false }
        }
    }

    /// A positive whole number written as text, with or without the zero byte
    /// that ends a C string.
    private static func attribute(_ name: String, of file: URL) -> Int64? {
        #if canImport(Darwin)
        var bytes = [UInt8](repeating: 0, count: 64)
        let count = getxattr(file.path, name, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        guard count > 0 else { return nil }
        var text = bytes.prefix(count)
        if text.last == 0 { text.removeLast() }
        guard !text.isEmpty, text.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return Int64(String(decoding: text, as: UTF8.self)).flatMap { $0 > 0 ? $0 : nil }
        #else
        return nil
        #endif
    }

    static func announcesHDE(_ file: URL) -> Bool {
        #if canImport(Darwin)
        let names = ["codex.decodedSize", "codex.estimatedHDESize"]
        return names.contains { (name: String) -> Bool in getxattr(file.path, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0 }
        #else
        return false
        #endif
    }

    static func mount(of url: URL) -> Mount? {
        #if canImport(Darwin)
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return nil }
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { (bytes: UnsafeRawBufferPointer) -> String in
                String(decoding: bytes.prefix(while: { (byte: UInt8) -> Bool in byte != 0 }), as: UTF8.self)
            }
        }
        return Mount(type: text(info.f_fstypename), path: text(info.f_mntonname))
        #else
        return nil
        #endif
    }
}

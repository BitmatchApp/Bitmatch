import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct HDEVolumeError: LocalizedError, Equatable, Sendable {
    public init() {}

    public var errorDescription: String? {
        "This looks like a CODEX HDE volume. Its files are made while they are read, so BitMatch can’t check them. Choose the original card volume, or use a copy app that supports HDE."
    }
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
        for file in files where file.size == 0 && ["mxf", "arx"].contains(file.url.pathExtension.lowercased()) {
            if announcesHDE(file.url) { return true }
            hasEmptyClip = true
        }
        // CODEX also shows ordinary ARRIRAW through FUSE, and any card can hold
        // a broken empty clip, so neither is enough without the name.
        guard hasEmptyClip, let mount, mount.type.lowercased().contains("fuse") else { return false }
        // macOS adds " 1" when the name is taken.
        let name = (mount.path as NSString).lastPathComponent.lowercased()
        return name.range(of: #"_hde( \d+)?$"#, options: .regularExpression) != nil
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

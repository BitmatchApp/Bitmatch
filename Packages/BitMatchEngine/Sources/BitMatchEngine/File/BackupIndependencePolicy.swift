import Foundation

#if os(macOS)
import DiskArbitration
import IOKit
#endif

public protocol PhysicalDiskIdentityProviding: Sendable {
    func physicalDiskIdentity(for url: URL) -> String?
}

public struct SystemPhysicalDiskIdentityProvider: PhysicalDiskIdentityProviding {
    private let volumeIsLocal: @Sendable (URL) -> Bool?

    /// `volumeIsLocal` answers whether the volume is local storage; nil means
    /// the system could not say. Injectable so the gate is testable without
    /// a network mount.
    public init(volumeIsLocal: @escaping @Sendable (URL) -> Bool? = { url in
        try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
    }) {
        self.volumeIsLocal = volumeIsLocal
    }

    public func physicalDiskIdentity(for url: URL) -> String? {
#if os(macOS)
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return Self.hostIdentity(startingAt: url) { candidate in
            guard volumeIsLocal(candidate) == true, !Task.isCancelled else { return nil }
            return Self.storage(for: candidate)?.location
        }
#else
        return nil
#endif
    }

#if os(macOS)
    enum Location {
        case disk(String)
        case image(URL)
    }

    /// Images can themselves be stored in images. Never promote the virtual
    /// disk ID to a physical identity when the path is unavailable.
    static func hostIdentity(startingAt url: URL, resolve: (URL) -> Location?) -> String? {
        var cursor = url
        var visited = Set<URL>()
        for _ in 0..<8 {
            guard visited.insert(cursor).inserted, let location = resolve(cursor) else { return nil }
            switch location {
            case .disk(let name): return name
            case .image(let file): cursor = file
            }
        }
        return nil
    }

    struct Storage {
        let location: Location
        let physicalDriver: UInt64?
    }

    static func storage(for url: URL) -> Storage? {
        guard let session = DASessionCreate(nil),
              let disk = SelectedVolumeDiskResolver.disk(
                for: url,
                readVolumeRoot: { try? $0.resourceValues(forKeys: [.volumeURLKey]).volume },
                makeDisk: { DADiskCreateFromVolumePath(nil, session, $0 as CFURL) }
              ), let description = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        let transport = description[kDADiskDescriptionDeviceProtocolKey as String] as? String
        var node = DADiskCopyIOMedia(disk)
        defer { if node != 0 { IOObjectRelease(node) } }
        var name: String?
        for _ in 0..<48 {
            guard node != 0, !Task.isCancelled else { return nil }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(node, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            if let bsd = property("BSD Name") as? String { name = wholeDiskName(bsd) }
            if IOObjectConformsTo(node, "IOBlockStorageDriver") != 0 {
                // Image service properties are on the block driver's provider.
                let attributes = IORegistryEntrySearchCFProperty(node, kIOServicePlane,
                    "Protocol Characteristics" as CFString, kCFAllocatorDefault,
                    IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)) as? [String: Any]
                if transport == "Disk Image" || transport == "Virtual Interface"
                    || attributes?["Physical Interconnect Location"] as? String == "File"
                    || attributes?["Virtual Interface Location Path"] != nil {
                    guard let file = imageFile(attributes?["Virtual Interface Location Path"]) else { return nil }
                    return Storage(location: .image(file), physicalDriver: nil)
                }
                var identity: UInt64 = 0
                guard let name, let transport, !transport.isEmpty,
                      !transport.lowercased().contains("virtual"),
                      attributes?["Physical Interconnect"] as? String != "Virtual Interface",
                      IORegistryEntryGetRegistryEntryID(node, &identity) == KERN_SUCCESS,
                      identity != 0 else { return nil }
                return Storage(location: .disk(name), physicalDriver: identity)
            }
            // Selecting an arbitrary parent could hide a multi-store volume.
            var parents: io_iterator_t = 0
            guard IORegistryEntryGetParentIterator(node, kIOServicePlane, &parents) == KERN_SUCCESS else { return nil }
            defer { IOObjectRelease(parents) }
            IOObjectRelease(node)
            node = IOIteratorNext(parents)
            let extra = IOIteratorNext(parents)
            if extra != 0 { IOObjectRelease(extra); return nil }
            guard IOIteratorIsValid(parents) != 0 else { return nil }
        }
        return nil
    }

    static func imageFile(_ value: Any?) -> URL? {
        var path = value as? String
        if let data = value as? Data {
            path = String(data: data.last == 0 ? data.dropLast() : data, encoding: .utf8)
        }
        guard let path, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false)
    }
#endif

    static func wholeDiskName(_ name: String) -> String {
        guard name.hasPrefix("disk") else { return name }
        let suffix = name.dropFirst(4)
        let digits = suffix.prefix(while: { $0.isNumber })
        return digits.isEmpty ? name : "disk\(digits)"
    }
}

public struct BackupIndependenceAssessment: Equatable, Sendable {
    public static let unconfirmedStorageNote = "Separate storage isn't confirmed."

    /// Selected folders, including folders that share a resolved identity.
    public let selectedDestinationCount: Int
    /// Distinct identity strings the provider could resolve. A composite or
    /// network volume may still hide its underlying physical stores.
    public let resolvedIdentityGroupCount: Int
    /// Destinations whose physical storage identity could not be resolved.
    public let unresolvedDestinationCount: Int
    /// Current product-policy count. Unresolved destinations each count once;
    /// this is not proof that they live on separate physical devices.
    public let independentCopyCount: Int
    /// Distinct resolved identity groups, used by current safety gates.
    /// Unresolved identity must not satisfy a required copy count. This is
    /// a count of resolved groups, not proof of physical independence: a
    /// resolved whole-disk identifier can name composite or RAID storage
    /// hiding several physical devices, so no caller may present this
    /// number as a count of physically independent backups.
    public var resolvedIdentityCopyCount: Int { resolvedIdentityGroupCount }
    @available(*, deprecated, renamed: "resolvedIdentityCopyCount",
               message: "Resolved identity groups are not proven physical independence.")
    public var provenIndependentCopyCount: Int { resolvedIdentityCopyCount }
    public let warnings: [String]

    /// A quiet setup note, separate from warnings and the safety verdict.
    public var physicalSeparationNote: String? {
        guard selectedDestinationCount > 1, unresolvedDestinationCount > 0 else { return nil }
        return Self.unconfirmedStorageNote
    }
}

public enum BackupIndependencePolicy: Sendable {
    public static func assess(
        destinations: [URL],
        names: [String]? = nil,
        provider: any PhysicalDiskIdentityProviding
    ) -> BackupIndependenceAssessment {
        let labels: [String]
        if let names, names.count == destinations.count {
            labels = names
        } else {
            labels = destinations.map { $0.lastPathComponent.isEmpty ? $0.path : $0.lastPathComponent }
        }
        var knownGroups: [String: [Int]] = [:]
        var unknownCount = 0
        for (index, destination) in destinations.enumerated() {
            if let identity = provider.physicalDiskIdentity(for: destination) {
                knownGroups[identity, default: []].append(index)
            } else {
                unknownCount += 1
            }
        }
        let occurrences = Dictionary(grouping: labels, by: { $0 }).mapValues(\.count)
        let warnings = knownGroups.values
            .filter { $0.count > 1 }
            .map { indexes in
                let groupNames = indexes.map { index in
                    let name = labels[index]
                    return occurrences[name] == 1 ? name : "\(name) (Backup \(index + 1))"
                }
                // "Appear to be": a resolved identifier can still name composite or
                // RAID storage, so this is what BitMatch can tell, not a proof.
                return "\(joined(groupNames)) appear to be on the same drive — they count as one backup"
            }
            .sorted()
        return BackupIndependenceAssessment(
            selectedDestinationCount: destinations.count,
            resolvedIdentityGroupCount: knownGroups.count,
            unresolvedDestinationCount: unknownCount,
            independentCopyCount: knownGroups.count + unknownCount,
            warnings: warnings
        )
    }

    public static func assess(
        destinations: [URL],
        names: [String]? = nil
    ) -> BackupIndependenceAssessment {
        assess(destinations: destinations, names: names, provider: SystemPhysicalDiskIdentityProvider())
    }

    private static func joined(_ names: [String]) -> String {
        switch names.count {
        case 0: return "Destinations"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + ", and \(names.last ?? "")"
        }
    }
}

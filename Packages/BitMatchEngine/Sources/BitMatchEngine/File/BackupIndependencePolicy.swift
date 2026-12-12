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
        // A mount or BSD name does not identify the physical stores behind a
        // network share. Missing locality is also insufficient evidence.
        guard volumeIsLocal(url) == true else { return nil }
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = SelectedVolumeDiskResolver.disk(
                for: url,
                readVolumeRoot: { try? $0.resourceValues(forKeys: [.volumeURLKey]).volume },
                makeDisk: { DADiskCreateFromVolumePath(kCFAllocatorDefault, session, $0 as CFURL) }
              ) else {
            return nil
        }
        let wholeDisk = DADiskCopyWholeDisk(disk) ?? disk
        guard let description = DADiskCopyDescription(wholeDisk) as? [String: Any],
              let bsdName = description[kDADiskDescriptionMediaBSDNameKey as String] as? String else {
            return nil
        }
        // Fallback is the whole-disk BSD name only. It groups volumes that
        // share a resolved disk, but it does not prove that disk is a single
        // physical device (composite/RAID storage can present as one disk).
        return physicalStoreIdentity(startingAt: bsdName) ?? Self.wholeDiskName(bsdName)
#else
        return nil
#endif
    }

#if os(macOS)
    private func physicalStoreIdentity(startingAt bsdName: String) -> String? {
        guard let matching = bsdName.withCString({ IOBSDNameMatching(kIOMainPortDefault, 0, $0) }),
              case let service = IOServiceGetMatchingService(kIOMainPortDefault, matching), service != 0 else {
            return nil
        }
        var current = service
        var candidates: [String] = []
        while current != 0 {
            if let value = IORegistryEntryCreateCFProperty(
                current, "BSD Name" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String {
                candidates.append(value)
            }
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            guard result == KERN_SUCCESS else { break }
            current = parent
        }
        return candidates.reversed().lazy.map(Self.wholeDiskName).first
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

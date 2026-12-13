import Foundation
#if os(macOS)
import DiskArbitration
import IOKit
#endif

/// Physical identity is scoped to the current attachment. A volume UUID,
/// partition number or provider URL alone cannot establish independence.
struct RecoveryStorage: Equatable, Sendable {
    let donor: UInt64
    let target: UInt64

    static func prove(original: LocalTransferResource, donor: URL, target: URL) throws -> Self {
        guard let card = original.volumeID.flatMap(UUID.init(uuidString:)),
              let first = try donor.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString.flatMap(UUID.init(uuidString:)),
              let second = try target.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString.flatMap(UUID.init(uuidString:)),
              card != first, card != second, first != second,
              let a = driver(donor), let b = driver(target), a != b else {
            throw BackupRecoveryError.storage
        }
        if let issue = BackupTargetPolicy.refusal(for: target, origin: .userChoice, source: donor) {
            throw FileOperationError.unsafeOperation(issue)
        }
        return Self(donor: a, target: b)
    }

    private static func driver(_ url: URL) -> UInt64? {
        #if os(macOS)
        guard let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLKey, .isUbiquitousItemKey]),
              values.volumeIsLocal == true, values.isUbiquitousItem != true,
              !BackupTargetPolicy.isCloudManagedPath(url.resolvingSymlinksInPath().path),
              let volume = values.volume, let session = DASessionCreate(nil),
              let disk = DADiskCreateFromVolumePath(nil, session, volume as CFURL),
              let description = DADiskCopyDescription(disk) as? [String: Any],
              let kind = description[kDADiskDescriptionVolumeKindKey as String] as? String,
              ["apfs", "hfs", "exfat", "msdos"].contains(kind.lowercased()) else { return nil }

        var node = DADiskCopyIOMedia(disk)
        defer { if node != 0 { IOObjectRelease(node) } }
        for _ in 0..<48 {
            guard node != 0 else { return nil }
            if IOObjectConformsTo(node, "IOBlockStorageDriver") != 0 {
                var identity: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(node, &identity) == KERN_SUCCESS,
                      identity != 0 else { return nil }
                return identity
            }
            // Never choose the first member of a multi-store container.
            var parents: io_iterator_t = 0
            guard IORegistryEntryGetParentIterator(node, kIOServicePlane, &parents) == KERN_SUCCESS else { return nil }
            defer { IOObjectRelease(parents) }
            IOObjectRelease(node)
            node = IOIteratorNext(parents)
            let extra = IOIteratorNext(parents)
            if extra != 0 { IOObjectRelease(extra); return nil }
            guard IOIteratorIsValid(parents) != 0 else { return nil }
        }
        #endif
        return nil
    }
}

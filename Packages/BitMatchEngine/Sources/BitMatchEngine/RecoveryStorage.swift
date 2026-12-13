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
        try prove(originalVolumeID: original.volumeID, donor: donor, target: target)
    }

    static func prove(originalVolumeID: String?, donor: URL, target: URL) throws -> Self {
        guard let card = originalVolumeID.flatMap(UUID.init(uuidString:)),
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

        // A virtual driver ID belongs to an attachment, not to a separate
        // device. Never authorize recovery through an image even when its
        // host can be identified for the ordinary same-drive warning.
        return SystemPhysicalDiskIdentityProvider.storage(for: url)?.physicalDriver
        #else
        return nil
        #endif
    }
}

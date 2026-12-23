import Foundation
import Testing
@testable import BitMatchEngine

/// A cloud drive mounted like a disk keeps new files in a cache on this Mac
/// and uploads them later, so reading them back proves nothing about a second
/// copy. It must never count as a backup, whoever adds it.
@Suite("Mounted cloud drives are not backups")
struct MountedCloudDriveTests {
    private func refusal(
        type: String?, from: String?, isLocal: Bool? = nil,
        origin: BackupTargetPolicy.Origin = .userChoice
    ) -> String? {
        BackupTargetPolicy.refusal(
            for: URL(fileURLWithPath: "/Volumes/Footage/Day 1"),
            origin: origin,
            source: nil,
            facts: { _ in
                BackupTargetPolicy.VolumeFacts(
                    volumeRootPath: "/Volumes/Footage", volumeID: nil, volumeName: "Footage",
                    isRootFileSystem: false, isInternal: false, isRemovable: false, isEjectable: false,
                    isLocal: isLocal, mountType: type, mountSource: from)
            })
    }

    /// Plant: return false from `isCloudMount`.
    @Test("FUSE mounts with no disk behind them are refused", arguments: [
        ("macfuse", "filespace.domain"), ("osxfuse", "gdrive:"), ("macfuse", "sshfs@macfuse0"),
        ("lucidfs", "lucid"), ("MACFUSE", "remote:bucket"), ("fuse-t", "fuse-t:/drive"), ("macfuse", nil),
        ("macfuse", "remote:/disk1"), ("macfuse", "disk4s1"), ("macfuse", "bucket/disk2")
    ] as [(String, String?)])
    func refusesFuse(type: String, from: String?) {
        for local in [true, false, nil] as [Bool?] {
            #expect(refusal(type: type, from: from, isLocal: local)?.contains("cloud drive") == true)
        }
    }

    /// Plant: drop the loopback check.
    @Test("Shares served by this Mac itself are refused", arguments: [
        ("nfs", "localhost:/drive"), ("nfs", "127.0.0.1:/remote"), ("nfs", "[::1]:/remote"), ("nfs", "fuse-t:/drive"),
        ("smbfs", "//guest@localhost:4455/filespace"), ("smbfs", "//127.0.0.1/share"),
        ("webdav", "http://127.0.0.1:8080/"), ("smbfs", "//DOMAIN;user:pw@LOCALHOST/share"), ("smbfs", "//u@[::1]:445/s")
    ])
    func refusesLoopback(type: String, from: String) {
        #expect(refusal(type: type, from: from, isLocal: false)?.contains("cloud drive") == true)
    }

    /// Plant: refuse every FUSE mount, or every mount without a /dev path.
    @Test("Real disks and real servers stay allowed", arguments: [
        ("apfs", "/dev/disk4s1", true), ("exfat", "/dev/disk5s1", true), ("exfat", "exfat://disk5s1/CARD", true),
        ("lifs", "msdos://disk6s1/CARD", true), ("macfuse", "/dev/disk7s2", true), ("ufsd_NTFS", "/dev/disk7s1", true),
        ("fusefs_txantfs", "/dev/disk8s1", true), ("macfuse", "ntfs-3g://disk7s2", true),
        ("smbfs", "//editor@nas.local/Footage", false), ("smbfs", "//editor@localhost-nas.local/Footage", false),
        ("nfs", "10.0.1.20:/footage", false), ("afpfs", "//editor@studio/Footage", false),
        ("smbfs", "//editor@nas/localhost", false), ("nfs", "127nas.local:/x", false)
    ])
    func allowsRealStorage(type: String, from: String, local: Bool) {
        #expect(refusal(type: type, from: from, isLocal: local) == nil)
    }

    @Test("Unknown mount details keep today's behavior")
    func unknownStaysAllowed() {
        #expect(refusal(type: nil, from: nil, isLocal: true) == nil)
    }

    @Test("Relaunch and drive discovery refuse them too", arguments: [BackupTargetPolicy.Origin.restored, .discovered])
    func automaticOrigins(origin: BackupTargetPolicy.Origin) {
        #expect(refusal(type: "macfuse", from: "filespace", isLocal: true, origin: origin)?.contains("cloud drive") == true)
        #expect(refusal(type: "smbfs", from: "//u@localhost/f", isLocal: false, origin: origin)?.contains("cloud drive") == true)
    }

    /// Plant: leave `mountType` unset in `VolumeFacts.read`.
    @Test("The real startup volume reports its mount details and is not a cloud drive")
    func readsRealMount() throws {
        let facts = try #require(BackupTargetPolicy.VolumeFacts.read(FileManager.default.temporaryDirectory))
        #expect(facts.mountType == "apfs")
        #expect(facts.mountSource?.contains("disk") == true)
        #expect(!facts.isCloudMount)
    }
}

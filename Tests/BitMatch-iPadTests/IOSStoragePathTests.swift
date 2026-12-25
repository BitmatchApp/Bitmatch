// IOSStoragePathTests.swift
// On a physical iPhone or iPad, folders from the Files picker (On My iPad,
// iCloud Drive, external drives under LiveFiles) live below
// /private/var/mobile. The Mac's system-folder rule refuses /private and
// /var, which would refuse every backup on a device. The simulator cannot
// show it: its paths are under the Mac's /Users.
import Foundation
import Testing
@testable import BitMatch_iPad
import BitMatchEngine

struct IOSStoragePathTests {
    /// Fails if `SafetyValidator.isProtectedSystemPath` stops exempting the
    /// mobile user's storage on iOS.
    @Test func filesPickerLocationsAreNotSystemFolders() {
        let userStorage = [
            "/private/var/mobile/Library/LiveFiles/com.apple.filesystems.userfsd/T7/Backups",
            "/private/var/mobile/Containers/Shared/AppGroup/1A2B3C4D/File Provider Storage/Backups",
            "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Backups",
            "/var/mobile/Containers/Data/Application/5E6F/Documents/Backups",
        ]
        for path in userStorage {
            #expect(!SafetyValidator.isProtectedSystemPath(URL(fileURLWithPath: path, isDirectory: true)), "\(path)")
        }
    }

    /// iOS has no disk service to ask, so the mounted device names decide.
    /// Plant: return nil from the iOS branch of `BackupTargetPolicy.deviceIdentity`.
    @Test(arguments: [
        ("/dev/disk4s1", "/dev/disk4s2", true),
        ("msdos://disk4s1/CARD", "exfat://disk4s2/OTHER", true),
        ("/dev/disk4s1", "/dev/disk5s1", false),
        ("/dev/disk4s1", "/dev/disk40s1", false),
        ("CARD", "CARD", false),
    ])
    func anotherPartitionOfTheCardIsNeverABackup(card: String, backup: String, refused: Bool) {
        let live = "/private/var/mobile/Library/LiveFiles/com.apple.filesystems.userfsd/"
        func facts(_ name: String, _ device: String) -> BackupTargetPolicy.VolumeFacts {
            .init(volumeRootPath: live + name, volumeID: name, volumeName: name, isRootFileSystem: false,
                  isInternal: false, isRemovable: true, isEjectable: true, isLocal: true,
                  mountType: "lifs", mountSource: device)
        }
        let refusal = BackupTargetPolicy.refusal(
            for: URL(fileURLWithPath: live + "OTHER/Backup"), origin: .userChoice,
            source: URL(fileURLWithPath: live + "CARD"),
            facts: { $0.path.contains("/CARD") ? facts("CARD", card) : facts("OTHER", backup) })
        #expect((refusal?.contains("another volume on the source drive") == true) == refused)
        #expect(refused || refusal == nil)
    }

    /// The exemption is the mobile user's storage only.
    @Test func systemFoldersStayProtected() {
        for path in ["/System/Library", "/private/var/root", "/private/etc", "/var/db", "/usr/lib"] {
            #expect(SafetyValidator.isProtectedSystemPath(URL(fileURLWithPath: path, isDirectory: true)), "\(path)")
        }
    }
}

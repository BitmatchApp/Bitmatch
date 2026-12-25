import CryptoKit
import Foundation
import Testing
@testable import BitMatchEngine

/// An untouched empty file on exFAT can get another file number. That alone
/// is not a change; any other difference still is.
struct EmptyFileNumberTests {
    private func identity(device: UInt64 = 7, inode: UInt64 = 100, size: Int64 = 0, modified: Int64 = 50,
                          modifiedNano: Int64 = 1, changed: Int64 = 60, changedNano: Int64 = 2) -> VerifiedFileIdentity {
        .init(device: device, inode: inode, size: size, modificationSeconds: modified,
              modificationNanoseconds: modifiedNano, changeSeconds: changed, changeNanoseconds: changedNano)
    }

    private func entry(_ identity: VerifiedFileIdentity?, size: Int64 = 0, streamed: Int64? = nil) -> FileEntry {
        var entry = FileEntry(url: URL(fileURLWithPath: "/CARD/PRIVATE/EMPTY.BIN"), relativePath: "PRIVATE/EMPTY.BIN",
                              size: size, modificationDate: Date(timeIntervalSince1970: 50))
        entry.identity = identity
        entry.plannedStreamSize = streamed
        return entry
    }

    /// Plant: compare the identities with `!=` alone.
    @Test func aNewNumberOnAnEmptyCardFileIsNotAChangedCard() {
        #expect(sourceChangeReason(initial: [entry(identity())], current: [entry(identity(inode: 101))]) == nil)
    }

    /// Plant: leave out any one of the compared fields.
    @Test func everyOtherDifferenceStillChangesTheCard() {
        let others = [identity(device: 8, inode: 101), identity(inode: 101, modified: 51), identity(inode: 101, modifiedNano: 3),
                      identity(inode: 101, changed: 61), identity(inode: 101, changedNano: 3), identity(inode: 101, size: 1)]
        for other in others {
            #expect(sourceChangeReason(initial: [entry(identity())], current: [entry(other)]) != nil, "\(other)")
        }
        #expect(sourceChangeReason(initial: [entry(identity())], current: [entry(nil)]) != nil)
        // A file with contents keeps the strict rule.
        #expect(sourceChangeReason(initial: [entry(identity(size: 9), size: 9)],
                                   current: [entry(identity(inode: 101, size: 9), size: 9)]) != nil)
        // An HDE clip announces no bytes and is not empty.
        #expect(sourceChangeReason(initial: [entry(identity(), streamed: 9)],
                                   current: [entry(identity(inode: 101), streamed: 9)]) != nil)
    }

    private func row(reused: Bool, success: Bool = true, size: Int64 = 0) -> FileOperationResult {
        let sha = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        let md5 = Insecure.MD5.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        let file = URL(fileURLWithPath: "/BACKUP/EMPTY.BIN")
        let verification = VerificationResult(
            sourceChecksum: sha, destinationChecksum: sha, matches: true, checksumType: .sha256,
            processingTime: 0, fileSize: size, sourceDigests: .init(sha256: sha),
            destinationDigests: .init(sha256: sha, md5: md5), destinationReadIdentity: identity())
        return .init(sourceURL: file, destinationURL: file, success: success, error: nil, fileSize: size,
                     verificationResult: verification, processingTime: 0, wasReused: reused)
    }

    /// Plant: allow only reused files, only Standard, or only "exfat".
    @Test(arguments: ["exfat", "lifs"], [VerificationMode.standard, .thorough, .paranoid])
    func aRenumberedEmptyBackupFileIsReadAgain(fileSystem: String, mode: VerificationMode) {
        for reused in [false, true] {
            #expect(DestinationWriter.emptyFileNeedsFreshRead(
                row(reused: reused), currentIdentity: identity(inode: 101), mode: mode, fileSystem: fileSystem))
        }
    }

    @Test func nothingElseGetsAFreshRead() {
        func eligible(_ row: FileOperationResult, _ current: VerifiedFileIdentity?, mode: VerificationMode = .thorough,
                      on fileSystem: String = "exfat") -> Bool {
            DestinationWriter.emptyFileNeedsFreshRead(row, currentIdentity: current, mode: mode, fileSystem: fileSystem)
        }
        let moved = identity(inode: 101), new = row(reused: false)
        #expect(!eligible(new, moved, mode: .quick))
        for other in ["apfs", "hfs", "smbfs"] { #expect(!eligible(new, moved, on: other), "\(other)") }
        #expect(!eligible(new, nil))
        #expect(!eligible(new, identity()))
        #expect(!eligible(new, identity(inode: 101, size: 1)))
        #expect(!eligible(new, identity(inode: 101, changed: 61)))
        #expect(!eligible(row(reused: false, success: false), moved))
        #expect(!eligible(row(reused: false, size: 1), moved))
    }
}

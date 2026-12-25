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
}

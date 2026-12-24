import Testing
@testable import BitMatch

/// The one permission that covers every card and every drive.
struct VolumesBookmarkPolicyTests {
    /// macOS calls a permission stale after an update. It still opens.
    /// Plant: return `.keepUnused` for a stale one.
    @Test func aStalePermissionIsRenewed() {
        #expect(VolumesBookmarkPolicy.decide(opened: true, isStale: true, folderIsThere: true) == .useAndRenew)
    }

    @Test(arguments: [(false, false, false), (false, false, true), (false, true, false), (false, true, true),
                      (true, false, false), (true, true, false)])
    func aPermissionThatDoesNotOpenTodayIsKept(opened: Bool, isStale: Bool, folderIsThere: Bool) {
        #expect(VolumesBookmarkPolicy.decide(opened: opened, isStale: isStale, folderIsThere: folderIsThere) == .keepUnused)
    }

    @Test func aGoodOneIsLeftAlone() {
        #expect(VolumesBookmarkPolicy.decide(opened: true, isStale: false, folderIsThere: true) == .use)
    }
}

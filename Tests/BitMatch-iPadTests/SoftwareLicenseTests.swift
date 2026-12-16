import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch_iPad

struct SoftwareLicenseTests {
    // Plant: point the xxHash lookup at the main app or include the Mac updater on iOS.
    @Test func mobileSettingsShowBothPackageNotices() throws {
        let notices = SoftwareLicenseNotice.bundled
        try #require(notices.map(\.id) == ["BitMatch", "xxHash"])
        let project = try #require(notices[0].text)
        let hashes = try #require(notices[1].text)
        #expect(project == EngineLicenseNotices.bitMatch)
        #expect(project.contains("BitMatch Contributors"))
        #expect(hashes == EngineLicenseNotices.xxHash)
        #expect(hashes.contains("Yann Collet"))
    }
}

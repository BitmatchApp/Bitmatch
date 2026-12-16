import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch

struct SoftwareLicenseTests {
    // Plant: omit the Mac-only Sparkle resource or load the engine files from Bundle.main.
    @Test func macHelpShowsThePackageAndUpdaterNotices() throws {
        let notices = SoftwareLicenseNotice.bundled
        try #require(notices.map(\.id) == ["BitMatch", "xxHash", "Sparkle"])
        let project = try #require(notices[0].text)
        let hashes = try #require(notices[1].text)
        let updater = try #require(notices[2].text)
        #expect(project == EngineLicenseNotices.bitMatch)
        #expect(project.contains("BitMatch Contributors"))
        #expect(hashes == EngineLicenseNotices.xxHash)
        #expect(hashes.contains("Yann Collet"))
        #expect(updater.contains("Andy Matuschak"))
        #expect(updater.contains("Mark Hamlin"))
    }
}

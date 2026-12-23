import Foundation
import Testing
@testable import BitMatch

@MainActor
struct HelpMenuLinksTests {
    @Test func theGuideLinkPointsAtTheGuide() {
        #expect(HelpMenuLinks.guide.absoluteString == "https://github.com/BitmatchApp/Bitmatch/blob/main/docs/GUIDE.md")
        #expect(HelpMenuLinks.guide.absoluteString.hasPrefix(WelcomeGreeting.repositoryURL.absoluteString + "/"))
    }
}

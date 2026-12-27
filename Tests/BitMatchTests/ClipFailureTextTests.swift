import BitMatchEngine
import Testing
@testable import BitMatch

@Suite struct ClipFailureTextTests {
    /// Files BitMatch left out on purpose did not fail.
    /// Plant: name every row that is not a success.
    @Test func filesLeftOutAreNotFailedClips() {
        func row(_ name: String, _ outcome: ResultOutcome) -> ResultRow {
            ResultRow(path: "/Volumes/CARD/\(name)", status: outcome.statusText, size: 1, checksum: nil, destination: "backup")
        }
        let leftOut = [row(".DS_Store", .skippedFinderMetadata), row("._A.mov", .excludedAppleDouble), row("A.mov", .verified)]
        #expect(ResultPresentation.clipFailureDescriptions(leftOut).isEmpty)
        #expect(ResultPresentation.clipFailureDescriptions(leftOut + [row("B.mov", .failed)]).count == 1)
    }
}

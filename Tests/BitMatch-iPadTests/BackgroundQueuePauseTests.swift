import Foundation
import Testing
import UIKit
@testable import BitMatch_iPad

@MainActor
struct BackgroundQueuePauseTests {
    @Test func onlyTheBackgroundHoldsBackTheNextCard() {
        #expect(IOSBackgroundTaskService.queueCanStartNextCard(in: .active))
        #expect(IOSBackgroundTaskService.queueCanStartNextCard(in: .inactive))
        #expect(!IOSBackgroundTaskService.queueCanStartNextCard(in: .background))
    }

    @Test func theSystemBannerDoesNotReportAPausedQueueAsDone() {
        let end = IOSBackgroundTaskService.continuedCompletion(.queuePaused)
        #expect(!end.success)
        #expect(end.subtitle == "Queue paused. Open BitMatch to continue.")
    }

    @Test func thePauseNoticeSaysWhatToDoAndClaimsNothingAboutTheCard() {
        let notice = TransferFinishNotice.queuePausedInBackground
        #expect(notice.kind == .attention)
        #expect(notice.title == "Queue paused")
        #expect(notice.body == "Open BitMatch to continue with the next card.")
    }
}

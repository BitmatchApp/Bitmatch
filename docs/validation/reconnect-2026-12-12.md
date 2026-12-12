# Reconnecting interrupted transfers · December 12, 2026

## What changed

A slow folder selection could write a whole saved transfer over a newer journal entry. Reconnect now checks the transfer state and all saved folder identities under the journal lock. It changes only the selected folder and advances the revision. An edit to transfer settings survives. Starting, removing or replacing a transfer while the selection is pending invalidates the old request.

Retry validates the specific bookmarks it will use and checks them again when admitting the new attempt. The recovery sheet releases the picker’s temporary grant before checking the saved folders. It shows how many locations still need access and only suggests Retry for an eligible transfer after every location resolves. Reconnecting a folder does not verify a backup.

## Focused laptop checks

- A disposable copy of the engine inserted Start immediately after folder validation. At `baf99c89` the reconnect returned success, reverted the transfer to queued and cleared its start time. With the fix it returned `invalidState` and left the transfer running with its start time and revision intact.
- All 9 `PreparedJournalResourceTests` passed in a focused XCTest bundle. This includes an edit that kept the same bookmarks, a changed backup, removal, Start and retry after restoring two backups.
- All 4 tests in the Actions section of `TransferLibraryPresentationTests` passed in an isolated Swift Testing runner. A separate local probe ran the presentation code against a disposable journal. Two bookmarks resolved to the wrong folder. Choosing a different backup with the same name was rejected. The remaining count fell from two to one to zero as the originals were selected. One retry was admitted and the interrupted attempt remained in history.
- These checks recompiled the journal and selected code against cached, unchanged objects. The changed view, model and journal wrapper passed targeted Swift 6 type checks against cached Mac and iOS modules and the updated engine declarations. No simulator, full app build, full suite or physical device was run during this pass.

## Retry feedback

History now closes only when the coordinator returns a new attempt ID. Queue presents the failure, and Remote matches the returned ID to the requested original transfer in the journal.

A disposable Swift probe used the production retry methods, drive worker and journal. It replaced the surrounding UI, project preparation and transfer execution with local stand-ins. With the code at `31c94a74`, a missing backup closed History and the queue action showed no error. Remote also accepted a different operator’s retry when its own request received no attempt ID. With the change, History stayed open, the queue action reported the failure, and Remote rejected that mismatched result. A successful local retry added one attempt and dismissed History. A matching Remote result succeeded.

Swift 6 type checking passed for the affected Mac and iOS sources and the selected Mac test files. The new app-hosted tests for missing backup access and duplicate Remote requests still need execution in the normal local test run. This probe did not exercise Apple’s file picker, a live Remote session or physical drives.

## Queue recovery across launches

A synthetic session included two jobs for one card, a repeated ID, a missing ID and a pause from a previous session. At `408c3324`, the restore logic returned three entries and retained the unrelated pause. The row grouping logic could also hide the interrupted attempt behind the waiting one. Restore now keeps the saved order, removes missing and duplicate entries, and keeps the row holding the queue visible.

The session file now records which settled attempts were reviewed. Older files without review markers still require review. A review does not change the recorded outcome or start a transfer. A running attempt that becomes interrupted requires fresh review.

Seven selected queue presentation and session tests passed in a standalone Swift Testing runner. A separate check using a disposable engine journal, the production session save, load, review and restore methods, and the queue presentation model also passed. The harness supplied the surrounding coordinator properties. It reopened the journal after a first interruption, after reviewing it and after interrupting the second attempt. The first review survived, the second attempt required review, and all three history records remained. No copy was executed.

## Delayed Remote actions

An isolated Swift test installed a replacement operation and selection after the controls appeared. At `408c3324`, the recording sender received Pause for the replacement operation and Start for the replacement selection. With the fix it received neither. The client checks the displayed Mac, session and relevant revision before sending. The Mac still checks the command at execution. History reads and exports remain available after a queue edit, while Retry requires a refresh. No wire format changed.

All 22 tests in `RemoteCoordinatorViewTests` passed with the production client code and a recording sender in an isolated Swift Testing runner. Swift 6 type checks passed for the changed shared sources against both Mac and iOS SDKs, the mobile Remote views, the iOS Remote UI test file and four Mac test files covering queue integration, presentation, Remote controls and in-process communication. These checks used cached engine objects, a recompiled journal and local module declarations. The app-hosted integration tests and UI walkthrough were type-checked only. This pass used no simulator, physical device, live network link or external drive.

## Next device pass

On Mac, iPhone and iPad, interrupt a disposable offload with two backups. Restore access to one, cancel the next picker, try a different folder of the same name, then reconnect the original second backup. Check the visible remaining count, button labels at large text sizes, and the retained history after Retry. Confirm the saved grants survive relaunch. Run the normal local release checks before merging.

Queue two attempts for the same card. Interrupt the first, reopen the app and check that both the paused and waiting attempts are visible. Review the first, relaunch and verify that the next attempt waits for an explicit start. Interrupt it and confirm its own review is required.

On a paired phone and iPad, change the Mac’s setup with a Remote editor open. Confirm that saving an old edit shows a visible notice. Change the queue while Mac history is open, then try Retry and reload the list. Confirm normal progress updates do not block Pause or Resume. Repeat after reconnecting and check the changed-plan Start alert on a compact screen.

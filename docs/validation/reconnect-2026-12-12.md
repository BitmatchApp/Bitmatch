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

## Next device pass

On Mac, iPhone and iPad, interrupt a disposable offload with two backups. Restore access to one, cancel the next picker, try a different folder of the same name, then reconnect the original second backup. Check the visible remaining count, button labels at large text sizes, and the retained history after Retry. Confirm the saved grants survive relaunch. Run the normal local release checks before merging.

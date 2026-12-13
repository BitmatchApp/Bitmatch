# Recovery, progress and Remote checks

December 13, 2026. Local app revision `7e3d68bf` on an Apple silicon Mac with macOS 27.0.1, Xcode 27.2 (27B52) and Swift 6.4.2. The Cart Test apps, UI runners and embedded tests used separate identifiers from the distributed apps. Both physical plans passed the repository's build and revision checks. No release was made.

## Recovery safeguards

History offers recovery only if it can decode the journal apart from the file results of identifiable, settled, standalone attempts. Under the journal lock it checks the original against the reviewed digest, archives it in a private directory beside the journal, reads it back and rechecks the source before replacement. Reopening is required. The affected attempts are interrupted with no verified results. Earlier reports may still be present. Preserve the source media.

Ambiguous identities, damage outside the eligible results, active work on the affected attempt, project cards and pending report cleanup prevent this repair. Unknown prior source faults still prevent whole-card clearance. The tests injected malformed results, duplicate IDs, a symbolic link in place of the journal, a competing open, pending withdrawals, changed content after review and an unconfirmed directory flush after replacement. They checked the archived bytes and reopened journal. Software fault injection cannot reproduce every power loss or filesystem failure.

A known file collision requires review of the original folders before retrying. A new transfer to an empty folder preserves both versions. The coordinator refuses a stale review or another retry while one is already queued or running. Remote checks the Mac's current records before admitting Retry.

## Focused checks

| Target | Passed | Coverage |
| --- | ---: | --- |
| Engine XCTest | 111 | Journal startup and persistence, prepared resources, readback races, failed copy marking and drive connections |
| Engine Swift Testing | 126 | Concurrent copying, queue admission, source history, destination rates, progress, verification, concurrency and Finder metadata |
| Mac app | 465 | Queue and History, retry, progress, drive connections, in-process Remote, ParaShoot test doubles and five rendered workflow checks |
| iPhone 14, iOS 26.7 | 41 | Mobile session, queue, outcome and progress tests plus six rendered screen checks |
| iPad Air (5th generation), iPadOS 26.7.3 | 41 | Same focused selection as the phone |

No failures or skips in the selections above. The engine used separate XCTest and Swift Testing invocations. Mac and device counts came from Xcode result bundles. An earlier iPad mini simulator run on iOS 27.0 passed all 40 selected checks before the final retry guard and quiet-state screenshot assertions. The final physical runs include those changes and an additional recovery test. The latter renders the warning at large text size on iOS, checks the original journal has not changed, calls the same recovery method as the confirmation button and checks the archived message and interrupted attempt on disk. It does not automate a tap on the confirmation dialog. The rendered checks cover Settings in both appearances and large type, reconnect, running and paused progress, ASC MHL and Quick recovery.

The three-backup regression used a disposable clip of 8 MiB plus two bytes and delayed the writer at index 1 before failing it on the second chunk. The first pass read the original once in the copy loop. Retry issued writes only to the failed destination. All three copies matched the unchanged source. The folders shared local storage. Independent physical drive speeds were outside this test.

Copy and verification screens hide stale speed and time estimates after 30 seconds without measured progress. Pause suspends the timer. Resume arms it even if no callback follows. A sustained write rate below one third of a drive's earlier rate can trigger **Slower than earlier** after at least ten seconds of baseline observations and ten seconds of slower observations. This only describes writes during this attempt. Neither warning changes the verdict or stops the transfer.

The Mac queue scroll probe used one expanded running transfer, changing filenames, destination rates and 120 scroll updates per width. With seven rows the longest updates were 85, 75, 85 and 79 ms at 580, 760, 952 and 1,100 points respectively. With twelve rows and two scroll views the longest update was 77 ms at 952 points. Neither run triggered the layout watchdog. These are synthetic checks on a shared machine.

## Authenticated handoffs

These four paired runs used `44f4f761` before the last History layout, wording and symbolic link changes. The Remote implementation is unchanged in `7e3d68bf`.

The route test ended only the fixture's socket with both networks available. Each leg required a new session, a fresh snapshot, a matching network label and interface, and a decodable History reply. The Mac independently checked the active USB network interface. The final wired Start completed one disposable Mac copy. The test checked source and destination bytes.

| Controller | First USB network reply | USB network to Wi-Fi | Wi-Fi to USB network |
| --- | ---: | ---: | ---: |
| iPhone 14 | 112 ms | 3.49 s | 3.17 s |
| iPad Air | 117 ms | 3.22 s | 3.11 s |

The iPad walkthrough changed the Mac plan between review and Start. It required review before admitting the updated transfer. The iPhone walkthrough dropped the Mac's Start reply. The controller waited for review and never launched a second copy. Each walkthrough paired, reconnected, checked the Mac result, opened History and forgot the fixture. Both checked two same-named backup folders and preserved an earlier card. ParaShoot used an in-memory receiver. The four paired scenarios each passed on both ends, eight individual results with zero skips.

## Remaining field work

Both devices were already trusted, Xcode-connected and running with Developer Mode enabled. No forwarding bridge was used. Run the [ordinary iPad check](../REMOTE_PROTOCOL_CONTRACT.md#will-it-work-on-an-ordinary-ipad) with distribution builds, Developer Mode off and wireless fallback excluded before advertising plug-and-play USB. Physical unplug, direct iPad offload to media, real hardware failure, long-duration mixed drives, manual VoiceOver and a full release gate remain separate checks. The shipping copy scheduler and app icon were left unchanged.

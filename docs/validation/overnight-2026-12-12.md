# Recovery, verification and Remote

December 11–12, 2026 Eastern · Local checks on the ParaShoot branch starting at `74713abb`

## Handoff

**0.2.19 (32) · Development only.** The most recent full engine, Mac, iPad simulator and iPhone simulator runs below total 3,043 passes, 207 skips and zero failures. The last Mac, mobile and engine changes covered by those full runs were `37ffa261`, `582174ff` and `22226a65`, respectively. The unsigned Mac, iOS device and iOS simulator Release builds passed at that point. **Those totals predate the [final saved-checksum changes](#checking-a-backup-again).** Run the full local checks again before distribution. No distribution build was uploaded.

**Final code at `04b48467`.** The last focused checks passed 133 engine tests, 79 Mac tests and 54 offline script tests. These overlap earlier runs. The changed Swift files passed targeted iOS checks. No linked mobile build or full suite was repeated after the final fix. The last changes keep a recovered clip in subsequent checks, refuse stale reports or files and refresh the saved checksums when the operator picks the same folder again.

The [combined cart run](remote-parashoot-cart.md) is still open. The highest priorities are a cable-only reply with Developer Mode off, unplug and reconnect, and a verified two-drive transfer with a real receiver and two disposable cards sharing a name. Also repeat the [intermittent exFAT refusal](#engine-and-offline-release-checks) on scratch media. Keep production cards disconnected and cancel all erase prompts.

## What the tests found

| Scenario | Reproduction and expected result |
| --- | --- |
| Two attempts share a transfer ID | The original startup code rewrote the disposable journal and moved a pending report. The revised loader refuses that history before recovery touches either file. The owner must be unambiguous. |
| Several reports have similar names | Recovery groups each report by parent directory and complete filename stem. A report named `Day.json` cannot claim `Day.2.pdf` or `backup-Day.pdf`. Ambiguous or repeated paths stay pending. |
| An older queue has no backups or repeated backups | Edit and Start refuse the affected entry. Other records remain available. A separate case uses different stored URLs with bookmarks resolving to the same directory. A newly detected card cannot inherit conflicting template identities. |
| A result says verified but its evidence is missing or contradictory | Six synthetic cases originally produced success. The second backup had a missing, empty, blank or conflicting checksum, a conflicting size or a negative size. Agreement is checked per source path, independent of the coverage and Finder metadata checks. History keeps the original evidence. A stale completion cannot grant an erase claim or a ParaShoot handoff. |
| A recorded size cannot be represented | The queue and finished row keep the file count and omit the size. Scans reject impossible totals. A missing estimate stays unknown and a real zero-byte count remains valid. Nonfinite progress carries no percentage. |

A second check exercised the **Backed up before** hint when a card returns. I used the engine at `6ac8f339`, a synthetic completed transfer with two destinations and a separate saved copy for each change. The original showed the hint for the intact record and all seven damaged variants.

| Change to the saved copy | Required behavior |
| --- | --- |
| Remove one checksum or change its value | Withhold the hint in both cases. |
| Repeat a run destination, or drop a destination together with its rows and plan | Require one run destination per recorded backup and assign every row exactly once. |
| Give two distinct source files the same output on each drive | Reject the duplicate output even though the file counts agree. |
| Keep the success label alongside a failed re-copy or a source read failure | Neither case can count as verified. A successful re-copy with a matching checksum still counts. |

I ran the same eight-case probe against `82ffe18c`. Only the intact record showed the hint. All seven damaged records remained readable as historical attempts. The focused Swift Testing run passed all 45 cases in five suites, covering completion verdicts and the Finder metadata journal.

The evidence check compares existing records. It does not reopen the media or prove that every stored checksum is authentic. The reproductions used synthetic data. This run accessed no tester data.

### Project reports at `af88392b`

On the same synthetic two-backup project I changed the second copy of a RAW file while preserving its verified status. Both live finalization and an export of the saved card originally accepted seven bad variants. These included a different or negative size, a read failure, a stale pre-failure digest, an unsuccessful retry and two ways to point the RAW file at its sidecar’s output. The report now requires the engine’s evidence checks and one distinct recorded output per file. A recovered retry with matching evidence still qualifies.

A second reproduction changed a Finder skip added after the initial scan. Export had retained a safe card in eight cases, including a missing row on one or both backups, duplicate rows or saved paths, a different backup or folder, an unrelated movie and the wrong counted total. The saved list now needs a matching row on every backup. The test keeps the original result rows available for diagnosis. Neither check reads a disconnected disk.

The first focused Mac run failed 50 expectations across the project checks and the waiting labels. The revised run passed all 83 tests. The separate Finder check initially failed 22 expectations and passed all 98 tests after the fix. Both runs include controls for previously valid evidence.

### ParaShoot at `7efc5bc5`

Four injected cases failed eight expectations. An extra callback during receiver setup could run the same handoff twice. A scratch pipe accepted a second write and an open reader received a write even after its pipe was removed and replaced. A simulated blocked final check kept the caller waiting after receiver preparation. The previous live sender already refused a late write, but its timer no longer covered that final wait.

The Mac now reserves the running attempt before waiting and allows one write on a still-linked pipe. Receiver preparation and the final check of the card and backups share a five-second deadline. A timed-out check leaves the recorded verification intact and instructs the operator to review the card. The worker retains its drive slot until the blocked call actually returns.

The focused and full Mac checks passed. The full run covered 16 handoff scenarios plus separate tests with disposable pipes. A delayed successful reply after cancellation produced no request. These checks use an in-memory receiver or local scratch pipe. The [receiver limits and physical checks](parashoot-2026-12-11.md#limits-to-verify-before-distribution) still apply.

### Seeing the result after reconnect

The paired simulator runner now accepts `--parashoot-timeout` to delay the simulated receiver for twelve seconds. It cannot run alongside the simulated success flag. The desktop test checks for zero requests and the Mac timeout message. The controller checks the verification and handoff messages after reconnecting. Python 3.12.16 passed 120 of 121 offline tests with one skip. Python 3.9.7 passed all nine single-algorithm tests, including that skipped case.

The first iPhone 14 simulator test dropped the reply to Start. The Mac verified the copies, sent nothing and passed. The controller reconnected and its connection check succeeded. The test could not find the verification message in the visible part of the form within eight seconds.

Remote now puts **Last finished transfer** beside the connection and History controls while the Mac is idle. A live operation takes priority. A handoff notice starts on its own line. On a fresh iPhone 14 simulator the same stalled-receiver and lost-reply test passed on both sides. The phone found the verification and “Nothing sent” messages before scrolling. Start stayed disabled until the operator reviewed History and acknowledged the lost reply. The Mac confirmed one verified transfer, unchanged earlier bytes, a timeout notice and zero requests.

The iPad Pro simulator ran the changed-plan case with a responsive simulated receiver. After the new Start, the controller reconnected and showed verification plus “Request sent to ParaShoot” without scrolling. The Mac confirmed one request. Both sides passed one test. All three temporary simulators from these checks were removed. No physical device or installed ParaShoot app was involved.

### Interrupted transfers and background time

A Swift probe decoded the largest finite Double from JSON. The old integer conversions for a saved phase duration, a background estimate and a progress sample all exceeded their destination ranges. I checked representability without deliberately crashing the app. The initial regression run also failed seven expectations for negative durations, long hour labels, short warnings and the blanket statement that iOS pauses a copy.

The new tests replay a saved interrupted transfer with a reversed clock and an unrepresentable copy time. History keeps the interrupted verdict, withholds Eject and shows the valid verification time. It never rewrites the saved timing fields. A real zero remains distinct from unavailable data. The progress model also drops impossible byte updates and withholds unrepresentable estimates.

[Apple documents when the short background estimate is valid](https://developer.apple.com/documentation/uikit/uiapplication/backgroundtimeremaining). BitMatch now checks the app state, the active foreground request and continued processing before reading it. Ending a transfer clears the estimate. A short warning says “Less than a minute” instead of rounding up, and a late permission check cannot post a warning for an earlier monitor. The large values are injected fixtures. No physical iOS timeout or termination was induced.

At `f91b4e93` the 87 focused Mac cases passed. The full Mac result showed 1,827 passes and 43 skips. On the same simulator build, iPhone 14 and iPad Pro each passed 112 with 32 skips. All three Xcode summaries showed zero failures. The iOS tests include a foreground request, injected background states and invalid progress samples. The request test permits a simulator scheduler refusal. An actual grant and expiry still need an on-device run.

### Which backup has the file?

The first focused run failed 29 expectations across two of 173 tests. Seven failures were in the live check before reports, project finalization and ASC MHL. The check originally accepted different source files on the two backups, two files sharing one output, a repeated root, a repeated root under an alias, an incomplete list of run destinations, a row naming the root itself and a row under overlapping roots. These are synthetic plan checks. They do not establish that a real transfer wrote an incorrect report.

The live check now uses the same saved-plan validation as History with a temporary copy of the record. Only the current results and the Finder files skipped at Start can affect that check. The plan and executor suites passed 82 cases with six skips. An intentional change to a skipped Finder file still reaches the final failure check.

The other failures came from replaying an interrupted attempt. Two folders named Shoot looked identical. Conflicting checksums or sizes still gave credit for verified bytes. Two source files could claim one output, and a repeated destination could count the same row twice. The revised view identifies the folders separately and flags uncertain results. It keeps independent good copies visible. An unknown pending count has its own explanation, and the raw history remains available.

After those changes one existing fixture still expected 300 verified bytes for a 100-byte and 200-byte copy of the same source. The sum test now uses different files. A separate test keeps the conflicting pair and checks that only an unrelated 12-byte file contributes to the verified total.

The first full Mac rerun caught an Eject fixture that carried a destination name without an output path. The positive fixture now names its file. Separate negative cases cover no path, a path naming the root and a different backup with a similar prefix. None can enable Eject.

On `582174ff` the Mac passed 1,831 tests with 43 skips. The iPhone 14 and iPad Pro simulators each passed 112 with 32 skips. Separately, the two opt-in recovery capture tests ran on all three targets and passed six times in total. These are additional executions of cases skipped in the ordinary suites. The text checks covered both backup numbers, the conflict notice, unverified files and a missing pending count. I reviewed the actual 320-point phone, 430-point Mac and 760-point tablet captures. Each showed both folders and the full warning without clipping. The fixtures used isolated history and no physical media.

## Remote on a distribution build

The connection check now works outside Debug so a tester can request a fresh History page without a debugger. A valid empty page counts. Invalid payloads and replies from earlier sessions do not. The sheet shows interface types and elapsed time. Only Debug builds log path events.

The [previous development runs](physical-remote-2026-12-11.md) used Developer Mode. Use the [ordinary iPad check](../REMOTE_PROTOCOL_CONTRACT.md#will-it-work-on-an-ordinary-ipad) and [combined cart checklist](remote-parashoot-cart.md) before making a cable-only claim. A real receiver, two disposable cards with the same volume name, two backup drives and physical cable removal remain separate checks. Never approve an erase during the test.

### Permission and reconnection

The Mac tracks each advertisement separately. A waiting advertisement can recover in place. A terminal failure schedules another attempt after 3, 6, 12, 24 and then 30 seconds. Reaching ready resets the delay. Removing the controller, closing an invitation or disabling Remote cancels its pending retries. A retry keeps the original invitation deadline.

[Apple’s local network privacy guidance](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) describes the explicit path and Bonjour signals for local network denial. BitMatch lets a pending system prompt finish during the connection attempt. A generic operation error alone cannot tell us that privacy settings caused it.

### When discovery cannot start

Two new Mac cases failed before `37ffa261`. The first injected an error while creating the listener for one saved device. Remote switched off and the second device lost its listener too. The second paired a test controller over a local connection. I injected a failure after the Mac saved the new pairing in an isolated store. The controller lost the approval reply and read a cancellation.

The Mac now retries a creation failure for just that pairing. It sends the approved key over the existing invitation connection while discovery recovers. A test with two remembered devices checks the unaffected listener, successive delays, the privacy message on an explicit denial and cancellation of a pending invitation. The other test checks that the controller receives the same pairing the Mac saved and discovery becomes ready after the retry. No real pairing credentials or network settings were changed.

The focused Mac network run passed 10 cases and skipped the opt-in mobile walkthrough. The full Mac result confirmed 1,833 passes, 43 skips and zero failures.

## Local validation

The engine checks use the native arm64 Swift build system, one job and separate XCTest and Swift Testing runs. App checks use the project schemes and app-hosted test bundles with parallel testing disabled. Counts exclude reruns of the same tests.

- The first duplicate-ID regression failed six assertions. All 79 startup tests passed after the fix. All six prepared-resource tests passed, including the shared bookmark case.
- The first verdict regression failed 12 assertions across six cases. The engine run also found a positive offline-remount fixture that supplied no checksum for its copied clip. The fixture now distinguishes the verified clip from the skipped Finder file.
- The first Mac run exposed two project fixtures using the same folder as both backups, a manual clock that could expire an in-flight write before testing a lost reply, and a thumbnail test that could start before the cancelled decoder released its worker. The revised fixtures use separate folders, wait for write completion where a reply is the subject of the test, and synchronize with the serial decoder. The stalled-write test still expires the write.
- The next Mac run caught five tests that still treated a verified label as adequate evidence. Revised positive fixtures supply a checksum. Negative checks include forcing a legacy exclusion flag into a disposable saved journal and verifying the next entry remains paused, as well as checking Eject stays unavailable when a successful status lacks a digest.
- The simulator runner previously checked only the destination prefix. Mocked invocations showed that conflicting platform arguments could reach Xcode. It now requires an unambiguous simulator target and pins the simulator SDK. Physical runs still require the isolated cart runner.

### Engine and offline release checks

- Engine revision `2b09a165` passed 415 XCTest cases with 93 skips and 566 Swift Testing cases with seven skips. Zero failures. These totals include the added bookmark, verdict and journal regressions. XCTest used disposable disk images for remounts. Opt-in physical, large-file and external-verifier checks are outside this result.
- At `82ffe18c` all 569 non-skipped Swift Testing cases passed and seven were skipped. The first XCTest run had 414 passes, 93 skips and one unexpected refusal in `testLegacyRecordGainsFileIDThroughSameMountReauthorize`. After renewing an older record on the original mount, BitMatch refused the remounted exFAT image as unavailable. All three single-test repeats and the complete 508-case XCTest rerun passed with the same binary, including the different-card checks. The refusal remains unexplained. No volume, folder or creation-time checks were relaxed. Repeat this case on a disposable physical card before release.
- The next engine run includes the verification scope check and new failure diagnostics for the exFAT fixture. Swift Testing passed 570 of 577 cases with seven skips. XCTest passed 415 of 508 cases with 93 skips. The previously intermittent remount test passed in 8.037 seconds. Ten further single-case runs with the new diagnostics each mounted fresh disposable disk images, ran the named test and passed. The refusal has not repeated. Its cause remains unknown.
- With the same-drive warning change the engine passed 571 Swift Testing cases with seven skips and 415 XCTest cases with 93 skips. The exFAT same-mount reauthorization case passed in this run. An intermittent refusal still warrants the scratch-media check.
- A legacy Quick result marked “Match” without a digest exposed a missing PDF warning after the checksum rule changed. Quick reports explain the size-only check independently of the checksum. A saved Standard result without evidence keeps its original status in the raw export. History withholds the verification claim.
- Six simulated clean exits with missing, skipped or failing controller or station tests previously went undetected. The simulator runner now reads the two independent Xcode result summaries and requires exactly one passing case on each side.
- The update-feed tests originally failed at a missing fake GitHub command. The revised fixtures exercise both fetching and rendering the notes. The publisher also refused blank notes in both places after two whitespace-only cases exposed the gap. These tests stub GitHub, signing, the site checkout and pushes.
- The default Python 3.9.7 lacked descriptor-relative filesystem APIs and failed the drive-runner tests. Homebrew Python 3.12.16 passed 110 of 111 offline script tests. The remaining test required the xxhash module. The nine single-algorithm fixture tests, including that media recomputation, passed with the default interpreter. That covers 111 distinct offline checks, including the simulator and physical cart runner guards. No filesystem protection was disabled.

### App checks

| Target | XCTest passed / skipped | Swift Testing passed / skipped | Failures |
| --- | ---: | ---: | ---: |
| Mac, arm64, revised app | 370 / 40 | 1,442 / 3 | 0 |
| iPad simulator, iOS 27.0, initial pass | 4 / 26 | 103 / 6 | 0 |
| iPhone 14 simulator, iOS 27.0, same build | 4 / 26 | 103 / 6 | 0 |
| iPad simulator, iOS 27.0, revised app | 4 / 26 | 104 / 6 | 0 |
| iPhone 14 simulator, iOS 27.0, revised app | 4 / 26 | 104 / 6 | 0 |
| iPad simulator, iOS 27.0, route fallback | 4 / 26 | 105 / 6 | 0 |
| iPhone 14 simulator, iOS 27.0, route fallback | 4 / 26 | 105 / 6 | 0 |
| Mac, arm64, Remote setup changes | 370 / 40 | 1,448 / 3 | 0 |
| iPad Pro 11-inch simulator, iOS 27.0, Remote setup changes | 4 / 26 | 105 / 6 | 0 |
| iPhone 14 simulator, iOS 27.0, Remote setup changes | 4 / 26 | 105 / 6 | 0 |
| Mac, arm64, project proof and folder labels | 370 / 40 | 1,451 / 3 | 0 |
| iPad Pro 11-inch simulator, iOS 27.0, project proof and folder labels | 4 / 26 | 105 / 6 | 0 |
| iPhone 14 simulator, iOS 27.0, project proof and folder labels | 4 / 26 | 105 / 6 | 0 |
| Mac, arm64, ParaShoot deadline and Remote result | 370 / 40 | 1,452 / 3 | 0 |
| iPad Pro 11-inch simulator, iOS 27.0, Remote result | 4 / 26 | 105 / 6 | 0 |
| iPhone 14 simulator, iOS 27.0, Remote result | 4 / 26 | 105 / 6 | 0 |
| Mac, arm64, timing and background checks | 370 / 40 | 1,457 / 3 | 0 |
| iPhone 14 simulator, iOS 27.0, timing and background checks | 4 / 26 | 108 / 6 | 0 |
| iPad Pro 11-inch simulator, iOS 27.0, timing and background checks | 4 / 26 | 108 / 6 | 0 |
| Mac, arm64, plan and recovery checks | 370 / 40 | 1,461 / 3 | 0 |
| iPhone 14 simulator, iOS 27.0, plan and recovery checks | 4 / 26 | 108 / 6 | 0 |
| iPad Pro 11-inch simulator, iOS 27.0, plan and recovery checks | 4 / 26 | 108 / 6 | 0 |
| Mac, arm64, delayed discovery during approval | 372 / 40 | 1,461 / 3 | 0 |

The revised app matches `fa1f589a`. The Mac Xcode result had 1,812 passes, 43 skips and zero failures. That run includes the Quick PDF, live counts, transfer history, restored queue, duplicate output, menu bar and Remote connection checks.

Each simulator ran 140 tests of the revised app, including the installed app’s discovery and camera declarations. The iPhone reused the iPad simulator products via `test-without-building`. Both Xcode result summaries confirmed 108 passes, 32 skipped and zero failures. The additional Mac tests injected a denied network, a temporary wait and repeated discovery failures, including revocation and cancellation. This measures the state transitions without changing either device’s system permissions.

After `7695fa2b` both mobile Xcode results had 109 passes, 32 skips and zero failures. A deterministic test covers an advertised interface failing immediately or timing out, a single automatic fallback, a late callback from the discarded route and suspension. The change is confined to the controller and its tests.

The initial simulator build predates the new advertisement recovery and prior-backup changes. It compiled the paired UI walkthrough. The unit test bundle checked the read-only reply, reconnection and interface changes. Six Swift Testing cases needed a ProRes decoder unavailable in the simulator. Hardware and other opt-in cases remain outside this run.

### Paired simulator checks

The first paired iPad run paired successfully, requested live History and closed Remote. After reopening Remote, the Start control failed to reappear within 15 seconds. The Mac saw no completed copy. This was the simulator loopback route, with an in-memory ParaShoot receiver. The previous physical runs and the separate passing app suites do not cover this failure.

The controller network log showed that the second discovery advertised a wired interface. The connection bound to it failed to resolve a viable path and stayed pinned until the 15-second timeout. The revised controller gives that preference two seconds to establish an authenticated connection. On failure or timeout it cancels just that attempt and asks Network to choose a route using the saved key. A healthy connection, the invitation approval timeout and pending Start IDs remain untouched.

The repeat used the same iPad simulator and a fresh invitation. A one-run test step removed the failed walkthrough’s own temporary pairing via **Forget this Mac**. That step was removed from the source. Both Xcode result bundles confirmed one passing test each. The UI began waiting for Start at 37.97 seconds and found it by 40.05 seconds. The walkthrough reopened the saved pairing, checked History, preserved the previous card’s file, made one verified copy in a new folder, survived a station restart and confirmed one simulated ParaShoot request. This measures the controller UI under simulator conditions. It is not a cable speed measurement.

The iPhone 14 simulator ran `7695fa2b` with the Mac’s first Start reply deliberately dropped. The controller kept Start disabled, recovered after a station restart, offered **Review Mac history** and cleared the warning after acknowledgment. Mac and iPhone each ran and passed one test. The Mac verified one copy in a new folder and preserved the original file. The receiver was simulated and received exactly one request. Both simulator runs finished by forgetting their test pairing.

The final Mac and iPad Pro simulator walkthrough used `37ffa261` with `--change-start-plan --parashoot-timeout`. The new plan needed a fresh Start. After a simulated receiver delay and a station restart, the iPad showed verification and “Nothing sent” before scrolling. The Mac checked the earlier file, both new outputs, a single journal entry and zero handoff requests. Each Xcode result contained exactly one pass. The controller forgot the pairing and the disposable simulator was removed. This run used no real receiver or USB cable.

### Remote setup changes in flight

The original Mac host forwarded eight simulated requests to its coordinator after the setup shown on the controller had changed. The test changed verification to Quick, toggled reports, ASC MHL or Finder file handling, selected ParaShoot or ejection, or added a waiting card. A second test changed the backup behind a waiting row without changing its title, ID or backup count. Both Start buttons reached the simulated coordinator using the old revision. These tests used scratch folders and a simulated coordinator.

The revised host checks the settings used by each action. Both Start buttons account for changes to the waiting plans, including saved edits that leave the screen text identical. Two display cases now distinguish a same-named subfolder from the card root and identical backup folder names on different drives. Local folders can use their Mac backup position without disclosing parent directories.

The first regression run found 19 failed expectations. With the waiting-row edit cases included, the second found 33. The first revised build caught an actor isolation error in the drive label lookup. After the fix, all 59 in-process and snapshot cases passed. The full Mac run passed 1,818 tests with 43 skips and zero failures. After strengthening the re-registration test and expanding the paired fixture, 67 targeted Mac checks passed with one opt-in walkthrough skipped. The walkthrough ran separately.

On clean iPhone 14 and 11-inch iPad Pro simulators, the updated mobile test bundle passed 109 tests per device with 32 skips and no failures. On the iPad, the station changed its ASC MHL setting after receiving Start and before admitting the command. The iPad showed **The Mac declined Start**. Dismissal did not start a transfer. A second tap started one verified transfer to two temporary folders called `Shoot` on the same disk. Only the second contained an earlier `card`. The test checked both selected backup labels, `card-02/A.ARW` and its contents on each target, unchanged earlier bytes, a station restart, History and one simulated ParaShoot request. Each side passed one UI or host case. These folders exercise naming and selection. They do not demonstrate independent backup drives.

The first iPhone 14 walkthrough stopped before Start. The same-drive warning and second backup pushed Start outside the lazy form’s visible rows. The diagnostics showed the connected station, both selected labels and `card-02`. The station timed out without a completed transfer. The revised UI test checks live station identity on first connection and on reopening Remote, then scrolls to the actual button. It still requires Start to be reachable, both labels selected, and the proposed folder visible before tapping.

The repeat used a fresh iPhone 14 simulator and dropped the Mac’s successful reply to Start. It passed one case on each side. The phone waited for a live reply after reconnection, withheld another Start, opened **Review Mac history** and accepted acknowledgment. The Mac verified both new files, unchanged earlier bytes, one transfer and one simulated request. The iPad and iPhone runs covered different failure cases. Neither used a real receiver or measured physical USB behavior. All three disposable simulators were removed.

The simulator script now accepts `--change-start-plan` or `--drop-start-reply`, never both. The expanded offline script suite covered 120 distinct tests. Python 3.12.16 passed 119 with one skip. Python 3.9.7 passed all nine single-algorithm tests including the skipped xxhash case.

**Same-drive folders.** The iPhone run exposed a warning naming both folders as Shoot. A four-folder test then reproduced the ambiguity across two groups. The warning now names duplicate folders by their positions in the selection, including nonconsecutive positions. Waiting cards count backup folders. A resolved shared drive still counts once. Unresolved storage keeps the existing uncertainty note. All eight focused policy tests passed.

I repeated both paired checks with the folder labels change. The iPad run changed the plan before Start. The iPhone 14 run dropped the first successful Start reply. The controller and Mac each passed exactly one case per run. Both controller logs contained “Shoot (Backup 1) and Shoot (Backup 2) appear to be on the same drive — they count as one backup” and the new folder preview. The walkthroughs still verified the copied bytes, earlier file preservation and a single simulated handoff. Both disposable simulators were removed.

### Release checks

The first device build exposed warnings in the ProRes preview callback and the handling of a space-pause result. At `d27fcebe` the decoder passed isolated Swift 6 checks with warnings treated as errors against the macOS and iOS SDKs. Two workers decoded 32 frames on the Mac with the expected color and size. ProRes LT, HQ and 4444 fixtures at 64 × 64 produced 32 × 32 previews. The 64 × 48 LT fixture produced 32 × 24 previews. All 36 FanOut tests passed, including the space-pause check.

All three unsigned Release builds succeeded at `d27fcebe`, `2f37a35a` and with the app sources in `37ffa261`. Each used one Xcode build job. The only warning in each log came from the App Intents metadata tool skipping extraction because the app has no App Intents dependency.

| Product | Architectures | Checks on the built product |
| --- | --- | --- |
| Mac | arm64 | Remote settings text, local network purpose and Bonjour service present. |
| iOS simulator | arm64 and x86_64 | Both device families, Remote declarations and **Check connection** present. The device archive checker correctly rejected the simulator platform. |
| iOS device | arm64 | The device checker accepted the product ID, both device families, version fields, Remote and background declarations, and the tracking, collection and API reason declarations in the privacy manifest. **Check connection** was present. |

Spot checks of the executables found none of the selected Debug path log formats or UI test invitation variable. This was a compilation and bundle check. It does not establish signing, distribution, Intel Mac compatibility or operation on a physical device with Developer Mode off.

Before `ce3dcf14`, simulated invocations showed a mistyped dry run could select upload and Git failures could still allow the export to proceed. Eight new offline tests cover these paths, previous export preservation on checkout failures, unexpected device metadata, Mac version mismatch and local review labels. Only stub commands were used for Git, archiving, signing, export and notarization. The TestFlight script still uploads when invoked without arguments. See the [release instructions](../../DEVELOPMENT.md#iphone-and-ipad-release-checks).

The expanded offline script suite ran 119 tests with Python 3.12.16. 118 passed and one xxhash case skipped. The nine single-algorithm checks then passed with Python 3.9.7, including that case. This covers all 119 distinct script tests.

**Paired product inspection.** With fake archive and export commands the original iOS checker accepted ten bad cases. They included a Boolean in place of a device family, wrong platform or package metadata, a wrong or missing executable and incomplete privacy declarations. All 13 focused tests passed under both Homebrew and system Python after the fix. The latest full offline run covered 126 distinct tests. Python 3.12.16 passed 125 with one skip and Python 3.9.7 passed all nine single-algorithm tests, including the skipped case.

The [paired checker](../../DEVELOPMENT.md#check-the-remote-and-parashoot-builds-together) accepted the rebuilt Mac and device products with the explicit `--unsigned` option. Both checkers rejected the simulator as a device build. The default paired check rejected the unsigned Mac app. Stubbed signature output covered missing sandbox or network access, a broad file exception, a debug entitlement and missing or unreadable entitlements. Actual signed products still need testing. No release script was run against a real signing identity or export destination.

### Preserving a prior TestFlight archive

Five isolated script tests exposed eight failed checks and an unreadable options plist. A new attempt could delete an older archive, symbols and IPA before Xcode succeeded. A local export and an upload used the same options file. Changes to the Git revision or checkout during archiving, a different requested build and a successful command with no IPA all went undetected. A provisioning profile name containing an ampersand produced invalid XML.

At `8977b1e2` all 19 release entry tests passed with a fake home, fake credentials, stubbed tools and scratch products. Each run uses a private folder. The script checks the commit and requested build before export. Dry runs check the local package, including missing, unreadable, multiple and mismatched products. The updated checker accepted the unsigned device app and refused the simulator. The paired check also passed with `--unsigned`. No Apple signing or upload command ran against a real account. A real signed IPA and the signed Mac entitlements remain open.

### Mac packaging and update feed

At `17d55f21` I forced failures during signing, notarization, DMG creation and Gatekeeper assessment. The original script lost the earlier archive, symbols and exports in all four cases. A successful rebuild also discarded the prior files. The revised script stages each attempt separately and verifies the image and checksum before moving the products. Six focused packaging tests passed. They include forcing each of the eight file moves to fail independently and checking that the previous set returns. Power loss during replacement may still require manual recovery from the run folder and its `previous` directory. The archive, ZIP, image and checksum can be at different stages of replacement after a hard stop.

At `8db8f33d` the feed script compares the published GitHub DMG to that completed local build before signing the private download. The original accepted a missing checksum, the wrong filename, changed local bytes, a missing download, different same-size bytes and an incorrect signed length. All 13 focused feed checks passed after the change, including a local rebuild after the initial snapshot. These tests used disposable fixtures and simulated Apple, GitHub, Git and Sparkle commands. No feed, release or signing account changed.

### Physical test isolation

At `e0778d46` the physical runner now checks the Mac and mobile plans before contacting hardware. Seven original failures covered an unexpected dependency, another test bundle, an extra UI target, destination artifacts, the normal Mac app, a non-isolated embedded test and simulator metadata in a device folder. All 14 guard tests passed. The [offline check](physical-remote-2026-12-11.md#reproduction) passed on saved native Mac and iOS development products. They predate the revision markers, so their common source revision remains unconfirmed. I also checked the new build script with a disposable Git revision and stubbed Xcode. Both markers matched. This did not rebuild or reinstall either app.

The final targeted offline run passed all 54 release, appcast and cart-runner tests with system Python.

### Checking a backup again

At `b5e889e8` the engine checks for a change in the JSON report set, the bytes of the reports and the presence and contents of their checksum files before and after reading the media. It also checks that the files just read still have the same identity, size and change times at the last check. This adds reads of the evidence and metadata. It does not hash all the media twice or monitor it after returning a verdict.

The old code returned intact in 15 disposable cases. I changed, removed or added a JSON report or companion checksum file before Check or after the media read, and separately overwrote, replaced or removed a clip after its digest was calculated. The first fix caught all 15 changes but gave a generic error on both manifest removals. Refreshing the retained URL metadata fixed that. All 71 focused tests in the saved checksum, classic MHL and ASC chain suites passed. They include a new report superseding a previously selected inventory, a fresh discovery after a companion appeared and a stable content change that still reports the affected clip.

### Recovered clips in a later check

A two-clip JSON reproduction exposed a second false match. When the first copy failed readback but a retry verified, the old report added the first failure to the final status. Check treated the recovered clip as an unrecorded extra. I changed only its contents and Check still called the backup intact. The original three focused tests failed 18 expectations, including cases with conflicting retry or readback evidence.

The JSON now records the first copy’s marking and retry outcome separately from the final status. A later Check must include a verified retry. An older status that combines verification with a failed-copy note lacks a reliable final outcome. Check asks for another comparison instead of declaring the smaller set intact. The original reports remain unchanged. For a fresh selection after any change, choose the same folder again in [Check](../GUIDE.md#check-existing-backups).

At `d2649a78` all 133 focused Swift Testing tests in 12 engine suites passed. This run includes the stale-report checks, a real retry with a one-time injected corruption in a temporary file, later detection of a changed recovered file, unresolved failure evidence, the manifest and CSV checks, Finder metadata, completion, classic MHL and ASC chains. It overlaps the earlier 71 tests. The engine build still reports existing test warnings and a warning about the native build-system option.

At `04b48467` Xcode recorded 79 passes, no skips and no failures across the five selected Mac suites (17 XCTest and 62 Swift Testing). The result bundle lists `choosingTheSameFolderRefreshesChangedChecksums()` as passed. That test updates a scratch JSON report after discovery, requires the first check to stop without a verdict and chooses the same URL again. The new check matches the clip and leaves it unchanged. The other cases cover compare flows, measured bytes, report examples and status presentation.

I also type-checked the three changed engine files and the shared coordinator with Xcode’s Swift frontend using the project’s arm64 iOS simulator source lists. That coordinator check used the existing Debug engine module. For the arm64 device SDK I then generated a temporary module from all 66 current engine sources, skipping non-inlinable function bodies without type declarations, and type-checked the coordinator against it. My first direct frontend invocation lacked the Xcode macro plug-ins. Using the Swift driver and its plug-in paths fixed the invocation. Neither step signed or installed an app. Repeat the linked mobile builds, iPhone and iPad suites and physical drive check on the final branch.

### Reproduction

Run the longer suites separately on a Mac with Xcode. The package tests use disposable disk images. The script tests use stub commands and scratch folders. Substitute your own disposable, unpaired simulator names and installed OS version. Choose a Python with descriptor-relative filesystem support. Recomputing xxh64 also requires the xxhash module.

```sh
arch -arm64 swift test --package-path Packages/BitMatchEngine --build-system native --jobs 1 --no-parallel --disable-xctest --filter 'SavedChecksumCheckTests|ClassicMHLCheckTests|ASCMHLChainValidationTests|TransferCompletionVerdictTests|FanOutTests/recopy|IssueNinetyFiveTests|IssueNinetyThreeTests|FinderMetadataJournalTests'
arch -arm64 swift test --package-path Packages/BitMatchEngine --build-system native --jobs 1 --no-parallel --disable-xctest
arch -arm64 swift test --package-path Packages/BitMatchEngine --build-system native --jobs 1 --no-parallel --disable-swift-testing
./test.sh mac-test
xcodebuild -project BitMatch.xcodeproj -scheme BitMatch -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -jobs 1 CODE_SIGNING_ALLOWED=NO test -only-testing:BitMatchTests/ComparePresentationTests -only-testing:BitMatchTests/SharedCompareFlowTests -only-testing:BitMatchTests/ReportEvidenceBytesTests -only-testing:BitMatchTests/EvidenceGoldenTests -only-testing:BitMatchTests/ResultStatusPresentationTests
IOS_SIMULATOR_DESTINATION='platform=iOS Simulator,name=BitMatch iPad,OS=27.0' ./test.sh ipad-test
python3 -B Scripts/test-remote-cart.py --jobs 1 --destination 'platform=iOS Simulator,name=BitMatch iPad,OS=27.0' --parashoot --change-start-plan
python3 -B Scripts/test-remote-cart.py --jobs 1 --destination 'platform=iOS Simulator,name=BitMatch iPad,OS=27.0' --parashoot-timeout --change-start-plan
python3 -B Scripts/test-remote-cart.py --jobs 1 --destination 'platform=iOS Simulator,name=BitMatch Night iPhone 14,OS=27.0' --parashoot --drop-start-reply
python3 -B Scripts/test-remote-cart.py --jobs 1 --destination 'platform=iOS Simulator,name=BitMatch Night iPhone 14,OS=27.0' --parashoot-timeout --drop-start-reply
python3 -B -m unittest discover -s Scripts -p 'test_*.py'
/usr/bin/python3 -B -m unittest Scripts.test_release_entrypoints Scripts.test_appcast_minimum Scripts.test_physical_cart_guard Scripts.test_remote_cart_guard
```

Use a private build folder for these compile-only checks. No connected devices or Apple credentials are needed.

```sh
builds=$(mktemp -d /private/tmp/bitmatch-release-check.XXXXXXXX)
xcodebuild -project BitMatch.xcodeproj -scheme BitMatch -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath "$builds/mac" -jobs 1 CODE_SIGNING_ALLOWED=NO build
xcodebuild -project BitMatch.xcodeproj -scheme BitMatch-iPad -configuration Release -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$builds/simulator" -jobs 1 CODE_SIGNING_ALLOWED=NO build
xcodebuild -project BitMatch.xcodeproj -scheme BitMatch-iPad -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$builds/device" -jobs 1 CODE_SIGNING_ALLOWED=NO build
/usr/bin/python3 -B Scripts/check_ios_release.py "$builds/device/Build/Products/Release-iphoneos/BitMatch-iPad.app"
/usr/bin/python3 -B Scripts/check_remote_pair.py "$builds/mac/Build/Products/Release/BitMatch.app" "$builds/device/Build/Products/Release-iphoneos/BitMatch-iPad.app" --unsigned
```

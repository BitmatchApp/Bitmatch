# Live card checks · December 11, 2026

## What failed

On `471c42f6`, a Mac transfer copied and verified one file. After another file appeared, the next source scan counted two files. The Remote snapshot still offered a positive verdict. Changing only the source or backup bytes while preserving the name and size produced the same result.

A later read failure withdrew the Remote verdict until someone hid the interrupted row. The original result then became the latest visible success. The Mac also accepted an eject request from the old row before the interrupted row was hidden. The test used a mock ejector. No actual erase or ejection was attempted.

## What now decides the verdict

- The transfer engine retains the original source file identities and the identities that supplied verified destination readbacks. A final check after report generation can prevent a late change from being saved as a successful transfer.
- The current card check is in memory. History retains the evidence of the original operation. A pending job withholds a live claim. Once another attempt reads the source or writes to the card, the old check is retired. Clearing a row, relaunching or reconnecting cannot recreate it.
- The Mac watches the source and output folders for filesystem events. iOS checks on return to the foreground. On iOS and when the Mac cannot start observation, a periodic check runs at 30-second intervals while the app can run. A changed selection, mount event or Remote reconnect triggers a check. Verified eject and ParaShoot repeat the check before dispatch. A refreshed verdict cannot trigger automatic ejection a second time.
- A new Remote Start cannot claim success from an already running queue. The command executor refuses competing Starts while it awaits the first one. A retransmission of the same request still gets the admission journal's recorded answer.

## Limits

The checks compare file lists, original folder identities, device and file identifiers, sizes, modification times and change times. They use the engine's Finder metadata rules and reopen the backup paths relative to pinned directories. These checks can invalidate existing evidence. They do not recompute every file digest. Silent damage or changes that leave all those fields unchanged can escape detection, particularly on filesystems with coarse timestamps. Filesystem notifications can also arrive late. No software check prevents a different program from writing after the last check.

The automated recovery cases include a failed journal flush after publication, interrupted write recovery, a reopened queue, cancellation and simulated lost Start replies. Physical power loss, cable removal under load, USB-only connectivity and the installed ParaShoot application still need the [cart test](remote-parashoot-cart.md). Time the checks with a large shoot and confirm that a slow check safely declines delivery if the ParaShoot deadline expires.

## Local results

The fixes through `ac7ed99f` passed the following local suites. Totals count executions across targets. Focused reruns and the separate stress, fault and UI runs below are excluded.

| Target | XCTest passed / skipped | Swift Testing passed / skipped | Failures |
| --- | ---: | ---: | ---: |
| Engine | 408 / 93 | 564 / 7 | 0 |
| Mac | 366 / 38 | 1,432 / 3 | 0 |
| iPhone 17 simulator, iOS 27.0 | 4 / 24 | 100 / 6 | 0 |
| 11-inch iPad Pro M4 simulator, iPadOS 27.0 | 4 / 24 | 100 / 6 | 0 |

**2,978 passed, 201 skipped, zero failures.** Skips include opt-in device, stress, snapshot and media decoder checks. The Release builds for macOS and the iOS Simulator succeeded without distribution signing.

- The four original reproductions now pass. The extended cases cover an idle source or backup edit, same-size edits with restored modification dates, removal of a mount, changed files during report settlement, a restored journal, a stale eject tap and recovery with a new successful verification.
- The standalone mobile test ran a real two-destination copy on both simulators. After one backup changed, returning to the foreground withdrew the live verdict. The source and the untouched backup retained their original bytes.
- A seeded 40-iteration Release soak checked 360 source hashes before and after transfers and 720 destination hashes. All matched.
- The APFS harness made one destination inaccessible on a disposable image. The other destination verified. A stale app-target filter was replaced with the engine XCTest filter, and the script now requires the named test to pass. All four cleanup tests passed.
- Both simulator walkthroughs paired with the Mac, transferred a disposable file and recovered the connection. Each left one verified journal entry and one simulated ParaShoot request. The previous copy with the same name stayed intact. The iPhone run deliberately lost the first Start reply. These simulator connections used the local machine and do not establish wireless or USB range or reliability.

### Repeat locally

Run the mobile suites and walkthroughs against dedicated simulators with no saved pairing. Set `IOS_SIMULATOR_DESTINATION` to the simulator under test. The final mobile suite runs used the same test target with one Xcode build job to limit local load.

```sh
./test.sh engine-test
./test.sh mac-test
./test.sh ipad-test
./test.sh release-builds
BITMATCH_SOAK_SEED=20261211 BITMATCH_SOAK_ITERATIONS=40 bash Scripts/run_soak_tests.sh
bash Scripts/run_apfs_fault_tests.sh
python3 -B Scripts/test_harness_cleanup.py
python3 Scripts/test-remote-cart.py --destination "$IOS_SIMULATOR_DESTINATION" --parashoot
python3 Scripts/test-remote-cart.py --destination "$IOS_SIMULATOR_DESTINATION" --parashoot --drop-start-reply
```

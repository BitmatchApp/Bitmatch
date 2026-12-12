# ParaShoot handoff validation

December 11, 2026 · Development work for [discussion #101](https://github.com/BitmatchApp/Bitmatch/discussions/101), based on `e5c9e821`. See the [operator guide](../GUIDE.md#parashoot-on-mac--development-builds).

## What ships in the branch

- Choose the action in Mac Settings. It defaults to **Do nothing** and preserves the existing **Eject automatically** preference. Only the Mac can opt in. A paired iPad or iPhone can start a Mac copy and see the last request status. It has no erase command.
- The queue, direct copy and project paths use the same post-journal check. The recorded whole-card verdict must be safe, including complete evidence on all requested backups and the check for previous source faults. A second pending job using the volume blocks the request.
- BitMatch compares the detected card from the start of this attempt with the current mount and the saved source. It requires a local, external, writable, removable or ejectable volume with a UUID at its exact mount root. The same card name or a successful subfolder copy is insufficient. A new detection ID, ambiguous identity or expired check stops the handoff.
- The [documented interactive API](https://help.ottomatic.io/en/articles/9934225-advanced-integrate-o-parashoot-using-the-api-and-cli) uses a named pipe. The Mac keeps App Sandbox and requests [one path exception](https://developer.apple.com/library/archive/documentation/Miscellaneous/Reference/EntitlementKeyReference/Chapters/AppSandboxTemporaryExceptionEntitlements.html) at `/Library/Application Support/ParaShoot/erase_mountpoint` relative to the account home. It never creates this endpoint, follows symlinks, runs the CLI or writes to the card.
- The Mac reserves one attempt before checking ParaShoot. Receiver preparation and the last check of the card and backups share a five-second deadline. The main actor rechecks the active transfer, setting, queue and detected card. Only then can one nonblocking write send the mount path through a still-linked pipe. Nothing is resent on reconnect, window opening, relaunch or failed delivery. The status is transient and leaves the saved verification verdict unchanged.

## Limits to verify before distribution

The vendor’s [OffShoot integration](https://docs.hedge.video/offshoot/integrations/parashoot) describes confirmation in ParaShoot. The public pipe accepts a path without a volume identifier, transaction ID or confirmation response. A matching signed process and user-owned pipe do not prove which process reads it. BitMatch checks the open descriptor for a removed link before writing. That check cannot rule out a rename or a receiver change during the write. A card can also be swapped after the write. Always check the actual card at the ParaShoot prompt. No success message in BitMatch establishes that an erase or eject happened.

The [vendor installer](https://ottomatic.io/o/parashoot/download/) reported a trusted package signature and notarization. Its application metadata identified ParaShoot 2.3.13, bundle `io.ottomatic.parashoot`, team `V8C6P76W5U`. The executable met the team and identifier requirement when checking the code only. A full static verification of the expanded payload reported invalid nested framework layouts. No installer or application was run. Verify the installed app separately. The running-process check in BitMatch uses the identifier and team with an Apple trust anchor.

## Physical Mac check

Use the [one-day cart checklist](remote-parashoot-cart.md) to record results alongside Remote. These steps give the detailed Mac expectations.

Use a spare card containing disposable clips, a separate verified copy of those clips, and two expendable backup locations. Keep working media disconnected. Use the sandboxed candidate app. Configure ParaShoot’s destinations in normal mode and leave Prep Mode off.

1. Choose **Send to ParaShoot** in BitMatch. With ParaShoot closed, verify a whole card. Expect one verified transfer, a manual-review message and no automatic ejection. Launching ParaShoot afterward must not replay anything.
2. Open ParaShoot. Start a new whole-card Standard transfer. After both backups verify, expect exactly one prompt for that card. Cancel in ParaShoot, check that the card is intact, and independently compare both backups with it.
3. Repeat from iPad Remote with the main Mac window closed. Confirm the request status on both devices. Reopen the window and reconnect the iPad. No second prompt should appear. Test again on a fresh attempt with the iPhone.
4. Try a subfolder, Quick, a cancelled operation, an interrupted destination, two jobs using the same card and a replacement card with the same name. Expect no handoff for any ineligible attempt. Never confirm an unexpected prompt.
5. Check the normal auto-eject setting separately after disabling ParaShoot. Test upgrades from existing Mac preferences, the final Developer ID signature and notarization. No erase is needed for the initial compatibility checks.

## Local checks

The three main runs completed with 2,861 passes, 171 skips and zero failures. Counts are test executions across targets. The separate checks below are excluded from these totals.

| Local command | XCTest passed / skipped | Swift Testing passed / skipped |
| --- | ---: | ---: |
| `./test.sh engine-test` | 408 / 93 | 564 / 7 |
| `./test.sh mac-test` | 363 / 38 | 1,423 / 3 |
| `IOS_SIMULATOR_DESTINATION='platform=iOS Simulator,name=BitMatch iPad' ./test.sh ipad-test` | 3 / 24 | 100 / 6 |

- All 41 focused tests passed. The Mac Settings capture with `TEST_RUNNER_BITMATCH_CAPTURE_WORKFLOW_SNAPSHOTS=1` passed and the enabled option and instructions were legible.
- Ran `python3 Scripts/test-remote-cart.py --destination 'platform=iOS Simulator,id=<simulator UUID>' --parashoot` on an 11-inch iPad Pro (M4) and again with `--drop-start-reply` on an iPhone 17 Pro, both on iOS 27 simulators. Each walkthrough passed with a real file transfer, one verified record, one simulated delivery and the status shown after reconnection. The lost Start reply caused no duplicate. The first iPad fixture used a temporary path under `/var` that differed from the resolved bookmark under `/private/var`. The fixture now uses the physical path. The production path comparison remains strict.
- Built the macOS Release configuration with an ad hoc signature. `codesign --verify --strict` passed for BitMatch. The signed build kept Hardened Runtime, App Sandbox and the single additional path exception. This was a local build without Developer ID signing or a notarization submission.
- An isolated sandboxed test app using the transport with a temporary pipe path delivered exactly one newline-terminated mount path to a mock reader. Access to an adjacent file was denied. The process check rejected a different signed program under the ParaShoot requirement. No request went to a real ParaShoot process.
- Mounted two disposable exFAT images in turn under the same name on macOS 27.0.1. Each bookmark resolved to the correct mount root. The volume UUIDs differed. Both images left `volumeIsInternal` unknown, which fails the external-volume requirement. Readers classified as internal or unknown will also need manual review. A physical external reader and an installed copy of ParaShoot remain untested. No physical card was modified.

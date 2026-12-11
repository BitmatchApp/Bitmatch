# iOS reliability and BitMatch Remote

December 11, 2026. Mike reported 21 TestFlight users and no reported issues. The repository’s changelog identifies the beta as 0.2.18 (31). The review used the local development tree based on `4d04c62e`, which identifies itself as 0.2.19 (32). The findings below come from source review and tests with disposable footage. This review had no TestFlight crash telemetry or tester device logs.

## Reliability findings

| Where | What could happen | Change and evidence |
| --- | --- | --- |
| Folder Check on iOS | Files could be readable under the selected parent’s grant while a separate security-scope request on the child returned false. Check could reject a valid folder. | Check now tries the filesystem operation and releases only scopes it acquired. The iOS regression compares two matching files, changes one to different bytes of the same size, observes the mismatch and checks that a missing file still throws. |
| Folder Check on all platforms | Two distinct directory entries with canonically equivalent Unicode names could replace one another in the comparison map. A clean result could omit an entry. | Check reports the ambiguous name and stops. The engine regression supplies both spellings through a directory listing so it also runs on filesystems that normally prevent the collision. |
| iOS Files picker | A second presentation could replace the first picker’s delegate and leave the caller waiting. Interactive dismissal also needed to finish the request. | Single- and multiple-folder selection now use the same retained delegate, reject overlapping requests, wait for a foreground presenter and finish each callback once. |
| iOS transfer lifecycle | Changing keep-awake or dimming preferences mid-copy could leave the device dim or auto-lock disabled. A delayed background-task launch could also report success without a matching active request. | Cleanup restores the captured display settings and a stale launch reports failure. System scheduling and brightness restoration still need a physical-device pass. |
| Remote card verdict | A verified subfolder on a card could be associated with the whole card. That distinction matters before ejection or erasure. | A current claim requires an exact card-root transfer, the current mount, and a fresh host session. A subfolder-only regression verifies that the whole-card claim is absent. |
| Remote history | A client could request evidence for a queued or running transfer, or offer a retry the Mac’s own library would refuse. | The host and the mobile history screen now use the Mac library’s action rules. Project cards needing review open in their project on the Mac. |

The earlier exFAT/FAT publication fix, empty-folder Check fix, and corrected background completion wording were already in the development tree. The December 8 changelog records the original exFAT failure on a physical iPad. Confirm the exact installed build when investigating any tester report.

**Same-named cards.** A new transfer now claims a fresh folder on every selected backup before copying. If one drive already has `A001` and another has `A001-02`, both use `A001-03`. Setup previews the new name and History records the folders actually claimed. A competing writer can change the final suffix. An interrupted reservation can leave empty folders. A retry reopens the recorded folders only after checking their identities. Older attempts without that evidence use fresh folders. A project with an occupied exact recipe stops so the operator can change the card number or backup location. [Existing field report](../TODO.md#ipad-device-session-december-8)

An interrupted direct write on exFAT or FAT can leave a partial file at the intended destination name. A retry into that folder can then stop on the existing file. For the physical pull-drive test, keep the card, retain the first attempt’s evidence and verify a fresh destination separately. Another open compatibility question is how independent ASC MHL verifiers treat the transfer-status marker on these volumes. [Recovery and interoperability findings](../TODO.md#reliability-review-december-8)

## Cart workflow

On the Mac, open **Settings → Remote**, enter the station name, enable hosting and choose **Pair a device**. On the iPad or iPhone, open **Remote**, scan the QR code or enter its 32 characters, then approve the device on the Mac. Choose the source and backups from the Mac’s available locations. Any new filesystem permission is granted on the Mac. Its main window can then close while BitMatch continues running in the menu bar.

The Mac runs Copy & Verify, owns the journal, and renders the reports. The mobile screen can prepare a project with a saved folder preset, stage a one-time card, start or pause a transfer, manage waiting cards, review the outcome and fetch a report. Reports over 512 KiB are exported on the Mac. Creating a custom folder recipe, reviewing a failed project card and changing off-site credentials use the Mac. Standalone mobile Copy & Verify, Check and Master Report still use the mobile device’s own storage.

The one-time invitation contains 128 random bits. Bonjour advertises a fingerprint. Approval creates a separate key for the device, and the Mac can revoke it. Apple’s Network framework provides TLS and local discovery. A disconnected or backgrounded controller must receive a fresh snapshot before it can present a current card verdict. [Protocol contract](../REMOTE_PROTOCOL_CONTRACT.md)

## Local validation

The Mac’s hidden-window regression closes a native window during a real copy, verifies that the journal and destination bytes are complete and reopens the result. The project regression holds a transfer open and checks that remote Start returns as soon as the Mac records a running journal entry. The network integration test pairs through Bonjour and TLS, verifies that Mac approval is required, runs a SHA-256 copy, compares destination and source bytes, exports the Mac’s JSON verdict, revokes the client and observes disconnection. Its Mac credential store is an isolated in-memory fixture. The cross-app walkthrough uses the mobile app’s Keychain. It drives the Remote screen against an app-hosted Mac station using temporary source and destination folders.

```sh
./test.sh engine-test
./test.sh mac-test
IOS_SIMULATOR_DESTINATION='platform=iOS Simulator,name=BitMatch iPad' ./test.sh ipad-test
python3 Scripts/test-remote-cart.py --destination 'platform=iOS Simulator,name=BitMatch iPad'
./test.sh release-builds
```

The engine, Mac app and mobile app run XCTest and Swift Testing separately. XCTest totals include skipped cases. The Swift Testing totals below are the runner’s reported inventory.

| Suite | XCTest total | XCTest skipped | Swift Testing total | Swift Testing skipped | Failures |
| --- | ---: | ---: | ---: | ---: | ---: |
| Shared engine | 501 | 93 | 568 | 7 | 0 |
| Mac app | 399 | 38 | 1,410 | 3 | 0 |
| Mobile app on iPad simulator | 27 | 24 | 101 | 0 | 0 |

Unsigned Release builds succeeded for macOS, the iOS simulator and the iOS device SDK. The device-SDK build was not installed on physical hardware.

The paired UI walkthrough passed separately on an 11-inch iPad Pro simulator and an iPhone 17 Pro simulator. Each simulator showed the proposed `card-02` folder before Start on a backup that already held the first card. It closed and reopened Remote, recovered the saved pairing, started the Mac copy, then took the host offline for eight seconds. The Mac verified the second card and the test checked that the first card’s identically named clip retained its original bytes. Both simulators displayed the reconnecting status and hid Start. They reconnected automatically, displayed the station name and opened the Mac’s report history. The Mac journal contained exactly one transfer. An earlier iPad run reached the connected status but timed out opening the report menu. Its isolated rerun passed. Hardware and opt-in cases account for many skips, including cases that require external drives or specific media.

Six folder-reservation regressions cover a shared suffix across two backups and SHA-256 verification, a retry after relaunch and a replaced directory, two queued cards and a fixed project collision, a legacy attempt without recorded folder identities, a competing writer, and a retry after remounting an exFAT disk image. All six passed. The image test used a disposable filesystem on the Mac.

## Follow-up on silent connections and interrupted reads

This pass started from `a239e7e9`. The client now closes a paired link after ten seconds without its first usable snapshot. Once live, the client checks freshness independently of the visible SwiftUI controls. A delayed heartbeat cannot revive expired state. A stalled socket write ends the command wait even when the transport has not returned. Reattaching needs fresh state and does not automatically replay an uncertain command. The [USB-C test procedure](../REMOTE_PROTOCOL_CONTRACT.md#usb-c-on-the-cart) describes the Debug-only interface diagnostics and their limits.

The file tests use disposable local folders. One replaces a scanned clip with a named pipe immediately before opening it. Both backups report a source read failure, then the final scan marks the card as changed. A separate test checks that destination read-back and checksum reads reject a pipe without waiting for a writer. This only covers opening the file. A normal drive can still stall during an actual read or write.

Another test preloads one backup with a matching clip and fails the other backup after its first 4 MiB. The existing clip retains its file identity and bytes and verifies successfully. The failing destination publishes no final file on the local temporary-file path. The overall verdict fails and the source stays intact. Direct publication on exFAT, FAT and SMB has different partial-file behavior and still needs recovery testing.

The follow-up runs used the same local commands as above for the engine and app suites. The totals include skips.

| Suite | XCTest total | XCTest skipped | Swift Testing total | Swift Testing skipped | Failures on final run |
| --- | ---: | ---: | ---: | ---: | ---: |
| Shared engine | 501 | 93 | 571 | 7 | 0 |
| Mac app | 400 | 38 | 1,414 | 3 | 0 |
| Mobile app on iPad simulator | 27 | 24 | 101 | 6 | 0 |

The first engine run passed XCTest. One new Swift test initially expected the read failure as the final verdict. After tracing the final scan, the test now checks both the per-backup callback and the final source-change verdict. The complete Swift Testing rerun passed with `arch -arm64 swift test --package-path Packages/BitMatchEngine --build-system native --no-parallel --disable-xctest`.

Two Mac startup waits timed out during the concurrent run with the disk fixtures. The full Mac rerun in isolation passed both the cancellation and paused-card tests with unchanged timeouts. The network test recorded a snapshot, command and reply on loopback. The six mobile Swift Testing skips reported no ProRes decoder in the simulator process.

The paired walkthrough passed on both the BitMatch iPad simulator and a fresh iPhone 17 Pro simulator. Each Mac fixture verified the original clip was intact, the second clip matched and only one transfer was recorded. Both clients reconnected and opened History. On both runs the Mac logged `received=command interfaces=wifi,loopback`. This demonstrates that the diagnostic preserves multiple interface types. It provides no evidence about a physical cable. These follow-up runs used Debug builds. The Release builds described above predate this pass.

## What still needs the cart

- **Standalone offload.** Use backed-up footage on a physical iPad with exFAT and APFS destinations. Offload two cards both named `A001`, each with different bytes under the same clip name. Confirm identical folder numbering across backups and independently hash each clip against its own source. Disconnect a drive during copying and again during readback. Relaunch, restore file access, and compare the backup, journal, on-screen verdict and exported report.
- **Remote operation.** Keep another Mac app in front with the BitMatch window closed. Pair via QR, lock and unlock the iPad during a copy, change networks, replace a same-named card, and revoke a connected client. Confirm which device requires each permission and that a fresh verdict appears only for the correct card.
- **Transport and trust.** Exercise shared Wi-Fi and peer-to-peer Wi-Fi without a router on physical devices. With Wi-Fi disabled on both devices, check a plain data cable and then the Ethernet-connected Mac’s Content Caching → Share Internet connection configuration. For each, record whether BitMatch discovers the station and completes a command and reply over the cable. Also check a network that blocks Bonjour. Have the implemented pairing, Keychain storage and revocation reviewed before distribution.
- **Wireless and USB handoff.** Pair once over Wi-Fi, disconnect the debugger, and leave Remote open. After proving a wired command and reply with wireless disabled, restore Wi-Fi and unplug the cable during a disposable Mac copy. Reconnect the cable and disable wireless again. Record the active route and time to fresh status after each change. Pass when control returns in both directions without another invitation or operator tap, the Mac finishes the original job, its journal contains one attempt, and the backup matches the source.
- **Release.** Keep new workflows in free TestFlight builds. Reassess the stable App Store release after several more weeks of tester use, including the cart workflow. Approximately $5 is the proposed one-time price.

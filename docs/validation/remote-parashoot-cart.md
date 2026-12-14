# Remote and ParaShoot · one day on the cart

**Physical controllers tested. The reader, backup drives and installed receiver still need a cart run.** See the [iPad Air and iPhone 14 results](physical-remote-2026-12-11.md) for the development tests. Use signed Mac, iPad and iPhone distribution candidates from the same revision for the following checks. The Mac owns the backups. Remote controls the Mac. ParaShoot stays opt-in and confirmation stays on the Mac.

Date ______ · Commit ______ · Mac build / macOS ______ · Mobile build / iPadOS / iOS ______ · ParaShoot version ______

Reader ______ · Cards A / B ______ · Backup drives and filesystems ______ · Network / cable ______

## Before starting

- [ ] Use an external reader, two disposable camera cards both named `A001`, and two separate scratch backup drives. Physically label the cards A and B. Use the same clip name with different contents. Save independent SHA-256 hashes. Follow the [hardware precautions](../HARDWARE_TESTING.md#before-each-run), including two verified offline copies before any drive removal. Disconnect production media.
- [ ] [Check both app bundles and the signed Mac entitlements](../../DEVELOPMENT.md#check-the-remote-and-parashoot-builds-together). Save the result with the tested revision.
- [ ] Verify the installed ParaShoot signature and the [candidate build](parashoot-2026-12-11.md#limits-to-verify-before-distribution). Configure both backup destinations, leave Prep Mode off, then quit ParaShoot. **Cancel every ParaShoot prompt. Never confirm an erase.**

## Morning · connection and control

- [ ] **Without media**, start both signed candidates and pair the iPad over Wi-Fi. Cancel once during approval and check the request disappears. Pair again by QR and approve on the Mac. Run the [connection test](../REMOTE_PROTOCOL_CONTRACT.md#first-device-check) with Xcode closed. Record actual replies below.
- [ ] **Isolate each route.** Try nearby Wi-Fi with neither device joined to a router, then Ethernet. For USB-C, follow the [Developer Mode off procedure](../REMOTE_PROTOCOL_CONTRACT.md#will-it-work-on-an-ordinary-ipad) and confirm the disconnected control first. Test a plain data cable separately from configured USB networking. A cable pass requires a fresh BitMatch reply with the cable as the only route.
- [ ] **Check the selection.** Choose a folder with the same name as its card. Expect “folder only” on both controllers. Select the whole card again. Choose same-named backup folders on two drives and check the drive labels. Queue a Quick copy on scratch media and verify the size-only warning, then remove it. Check that changing a waiting backup on the Mac updates the setup before starting.
- [ ] **Keep the saved pairing.** Restore wireless. Leave the Mac’s main window closed with another app in front. Start a Standard copy from the iPad to both drives with ParaShoot disabled. Grant file access on the Mac. Pause, resume, lock and unlock the iPad. Check that the Mac keeps working, Remote waits for fresh state, and History and the exported report agree. Expect no ParaShoot prompt.

| Route | Mac replied? | Reconnection time / intervention |
| --- | --- | --- |
| Shared Wi-Fi | | |
| Nearby Wi-Fi without router | | |
| Wired Ethernet | | |
| Unplugged, all networks off | Expect no reply | |
| Plain USB-C, Developer Mode off | | |
| Reopen Remote on USB-C only | | |
| Unplug with Wi-Fi available | | |
| Configured USB network | | |

## Afternoon · verified handoff and recovery

Use a fresh job for each test. Cancel each prompt and finish reviewing the card before moving on.

- [ ] **Closed receiver.** On the Mac choose **Settings → General → After card verification → Send to ParaShoot**. Verify a whole card with ParaShoot closed. Expect manual review and a mounted card. Open ParaShoot. No delayed prompt should appear.
- [ ] **iPad + card A.** Start one whole-card Standard transfer to both drives. Change networks mid-copy. If a wired route worked, switch to wireless and back. Record recovery time in both directions. Expect automatic reconnection without re-pairing. If Start is uncertain, inspect Mac History before doing anything else.
- [ ] **Check the handoff.** Expect one Mac attempt, one verified result and one prompt for the correct card after both backups verify. Check the queue, menu bar and Remote request status. Cancel in ParaShoot. Reconnect Remote, reopen History and relaunch BitMatch when idle. Expect zero repeat prompts.
- [ ] **iPhone + card B.** Safely eject A. Mount B and confirm it inherits no current verdict. Pair the phone and repeat the successful transfer. Expect a fresh matching folder name on both drives, one prompt for B and unchanged copies of A. Cancel the prompt. Compare both cards and every successful backup with the original hashes.
- [ ] **No handoff.** Try Quick, a subfolder, cancellation, an interrupted backup, and a queue with another pending job using that volume. Check each ineligible attempt produces zero requests. Retain failed attempts and any partial files for review. Follow the [physical Mac checks](parashoot-2026-12-11.md#physical-mac-check) for replacement media and auto-eject.
- [ ] **Busy card.** Queue two jobs from the same card with different scratch backups. After the first verifies, check that its History entry stays verified, the card stays mounted, and Remote offers no Eject action while the second job waits or runs. Expect no ParaShoot request from the first job. Repeat with **Eject automatically** and check that the second job keeps access.
- [ ] **Two controllers.** With ParaShoot and auto-eject off, start the same setup from both controllers at once. Expect one transfer. The other controller must receive a refusal or a stale-selection message. Disconnect the first controller during Start and check that reconnecting cannot start another copy.
- [ ] **Changed files.** On scratch media only, add a clip after verification. Separately change the contents of an existing clip on one backup while keeping its name and size. Wait for the file event, reconnect Remote and reselect the source. Check that the queue no longer says safe and no previous Eject action works. Repeat on the actual card and backup filesystems, including exFAT if used. Confirm that a fresh verified transfer can earn its own verdict.
- [ ] **Check a saved report.** In a disposable copy of a backup with reports, choose **Check → Its saved checksums**. After discovery, move the copied JSON report outside the test folder and start Check. Expect a warning and no intact result. Restore the report, choose the same folder again and verify that Check reads the new selection. Repeat on a phone and iPad with an external drive. Keep the original reports untouched.
- [ ] **Hidden read error.** After a successful copy, interrupt a second attempt on the same card. Dismiss the interrupted row and reconnect. Expect no live safe claim, ejection or handoff from the first row. Restart BitMatch and confirm that History still shows both results.
- [ ] **Large shoot.** Time the final check, an idle file change, reconnection and a verified handoff with a realistic file count. Record any unexpected warnings, timeouts or activity after the Mac window closes.
- [ ] **Quit during Start.** Initiate a disposable copy from Remote and choose Quit on the Mac while the drives are being checked. Choose **Stop Transfer**. After relaunch, check that no transfer started late. A card already being saved may still be waiting. A copy that had started must have a settled journal result. Repeat with a project card.
- [ ] **Recovery and trust.** Sleep and wake the Mac, then check for fresh state. Revoke one connected controller. Confirm that it loses access and the other paired device still works. Restore the original settings.

## End of day

Record **pass, fail or untested** for each item. Attach [hardware notes](../HARDWARE_REPORT_TEMPLATE.md), hashes and redacted evidence. Keep Debug route observations separate from release-build results. Claim USB-C support only for configurations with a confirmed command and reply on the shipping build.

Hold the combined release for a wrong or duplicate request, stale verdict, unauthorized control, changed source, overwritten file, hash mismatch or missing end-to-end handoff. Carry unresolved results into the [release checklist](../TODO.md#bitmatch-remote-and-ios-distribution).

Remote ______ · ParaShoot ______ · Combined workflow ______ · Follow-up ______ · Release decision ______

## Mac handoff check on December 14, 2026

Tested the signed BitMatch 0.3.2 (38) archive at `25867322` on macOS 27.0.1 with installed ParaShoot 2.3.16. The source was a removable exFAT USB stick with one generated clip in `DCIM/100CANON`. The APFS backup images shared one physical disk. BitMatch warned that they count as one backup. ParaShoot kept its three-destination minimum, required all destinations and had Prep Mode off.

| Action | Observed result |
| --- | --- |
| Standard to two folders with ParaShoot closed | Both copies verified. BitMatch requested manual review. The source stayed mounted. Launching ParaShoot produced no delayed prompt. |
| Fresh Standard transfer to all three folders | BitMatch reported sending the request. ParaShoot showed one confirmation naming the correct source and all three destinations. Cancel dismissed it. |
| Quick to three folders | Size check only. No prompt. |
| Standard from the clip subfolder | “Selected files verified. Keep the card.” No prompt. |
| Open History, then quit and reopen BitMatch with handoff enabled | No repeat prompt. |

Independent SHA-256 checks matched the original clip on the source and all 11 copies across the four runs. No erase was confirmed. On the second whole-card run the older row asked for review beside the newly verified result. The new row alone showed current clearance.

This checks the Mac confirmation path. A camera card in an external reader, independent physical backups and live Remote-initiated handoffs still need a cart run.

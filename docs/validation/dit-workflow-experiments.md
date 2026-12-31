# DIT workflow experiments

## Choose a test build

The Mac and TestFlight release scripts and `test.sh` pass the preview condition to both the app and BitMatchEngine. All user choices start off. Opening the Xcode project without a conditions override produces a control build without the invitation or the tab. Lab entry points require a separate Debug build.

| Build | Swift conditions | What it includes |
| --- | --- | --- |
| Preview | `BITMATCH_OFFLOAD_PREVIEW` | The settings below, plus empty-recording checks. Can be built without Debug. |
| Lab | `DEBUG` and `BITMATCH_EXPERIMENTAL_DIT` | The same controls and internal test entry points for [transfer experiments](experimental-offload.md). |

For a local unsigned preview, use an empty DerivedData directory and the Release configuration. Repeat for `BitMatch-iPad` with destination `generic/platform=iOS` and pass `ios` to the checker. The object check expects an arm64 build with optimizations disabled. It checks feature inclusion and exclusion. An optimized signed build still needs a separate validation run.

```sh
derived=$(mktemp -d)
xcodebuild -project BitMatch.xcodeproj -scheme BitMatch -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) BITMATCH_OFFLOAD_PREVIEW' \
    SWIFT_COMPILATION_MODE=incremental SWIFT_OPTIMIZATION_LEVEL=-Onone \
    CODE_SIGNING_ALLOWED=NO build
Scripts/check-offload-preview.sh "$derived" mac preview
```

For the control build, omit the conditions override and use a fresh directory and `ordinary` in the last command. Use `lab` for a Debug build with the lab conditions. The app must see the engine's guarded APIs to compile. The checker also requires the empty-recording review and rejects lab writer symbols in either non-Debug build.

## Invitation and settings

1. Start with an idle returning installation. The invitation appears once on a Mac that has seen Welcome or a mobile device with local History. A busy queue, pending recovery or returning Remote session takes priority. Move back to idle Copy & Verify in the same session and check for the deferred invitation. Closing Welcome on a fresh Mac should never trigger a second announcement. Fresh installs can go straight to **Settings → Experiments**.
2. On Mac, open **Help → What’s New in BitMatch…** even if History contains interrupted work. When the automatic sheet is deferred, look for the sparkles button in the idle window toolbar. Confirm the prior announcement flag does not suppress this edition and that existing choices survive. The invitation shows every section without expanding anything. Edit and cancel, then reopen Settings. Nothing should be enabled. Save one option and relaunch. On Mac test Return and Escape. In a second window, an unrelated edit must survive a save. Interrupted edits stay in memory until reviewed or discarded.
3. On Mac open the Experiments tab. On iPhone and iPad choose Experiments above the settings list. Changes here save immediately on this device. Confirm each can be turned off, including at larger text sizes. Check that VoiceOver identifies the actions and the explanations are reachable without hover.
4. Switch between adaptive writes, read-ahead, independent writers, cascading and partial file recovery. Only the last choice may stay on. Switching it off returns to regular copying. A running transfer keeps its choice. No speed option travels in a settings export, receipt, journal or Remote command.
5. Leave the automatic empty-recording and classic MHL checks without switches. Confirm that turning on a transfer choice in one window and disabling a stale choice in another never turns on two strategies.

## Try the transfer options on disposable media

Use new one-time Standard jobs. Speed choices need two or more destinations. Recovery can save progress for a single backup. A project or an ordinary retry cannot turn into a cascade or start using old partial files through these preferences.

- **Independent writers**. Delay a backup. The other should advance until the four-block window fills. After a write failure, keep checking every healthy drive and report the failed destination.
- **Cascading transfers**. Choose the fastest local backup first. Compare the first verified file, first complete backup and last verified backup. Followers must get their bytes from verified files on the first backup. Keep the card attached. With verification while copying disabled, an unsupported primary or a missing destination, expect ordinary copying for available drives. Never report a missing backup as complete.
- **Partial file recovery**. Choose a local exFAT or FAT first backup and a clip larger than 256 MiB. Interrupt after a flushed checkpoint, then reopen History and choose **Review recovery…**. Check access, choose **Recover in new folders…** and cancel first. No files should change. Confirm on the second try. Check the new sibling names, full space requirement, unchanged old folders and separate History entries. Ordinary Retry still targets the original folders. A damaged saved portion, changed source or stale attempt must never authorize erasure.

On iOS keep the app in the foreground. Direct external storage reported as `lifs` is eligible only on the measured no-hard-links path. Replacing the mount may invalidate saved identities. If they cannot be proven, keep the card and use a new transfer. A cloud provider or SMB share is not a local relay source.

Empty recordings always get a warning in these test builds. There is no switch to suppress it or to override an erase decision. Mac project tools stay on the Mac, including when a mobile device is paired.

## What to try in an experimental build

Use disposable data. Choose **Settings → Experiments** to enable or disable each optional workflow.

- In **Check**, select a folder with a standalone classic MHL 1.1 inventory containing `xxhash64be`. Check should detect it automatically even in an ordinary build. Change folders during discovery, check a bad digest alongside a matching one, and try a standalone deprecated `xxhash64` value or one that disagrees with its companion. Never report an intact match for any of those invalid cases.
- Try the same source and two fresh destinations with all speed options off, then one on at a time. Check every destination independently. Test a lost drive, source read error and cancellation with both writers active. Reopen History before retrying.
- On Mac, choose a Video / DIT project. Enable **Organize camera and sound rolls** and set the department, roll, day and folder order. Confirm the preview matches the prepared path. Change one field after preparing, then confirm Start requires another review. Mobile projects still use Remote.
- On Mac, enable **Review a project retry** and open **Review retry** in Project media. Cancel once, then confirm. Verify setup loads the original project and backup folders, and that no transfer starts until the card is analyzed and Start is pressed. Check that the existing queue Retry action also rejects a stale attempt.
- Add an empty recording to a disposable source. Check that matching backup bytes and the recording warning coexist. Cancel after enumeration, relaunch, and retry. No step may turn this into card clearance. Check a zero-byte sidecar on its own as a control.

### Follow a recording warning through a retry

On disposable media, copy a zero-byte WAV and check one backup in History. A checksum match only confirms the bytes that were recorded. The recording still needs review. Reopen History and retry using that attempt. If the retry has no new warning, the queue, History and saved PDF should identify the earlier attempt. If the retry fails on a backup, the current failure must remain visible alongside the recording warning.

- Check the project retry review and the returning-card panel. A different card with the same name must not inherit the warning.
- Check the paired screen. It should direct the operator to Mac History without repeating the recording filename.
- Generate a report with ASC MHL disabled. A recording warning must not appear as an ASC MHL error.

## Returning cards

In an experimental build, select a previously copied source. On Mac this also works when automatic card selection fills in an empty setup. On iPhone or iPad grant access through Files and keep BitMatch in the foreground. Choose **Check backups** for a manual check. With **Recheck returning cards** enabled, wait for the check to start on selection. Stop it and verify that changing focus does not restart it. Read the result for the selected folder only.

- Recognition requires a volume UUID, folder identity and creation date. An unidentified folder gets a different message from an identified one with no local History match. Names, imported receipts and paths alone never identify a card.
- Use the newest local attempt. A later failed or Quick attempt must never expose an earlier success. Unavailable, incomplete or inconsistent records cannot count as matches. Reconnect a recorded drive at its original path to compare it again.
- With every recorded folder offline, use the last complete inventory to flag additions, missing files and size changes. This cannot detect a same-size edit. The panel must state that no files are confirmed. Reconnect a backup to compare contents.
- With a backup present, look for new files before hashing. Read each eligible source file once, then compare each available copy against its recorded SHA-256. Progress follows work remaining, including skipped files. Only a successful comparison counts as a match.
- Check new, missing, unsupported, excluded and empty media in **Review differences**. Only unrecorded Finder view files recognized by the parser and allowed by the saved preference can be set aside. A regular file with the same name still matters.
- Remove a different clip from each of two disposable backups. Even if every clip matches somewhere, the panel must warn that no folder matched them all. Check the numbered warnings for folders on the source drive or sharing storage with another backup. Different volume names alone cannot prove separate physical drives.
- The snapshot never writes history, changes the queue, authorizes an eject or clears a card. On a busy set use **Stop** to yield disk bandwidth. Leaving the screen, switching cards, starting a transfer or entering the background drops the check. An expired result requires **Recheck**. Refocusing a window must never trigger continuous hashing.

Try a disposable source with three clips and two backup folders. Add one take, change another without changing its length on one backup, and delete a third from the other backup. Review the differences by location. Repeat with a missing volume, a same-name replacement, a disconnected reader during hashing, an empty recording, an unrelated mount event and a card changed during the last backup read. Confirm the original journal bytes are unchanged. Repeat with long filenames, Dynamic Type, a narrow iPad window and VoiceOver.

## Recovery from a backup

Use Mac Debug builds and disposable drives only. In History choose a complete recorded backup and a new parent on a separate physical drive. Review the exact locations and file count. Cancel once before confirmation and confirm that no output was created. Then recover with the card absent. Disconnect the donor before or during a second run. Retain partial work and check that the original transfer stays untouched.

Repeat with an imported receipt. Reimport the identical receipt from a different folder before confirming and verify the older review is refused. A recovery export identifies a local transfer or imported receipt and records that bytes came from a backup. Older exports have unknown provenance. No recovery verifies the original card. Mobile can check recorded files but does not offer physical recovery.

### Recheck the evidence

- In History, check one backup with the original card disconnected. Confirm that the number of files, size and backup number describe only that backup. On a phone, repeat with large text. For an import, match the receipt identifier to the selected entry.
- While a long check is reading files, remove the disposable cached receipt or import a conflicting receipt for the same transfer. The check must not report a match. Repeat during recovery before the destination is reserved and during final verification. Neither attempt should produce a completed recovery receipt.
- After a successful recovery, compare the full output path with the new folder on disk. Choosing another destination must clear the previous success message. A change to History after publication must not hide the path or prompt another copy.

## Project retry safety in every build

A new retry records its parent at journal admission. It must match the latest eligible attempt for that job and card, the original folder identities in order and the exact reviewed path. A retry reuses the pinned backup directories or stops. When the first attempt never reserved a folder, only a fresh exact reservation is allowed. Restarting between admission and Start interrupts the project row for review and leaves ordinary queued transfers alone. The preliminary inventory checks paths, sizes and timestamps. It cannot replace verification.

## Run locally

From the repository root, use separate scratch directories for the two configurations. Swift Testing runs serially here because the production file listing executor has a bounded queue. The concurrency tests still exercise simultaneous operations internally.

```sh
scratch=$(mktemp -d)
cd Packages/BitMatchEngine
checks='CardCoverage|BackupRecoveryTests|PortableBackupTests|RemountRetryMatrixTests|ClassicMHL|SavedChecksumCheck|ProductionWorkflow|SourceMediaReview|OffloadFolderReservationTests|SourceFaultLineageTests|TransferSimulation|ClipIntegrity|TransferConcurrency|CameraLabelSettings|ASCMHLCompatibilityMatrix|ASCMHLChainValidation|BoundedBlockingExecutor|BackupIndependencePolicy|SavedChecksumRecordedMetadata|EvidenceCompatibilityTests'
swift test --no-parallel --jobs 2 --scratch-path "$scratch/default" --filter "$checks"
swift test --no-parallel --jobs 2 --scratch-path "$scratch/experimental" \
    -Xswiftc -DBITMATCH_EXPERIMENTAL_DIT --filter "$checks"
```

These are focused tests, including disposable files and a temporary exFAT disk image on macOS. They require no camera, card or external drive. The regular app validation in [Development](../DEVELOPMENT.md) still applies before release.

## What the results mean

- **Classic MHL.** Ordinary discovery recognizes `xxhash64be` in [MHL 1.1](https://mediahashlist.org/mhl-specification/). A deprecated `xxhash64` value must be the exact byte reversal of the canonical value in the same row. It cannot stand alone. An optional leading `hedge/rootPath` is inert. Only the specific alternate creator field order covered in `ClassicMHLCheckTests` may omit the hostname. The reader requires one unambiguous standalone inventory set. Check reads the listed bytes and compares every recorded digest and size. See the [independent writer fixtures](classic-mhl-single-algorithm-2026-10-21.md). This does not establish completeness, chain of custody, card clearance or compatibility with all [OffShoot exports](https://docs.hedge.video/offshoot/features/verification.md). Tests compare the Swift stream with the [upstream xxHash](https://github.com/Cyan4973/xxHash/releases/tag/v0.8.3) library already used by BitMatch. They check every split of 0–100 bytes and a split at the reader’s 1,048,577-byte boundary. Test actual exports and another verifier before advertising support.
- **Production folders.** Day first gives `ACME/DAY_03/CAMERA/A/A017`. Unit first gives `ACME/CAMERA/A/DAY_03/A017` or `ACME/SOUND/DAY_03/S003`. The job saves the final relative path for the card. Setup does not export roll names as portable presets. Reject labels the folder writer would change. Check each planned destination for duplicate or nested card roots. The preview creates nothing. Tests pass the reviewed components through the existing project journal and exact folder reservation, including after restart, a retry, a replacement folder and a collision on the second drive. For a retry, provide the original reservation components to the preview so it can refuse even a change in Unicode spelling. The draft and retry admission compare the exact spelling. The collision check also refuses case and normalization variants that may name the same folder on a backup drive. Ordinary transfers can choose a suffix and must stay separate. A race can leave empty directories on other drives. Never remove them by name.
- **Empty recordings.** Inspect the source enumeration once per attempt, before copying to several drives. Setup shows up to three examples from its existing scan. A transfer independently counts measured zero-byte recordings and keeps up to five examples. A zero-byte recording may match its backup exactly. A nonempty file may still be unusable. Keep copying every regular file. The local checkpoint compares observed metadata only. Missing identity, unsupported entries or a changed observation prevent comparison. Carry `checkpointForNextCheck` through later scans so that a new observation cannot erase an earlier concern. After scans disagree, the saved counts are lower bounds. The current scan keeps its separate counts. The journal stores a bounded warning before copying. It retains the warning through cancellation, failure and restart, including when a later build lacks the detector. The full checkpoint remains local to the inspection.
- **Two cards.** Only the FIFO head can be considered alongside one active run. Two distinct observations must agree on the participating storage identities within a synthetic two-second window. Check backup capacity in both observations. Read-only sources still require a known identity but need no write budget. Space may change as the active job writes. A repeated attempt ID anywhere in the queue prevents overlap. The simulation cannot reserve a device or establish actual topology. The active queue still runs one source at a time.
- **SSD relay.** Synthetic evidence must bind the same attempt, source, primary, readback time and SHA-256 inventory. Empty support files alone provide no payload. An empty recording raises a separate concern. A candidate only qualifies for a future benchmark. There is no real relay, early eject or new erase verdict. Before integration, read back each secondary against the original source and compare time to all verified copies with direct fan-out on real hardware.

## Before enabling features by default

- Show the exact destination paths before Start and keep setup and queue controls in place. On a narrow iPhone or iPad window, make full paths available without hover. If a drive or path changes, show the conflict on that destination and ask for a new review.
- Keep one source concern per card and attempt. History, reports, the queue, Remote, Dock and any handoff must agree on its severity. Preserve it through interruption, retry and relaunch. A clean checksum cannot clear a source problem.
- Keep a fresh observation separate from any historical copy result. After suspension on iPhone or iPad, recheck access before showing completion. Treat unavailable storage facts as a reason to stay sequential.
- Before allowing overlap, isolate progress, cancellation, journal writes and reservations per attempt. Hold real reservations through cancellation until writes drain. A simulation result authorizes no I/O.

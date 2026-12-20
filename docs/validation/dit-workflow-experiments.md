# DIT workflow experiments

The app and engine require both a Debug build and the Swift compilation condition `BITMATCH_EXPERIMENTAL_DIT`. Enable it for the engine, app and relevant tests together. Neither Xcode nor the package enables it by default. The normal queue stays serial across cards. SSD relay and multi-card scheduling have no live file operations.

## What to try in an experimental build

- In Check, select a folder with a classic MHL inventory that ordinary discovery cannot read. Choose **Try classic MHL with XXH64BE**. Changing the folder or choosing automatic detection must discard the selection. Test on Mac, iPhone and iPad, including a same-folder reset while discovery is running.
- On Mac, choose a Video / DIT project. Enable **Production folders** and set the department, roll, day and folder order. Confirm the preview matches the prepared path. Change one field after preparing, then confirm Start requires another review. Mobile projects still use Remote.
- On Mac, open **Review retry** in Project media. Cancel once, then confirm. Verify setup loads the original project and backup folders, and that no transfer starts until the card is analyzed and Start is pressed. Check that the existing queue Retry action also rejects a stale attempt.
- Add an empty recording to a disposable source. Check that matching backup bytes and the recording warning coexist. Cancel after enumeration, relaunch, and retry. No step may turn this into card clearance. Check a zero-byte sidecar on its own as a control.

### Follow a recording warning through a retry

On disposable media, copy a zero-byte WAV and check one backup in History. A checksum match only confirms the bytes that were recorded. The recording still needs review. Reopen History and retry using that attempt. If the retry has no new warning, the queue, History and saved PDF should identify the earlier attempt. If the retry fails on a backup, the current failure must remain visible alongside the recording warning.

- Check the project retry review and the returning-card panel. A different card with the same name must not inherit the warning.
- Check the paired screen. It should direct the operator to Mac History without repeating the recording filename.
- Generate a report with ASC MHL disabled. A recording warning must not appear as an ASC MHL error.

## Returning cards

In an experimental build, select a previously copied source. On Mac this also works when automatic card selection fills in an empty setup. On iPhone or iPad grant access through Files and keep BitMatch in the foreground. There is no separate command to run. Read the result for the selected folder only.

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

- **Classic MHL.** Ordinary discovery still rejects classic XXH64. The opt-in `discoverExperimentalClassicMHL` entry point accepts the exact `xxhash64be` element from [MHL 1.1](https://mediahashlist.org/mhl-specification/). The deprecated `xxhash64` tag uses a different byte order and stays unsupported. The reader requires one unambiguous standalone inventory set. Check reads the listed bytes and compares every recorded digest and size. See the [independent writer fixtures](classic-mhl-single-algorithm-2026-10-21.md). This does not establish completeness, chain of custody, card clearance or compatibility with all [OffShoot exports](https://docs.hedge.video/offshoot/features/verification.md). Guarded tests compare the Swift stream with the [upstream xxHash](https://github.com/Cyan4973/xxHash/releases/tag/v0.8.3) library already used by BitMatch. They check every split of 0–100 bytes and a split at the reader’s 1,048,577-byte boundary. Test actual exports and another verifier before advertising support.
- **Production folders.** Day first gives `ACME/DAY_03/CAMERA/A/A017`. Unit first gives `ACME/CAMERA/A/DAY_03/A017` or `ACME/SOUND/DAY_03/S003`. The job saves the final relative path for the card. Setup does not export roll names as portable presets. Reject labels the folder writer would change. Check each planned destination for duplicate or nested card roots. The preview creates nothing. Tests pass the reviewed components through the existing project journal and exact folder reservation, including after restart, a retry, a replacement folder and a collision on the second drive. For a retry, provide the original reservation components to the preview so it can refuse even a change in Unicode spelling. The draft and retry admission compare the exact spelling. The collision check also refuses case and normalization variants that may name the same folder on a backup drive. Ordinary transfers can choose a suffix and must stay separate. A race can leave empty directories on other drives. Never remove them by name.
- **Empty recordings.** Inspect the source enumeration once per attempt, before copying to several drives. Setup shows up to three examples from its existing scan. A transfer independently counts measured zero-byte recordings and keeps up to five examples. A zero-byte recording may match its backup exactly. A nonempty file may still be unusable. Keep copying every regular file. The local checkpoint compares observed metadata only. Missing identity, unsupported entries or a changed observation prevent comparison. Carry `checkpointForNextCheck` through later scans so that a new observation cannot erase an earlier concern. After scans disagree, the saved counts are lower bounds. The current scan keeps its separate counts. The journal stores a bounded warning before copying. It retains the warning through cancellation, failure and restart, including when a later build lacks the detector. The full checkpoint remains local to the inspection.
- **Two cards.** Only the FIFO head can be considered alongside one active run. Two distinct observations must agree on the participating storage identities within a synthetic two-second window. Check backup capacity in both observations. Read-only sources still require a known identity but need no write budget. Space may change as the active job writes. A repeated attempt ID anywhere in the queue prevents overlap. The simulation cannot reserve a device or establish actual topology. The active queue still runs one source at a time.
- **SSD relay.** Synthetic evidence must bind the same attempt, source, primary, readback time and SHA-256 inventory. Empty support files alone provide no payload. An empty recording raises a separate concern. A candidate only qualifies for a future benchmark. There is no real relay, early eject or new erase verdict. Before integration, read back each secondary against the original source and compare time to all verified copies with direct fan-out on real hardware.

## Before enabling features by default

- Show the exact destination paths before Start and keep setup and queue controls in place. On a narrow iPhone or iPad window, make full paths available without hover. If a drive or path changes, show the conflict on that destination and ask for a new review.
- Keep one source concern per card and attempt. History, reports, the queue, Remote, Dock and any handoff must agree on its severity. Preserve it through interruption, retry and relaunch. A clean checksum cannot clear a source problem.
- Keep a fresh observation separate from any historical copy result. After suspension on iPhone or iPad, recheck access before showing completion. Treat unavailable storage facts as a reason to stay sequential.
- Before allowing overlap, isolate progress, cancellation, journal writes and reservations per attempt. Hold real reservations through cancellation until writes drain. A simulation result authorizes no I/O.

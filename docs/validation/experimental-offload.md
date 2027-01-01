# Offload experiments and hardware checks

Ordinary copying remains the default. [Preview builds](dit-workflow-experiments.md) offer independent writers, cascading, adaptive writes, read-ahead and partial file recovery. Only one can be selected. The isolated interrupted-copy fixture and fault injection remain lab-only. See [the field pass](transfer-methods.md#physical-media-pass) for the distinction between tested and pending paths. Historical results below describe the builds tested at the time.

## Repeat the synthetic checks

On a Mac with Xcode, run `Scripts/test-experimental-offload.sh` from the checkout. Allow several GB of free local space for the build and the temporary images. The script needs no hardware arguments. It uses one build worker and checks that the named cases actually ran. It also compiles the engine with the experiment flag and without DEBUG, then checks that experimental entry points are absent. This is a compiler check only. Signed app and TestFlight builds still need their own release checks.

- **Three destinations.** A FAT32 source feeds APFS, exFAT and FAT32 images. Compare ordinary, buffered, interrupted, cascaded and resumed runs on the same clip. Count card payload and primary payload separately from verification reads. Reopen the surviving files and check the SHA-256 digests. A dropped direct writer keeps an incomplete marker and its partial bytes. All images share the host disk.
- **Independent writers.** One read feeds per-destination cursors over four shared 4 MiB blocks. A drive can finish a block and start the next while another drive is still writing. The reader waits when all four slots are occupied. At most one write runs per file per destination. Copy slots use the same four-worker Mac and two-worker mobile ceilings as adaptive writes. The payload limit excludes verifier memory, filesystem caches and ordinary temporary allocations. Cancellation joins outstanding writes before closing descriptors. A blocked system call can delay that join.
- **Verified relay.** Tests cover two, three, four and eight destinations. The first must support atomic publication or be a local FAT-family drive with a live incomplete marker. SMB and iOS Files providers cannot serve as direct-publication primaries. A primary file needs its own proof from the original and a successful independent readback before it can supply data to the remaining drives. A single subsequent read feeds those drives. AppleDouble companions follow directly from the card after all media writers finish. Test missing evidence, a changed donor, collisions, duplicate basenames, stalls and cancellation. A worker slot stays available for the card while it still has work. A verified primary alone cannot clear the card.
- **Read-ahead.** One future read can overlap current writes. Ordinary and adaptive writes start no prefetch task. A scoped child must finish before the reader closes. Test cancellation during both card and donor reads. Read-ahead and buffered writes are mutually exclusive.
- **Adaptive writes.** Each destination writes in order. Faster drives can get ahead inside one shared batch. The next batch waits until all writers finish or fail. The maximum payload is four 4 MiB buffers per active file, shared across its destinations. While either speed option is active, the pipeline caps copy workers at four on Mac and two on mobile. This bounds batch payload to 64 MiB and 32 MiB respectively. Other allocations, including verification, are separate. Timings measure writes, excluding waits in the test hook. This does not set bus priorities. No hardware speedup has been measured.
- **Direct-file recovery.** The direct writer can save a private checkpoint after flushing a partial file and its directory. The default interval is 256 MiB and the tests request 4 MiB. Supply the old pinned root separately. Require the original source and warning, check the prefix digest and ignore any bytes beyond the checkpoint. A new folder receives that prefix and the card suffix. Before sending the last block, reopen the card and compare the complete file against the combined stream. Every new output still needs full readback. The old folder and marker stay intact. Test a second interrupted retry, a changed prefix, marker or original, and a macOS remount with a changed device number. A local volume UUID, trusted folder ID and creation date are required to match across device changes. The app does not yet save or select these checkpoints.
- **Separate recovery fixture.** Only the private trial can create the fixture. It flushes a prefix, closes the files and records immutable identities and digests. The caller must keep the local ticket separate and trusted. A fresh output can use a prefix after comparison against the card. An optional complete primary can supply the remaining bytes only after an independent read against the original digest. The trial always rereads the card and complete result. Payload counters exclude verification I/O. Cancellation leaves the failed attempt untouched. A new UUID permits a separate attempt. The experiment never edits an existing partial, appends to a live copy or trusts an imported checkpoint.
- **Disconnection.** The writer receives ENOTCONN at a known chunk boundary. The journal reload follows a real detach and remount of private images. A retry must preserve the partial and keep the old marker incomplete. Only a separate, fresh folder receives a new copy. The simulated error does not reproduce server caching, broken credentials or a stalled network call.

Use [the mounted fault matrix](../TRANSFER_MATRIX.md) for other filesystems and an isolated SMB share. The direct-write cases require an explicit lack of hard-link support on SMB. A skipped case does not constitute a pass on that share. See the [ASC checks](ascmhl/README.md#experimental-handoff-audit) for interop.

## Independent queues and recovery follow-up

See the [design notes and trial results](transfer-methods.md). On disposable mounted images, the 8,388,799-byte clip used one card payload and one primary payload in cascade. After the queued exFAT writer failed, the fresh transfer reused 4,194,304 bytes, took 4,194,495 payload bytes from the card and verified the whole file. All three destination filesystems took a turn as primary. Removing the exFAT primary warning during relay withheld the final block from both followers. In a separate FAT32 to exFAT case both images remounted with different device numbers. A private checkpoint survived journal reload. Only the last 4,919 bytes came from the card as copy payload. Both cases required a complete card verification read.

## Software checks on December 20, 2026

The targeted run on Apple silicon with macOS 27.0.1 and Xcode 27.3 passed 80 XCTest tests and 93 Swift Testing tests. The ordinary, windowed and interrupted three-destination runs each read 8,388,799 bytes of source payload for the same 8,388,799-byte clip. The non-Debug object check found the normal writer and no experimental entry points. This check used the Release configuration with optimizations disabled.

On iOS 27 simulators the iPhone 14 and 11-inch iPad Air (M2) each passed 41 tests in seven selected suites. To repeat the disconnect case, run `BitMatch-iPadTests/IOSFileAccessTests` in the BitMatch-iPad scheme. The test uses the app's Files adapter, disposable app-container folders and an injected error between writes. Both sequential and pipelined verification check the surviving copy, the partial bytes and marker on the other destination, and a fresh retry. No physical USB path, provider permissions or background suspension is exercised.

The pinned ASC reference tool accepted the ordinary APFS handoff. On exFAT and FAT32 it returned 21 for extra files. After the audit checked the exact metadata exceptions, the official verification and inventory comparison succeeded on the original and moved fixtures. The altered clip was rejected on all three. The check covers a single BitMatch generation on a stationary volume.

## Physical checks on December 20, 2026

The Mac lab used a FAT32 microSD in a full-size adapter and two separate exFAT SSDs. The three-destination comparison added a Mac-backed APFS image as the first target. Timing started at the engine call and ended when it returned. The first-target measurement used the last per-file verification callback for that target. Neither timestamp indicates permission to remove the source.

| Method | Backups | First target verified, seconds | All finished, seconds |
| --- | --- | --- | --- |
| Direct | Two SSDs | 71.83 / 71.25 | 71.90 / 71.30 |
| Adaptive writes | Two SSDs | 71.16 / 70.72 | 71.22 / 70.78 |
| Direct | Image and two SSDs | 69.17 / 69.60 | 69.55 / 70.51 |
| Cascading | Image and two SSDs | 0.63 / 2.04 | 72.24 / 71.81 |

These eight runs used the engine at \`d715baf2\` before the final-block change below. The second pass reversed the order. Each pass used the same 134,217,885 bytes across two identically named clips in separate folders and a sound file. Both adaptive runs reached four blocks per batch. Each cascade read one card payload and one primary payload. An independent reader checked all 60 outputs again after reopening the backups and remounting the image read-only. Cache state and background load varied. This small repeated workload shows earlier primary verification on this setup, with no convincing overall speed advantage.

### Interruption and bad data

- An injected I/O error stopped the adaptive writer on one SSD after 8 MiB. The other verified independently. The failed drive retained its partial file and incomplete marker.
- A separate run used a private APFS image on one external SSD as the relay primary, the second SSD as a direct exFAT target and Mac scratch space as the last target. Read-ahead and relay worked together. Corrupting the relay stream rejected both downstream results but originally left a full-length clip under its ordinary name on exFAT. The lab now checks the digest and pinned identity before sending the last block, then checks again after writing. An incomplete file can still be visible under its ordinary name. Treat the entire incomplete set as unverified.
- A test-only copy of the recovery trial placed its private workspace on an SSD, with the source on the SD card and a verified donor on the other SSD. The two SSDs exchanged roles. Separate processes staged and reopened a 25,165,963-byte clip with a 9,437,201-byte prefix. Both card and donor suffixes verified. The fault pass rejected changed prefix, donor, checkpoint and source bytes. A late change beyond the prefix can leave a full candidate in the private workspace. Its presence proves nothing. A successful retry uses a fresh name and requires the original.
- These were controlled interruptions with disposable data. There was no power cut, physical mid-write disconnect or production recovery session. Cascading and partial recovery remain restricted to test fixtures. Mobile layout and build checks do not exercise external storage through Files.

## Preview checks on December 20, 2026

A native Mac test driver copied generated files from a microSD card in an adapter to two separate external SSDs. Each run used Standard verification and a fresh destination on each drive. The driver selected each strategy through the preview settings used by the engine. Times include verification of both backups.

| Source | Ordinary | Adaptive writes | Read-ahead |
| --- | ---: | ---: | ---: |
| Three files, 134,217,885 bytes | 67.183 s | 69.507 s | 70.381 s |
| One clip, 402,653,443 bytes | 212.783 s | 214.483 s | 212.090 s |

All six runs verified both destinations. An independent read after reopening the backups matched all 24 destination files by SHA-256. The source files were unchanged. The driver removed its temporary files from all three devices.

These are single runs under varying background load. The smaller set ran before a change to skip creating an idle read task when read-ahead is off. The longer clip ran after that change. The results show no clear overall speed gain on this hardware. Both options default to off.

Targeted checks passed in ordinary (178), preview (180) and lab (187) engine configurations and in four Mac test suites (126). These groups overlap. The lab run included synthetic APFS, exFAT and FAT32 volumes. Local Mac controls persisted changes to all five switches. iPhone and iPad simulator checks covered the layout at regular and accessibility text sizes. Physical mobile storage, signed distribution builds, three independent relay destinations and recovery from an actual disconnected production transfer still need separate checks.

## Transfer preview follow-up

The expanded preview passed 40 XCTest and 74 Swift Testing cases. The separate lab check passed 81 XCTest and 122 Swift Testing cases, including mounted APFS, FAT32 and exFAT fixtures, plus the non-Debug symbol guard. The selections overlap. The Mac and iOS unsigned preview builds also passed their inclusion checks. See [physical measurements and interrupted journal recovery](transfer-methods.md#physical-media-pass).

### What can run automatically?

- Detect a supported classic MHL in Check, warn about empty recordings and recognize a previous card from local History. None of these can authorize erasure. A complete recheck still needs a request or a saved preference because it can occupy the reader for an entire card.
- When adaptive writes are chosen, use observed differences in write times to adjust the bounded buffer. An adapter label alone cannot predict throughput. Keep regular copying as the default until repeated comparisons show a benefit across different workloads, including time to the last verified backup.
- Keep cascading explicit. Changing the first backup changes which drive feeds the others. A single long clip cannot feed a follower until the primary file verifies. The two-SSD trial did not improve completion time.
- Keep recovery explicit. Checkpoint writes cost time, the original still needs verification and each new folder needs space for a full backup. A user who chooses ordinary Retry should never get a second tree without agreeing to it.

## Remaining hardware checks

Use newly generated clips and disposable targets. Keep personal drives, existing camera negatives and production shares out of interruption tests. Record OS and build, reader, hub, cable, filesystem, source and backup identities, mount transitions and the exact result of every attempt.

1. Connect two physically separate backup drives. Repeat with two partitions on one disk as the negative control. Run one long clip and a small-file tree. Record copy and readback time separately. Check every destination against an independently recorded source digest. Do not count a shared disk twice.
2. Repeat through Files on an iPhone and an iPad. Select real external folders. Cover declined access, cancelled pickers, background and foreground transitions, termination, reopening History and revoked access. Retry on the original drive, then try a different drive with the same name. Never infer identity from a display name.
3. On a dedicated disposable SMB share, capture the server and share identity and advertised link capability. Interrupt only this test connection while a large clip is writing. Reconnect the original share, then test a different share using the old mount name. An uncertain identity must require a new transfer. Preserve all incomplete output. Do not change system sharing settings for the synthetic tests.
4. Keep the original source and failed output through recovery. Check the old attempt, the fresh folder, reports, Remote and card status. A partial copy, metadata exception or test measurement must never supply erase clearance.

Leave experimental behavior disabled until device results support a separate feature decision.

## 2026-12-30: brought up to date with main (0766eb31)

Branch `update/sweep-r-recovery`. Commit 78978406 passed the Mac app suite (480
XCTest, 55 skipped; 1,963 Swift Testing), the iPad suite on a simulator (48
XCTest, 42 skipped; 160 Swift Testing), the serial engine suite (563 XCTest, 99
skipped; 906 Swift Testing) and unsigned Release builds. Commit 1044564e, which
changes only the gate script, passed the experiment gate with real APFS, exFAT
and FAT32 disk images (87 XCTest, 204 Swift Testing). Four deliberate breaks of
the merge's own fixes were each caught.

- A half copy is moved to a `.bitmatch-failed` name after a failure, and its
  recovery point follows it. A crash between the two makes recovery refuse.
- Recovery from a renamed half copy passed on an exFAT image, but not with a
  remount in between. If the file number changes, recovery refuses.
- A backup whose half copy was moved aside can take a whole copy from the card
  in the same run.

Not tried: a real card, real drives, a real CODEX volume, or a signed build.

## 2026-12-31: six review findings fixed (55af6908)

- A half copy that was moved aside no longer hides Retry. Recovery into new
  folders stays available in the review.
- A half copy that has every byte but was never finished can be recovered.
- A waiting recovery counts as another full copy in the space warning.
- Empty files come from the card, not from the first backup.
- An earlier copy that cannot be used is blamed itself, not the new drive. If the
  card also changed, that is recorded and a later Retry cannot clear it.
- Backups filled from the first one get the card's date.

Passed on 55af6908: the serial engine suite (563 XCTest, 99 skipped; 906 Swift
Testing), the experiment gate (87 XCTest, 207 Swift Testing), the iPad suite on a
simulator (48 XCTest, 42 skipped; 160 Swift Testing) and unsigned Release builds.
Eight deliberate breaks of the engine fixes were each caught.

The Mac suite (480 XCTest, 55 skipped; 1,965 Swift Testing) never passed in one
run on the test Mac. Three runs each had one failure:

- `aChangeDuringTheLastCheckIsNoticed` once and `liveClaimMustMatchCurrentEvidence`
  once. Both wait for a file event. The parent, eac62f29, failed the second one too.
  `fseventsd` there held 18 GB and a full core, and refused a stream to a small
  program without BitMatch. On another Mac both suites passed (29 tests).
- `testAutoEjectStaysOffUnlessChosen` once. It turns ejecting on while the app may
  still be finishing that card. It passed in the other two runs.

Known and left: if a second backup was pulled during a clip, its half copy can
stay at the clip's name. Retry then stops with a conflict and overwrites nothing.
The space warning's rule is tested, but not its use in the setup screen.

### A real SD card

The engine at 14a19ff0 read a real two-partition SD card (FAT32 and exFAT, made-up
camera files) in the Mac's reader. Both backups were exFAT disk images on the Mac.
A small test program called the engine; the app itself was not used.

- 13 files, 353 MB: copied and verified, 13 of 13 match on both backups.
- 10 clips, 4.6 GB: cancelled while four clips were half copied. The record was
  left running, as after a quit, and both images were detached and attached again.
  Recovery found all four half copies, finished in new folders and got a safe
  verdict. 10 of 10 match on both backups.
- Every clip and photo on the card still has its first SHA-256.

This also covers the remount on exFAT that was open on 2026-12-30.

Still not tried: real drives, a drive or card pulled by hand, a real CODEX volume,
or a signed build.

## 2026-12-31: 0.3.5 release checks

### Pulling the plug, 2,749 times

`Scripts/test-pull-the-plug.py` copies a made-up card to two backups on disk
images and cuts the copy off at a random moment: the process is killed, one or both
backups vanish, or both lose everything the Mac had not yet sent to them. It may cut
the recovery too. Once BitMatch says safe, the disks are cut or ejected, brought back
and compared with the card byte by byte.

On ecf4abc9, over two Macs (seeds 101–112 and 501–512, ten minutes each):

- 2,749 rounds with 4,248 cuts: 1,403 power, 1,445 with one backup pulled, 713
  with both pulled and the rest kills. APFS, HFS+, exFAT and FAT32 backups.
- No round had a wrong "safe", a changed card, a changed finished file or a card
  that could not be backed up again.
- Ordinary 445, partial recovery 1,435, independent writers 470, cascading 399.
  Recovery carried on with 856 half-copied clips.

An engine changed so it never flushes was caught in 3 of 12 rounds, so the test can
see a false "safe".

Known and left: after a kill or power cut on exFAT or FAT, a plain Retry can stop
because a different file has the clip's name. It overwrites nothing. A new copy works.

### Suites

Passed on ecf4abc9: the Mac suite (482 XCTest, 55 skipped; 2,005 Swift Testing), the
engine suite (563 XCTest, 99 skipped; 915 Swift Testing), the iPhone and iPad suite
(49 XCTest, 43 skipped; 162 Swift Testing), the experiment gate (87 XCTest, 207
Swift Testing) and unsigned Release builds.

Recovery could make a deleted, empty folder again on the card or the old backup. The
two cases for it (ad22ae24) pass with the fix and fail without it. That commit only
changes tests.

Still not tried: real drives pulled by hand, a faulty cable or hub, a drive that
reports data as saved when it is not, a real CODEX volume, or recovery in a signed build.

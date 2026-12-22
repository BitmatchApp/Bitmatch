# Transfer design notes • December 20, 2026

What matters when a crew hands over a second card? Measure time to a complete verified primary, time to the last verified backup, and what a retry can still prove after a failure. These are separate results. A fast primary cannot clear the card for erasure.

## Implementation comparison

I read these revisions and inspected their licenses. These are observations from source. The performance and failure tests here exercise BitMatch alone. The Swift implementation is original. No third-party code or assets were imported.

| Reference and license file | Useful behavior | BitMatch decision |
| --- | --- | --- |
| [FilmCan](https://github.com/qtld88/FilmCan/blob/b8d8be7291f8293669c7dffba61d47c2c0e67d4c/FilmCan/Sources/Services/FanOutCopier.swift#L1689-L1730) · [GPLv3](https://github.com/qtld88/FilmCan/blob/b8d8be7291f8293669c7dffba61d47c2c0e67d4c/FilmCan/LICENSE) | Each destination has a bounded writer channel. Verification has separate limits. | Keep one cursor per writer over shared immutable blocks. Verify independently. |
| [Ingesto](https://github.com/noar-justedit/ingesto/blob/a8cb5b3a9ff7ecb7084af2fe0a269c1193bd11b0/src/main/copy-io.js#L321-L466) · [GPLv3](https://github.com/noar-justedit/ingesto/blob/a8cb5b3a9ff7ecb7084af2fe0a269c1193bd11b0/LICENSE) | Bounded writes, backpressure, cancellation and closed streams. | Pause the reader when the oldest block is still needed. Retire only failed writers. Join every writer before cleanup. |
| [media-offloader](https://github.com/jamespero/media-offloader/blob/8b82a2b34fa4f385ce7f59757f0c49a57405e13c/crates/core/src/pipeline/pump.rs#L45-L111) · [MIT option](https://github.com/jamespero/media-offloader/blob/8b82a2b34fa4f385ce7f59757f0c49a57405e13c/LICENSE-MIT) | Shared buffers and a simpler path for small files. | Skip the rolling queue for one writer or one block. |
| [DIT Pro](https://github.com/WillZ5/DIT-Pro/blob/ac71d8879d47cb8064ba80104b956d953b9d8a81/src-tauri/src/workflow/mod.rs#L613-L772) · [MIT](https://github.com/WillZ5/DIT-Pro/blob/ac71d8879d47cb8064ba80104b956d953b9d8a81/LICENSE) | Primary-first transfers can signal source release early. | Keep the first destination as primary. Preserve the normal all-backup decision. |
| [SD Offload](https://github.com/t0nyz0/SD-Offload/blob/4af59628b8225488402ced4f19f9543f5286b527/Sources/OffloadEngine/SessionRunner.swift#L312-L367) · [MIT](https://github.com/t0nyz0/SD-Offload/blob/4af59628b8225488402ced4f19f9543f5286b527/LICENSE) | A staged file is checked before it goes onward. | Bind each relay to the pinned primary file and original checksum. Read the primary once for all followers. Withhold its last block until the stream matches. |
| [MediaBridge](https://github.com/blackkcold/MediaBridge/blob/637b24aa22485a93d07ddad8d10c2ed13a9a69f9/Sources/MediaBridgeCore/CopyEngine.swift#L232-L357) · [MIT](https://github.com/blackkcold/MediaBridge/blob/637b24aa22485a93d07ddad8d10c2ed13a9a69f9/LICENSE) | A saved offset supports resumption, truncating to the checkpoint. | Preserve the whole old attempt, ignore unsynced tail bytes and verify the full saved prefix. Write exclusively to a fresh destination. Require the original file and a complete new readback. |

## How to challenge this design

Use the [experimental offload checks](experimental-offload.md) on disposable data. Exercise both app-selected preview policies and lab fault injection. Keep the ordinary copy path as the control.

- Hold one writer on its first block. Another must reach the window limit while the reader stays bounded. Exhaust a drive, lose them all, and cancel while a writer is reporting an error.
- Change the primary on its last read. A direct writer must retain a warning and cannot receive that last block. Keep AppleDouble companions in the manifest and copy them from the card after media.
- Interrupt a retry again. Save each checkpoint separately and prove both old prefixes remain intact. Try a replaced file, missing marker, forged path, bad prefix, extra link, changed source and a torn tail.
- Before promotion, repeat on independent drives. Include a slow primary, multiple slow followers, mixed buses and actual disconnects. Measure first and last verification separately, vary run order and keep the workload fixed. Report reads for verification separately from payload bytes.
- Connect checkpoints to private app persistence, attempt lineage and explicit fresh-folder retries before exposing them. Revalidate provider access and identities after relaunch on iPhone and iPad. Keep the previous run, reports and source warnings intact. A checkpoint alone is never evidence for History, Remote, eject or ParaShoot.

## Timing sample from the Mac lab

Two passes in opposite order, per workload. Three local folders on one disk, two copy workers, two verify workers. Each read from the synthetic card waited 17 ms. The three writers waited 1, 10 and 42 ms per block. One clip was 60 MiB plus 27 bytes. Five clips were each 12 MiB plus 27 to 31 bytes. The driver reopened and hashed each file on each backup. These are mean milliseconds for the primary verification callbacks and for return of the whole operation, including final checks.

| Copy policy | One clip, primary | One clip, all | Five clips, primary | Five clips, all |
| --- | ---: | ---: | ---: | ---: |
| Ordinary | 1,488 | 1,595 | 1,069 | 1,095 |
| Read-ahead | 1,132 | 1,237 | 843 | 867 |
| Adaptive | 1,491 | 1,596 | 1,076 | 1,104 |
| Independent queues | 926 | 1,030 | 791 | 817 |
| Cascade with independent followers | 692 | 1,622 | 525 | 972 |

In these workloads queues finished the whole job first. Cascade finished the primary first. With one clip, followers had to wait for the entire clip to verify before they could start. With five, that work could overlap the next card read. Host load varied and the delays were artificial. These timings do not predict a particular camera reader, RAID or SSD.

A separate local process harness interrupted writing, verification, repair writing and repair readback for both queue policies and both publication styles on a follower. All 16 killed processes left interrupted journal records. The retry retained the source warning and no existing public media changed. A separate three-process test killed the first attempt and the retry after successive flushed checkpoints. The third attempt verified the file and left both earlier prefixes intact. These are process exits on a live filesystem. Power loss is untested.

## Physical media pass

The Dec 20 Mac run used a microSD card in an adapter and two independent exFAT SSDs. Each job wrote to fresh directories. A generated 54,527,042-byte selection included three clips with identical names in different folders, audio and AppleDouble metadata. A separate reader compared SHA-256 for each source file and both copies. No competing app was benchmarked.

Elapsed seconds to the last verified file on the designated primary and to completion of both backups, reversing drive order for the second pass. The primary is the first drive selected. It may finish second.

| Standard mode | A primary, A | A primary, both | B primary, B | B primary, both |
| --- | ---: | ---: | ---: | ---: |
| Ordinary | 29.69 | 29.75 | 29.63 | 29.78 |
| Adaptive writes | 29.65 | 29.70 | 29.30 | 29.39 |
| Read-ahead | 29.14 | 29.19 | 29.45 | 29.54 |
| Independent writers | 29.08 | 29.13 | 29.15 | 29.26 |
| Cascading | 29.74 | 29.80 | 29.99 | 30.10 |

One run per order cannot establish a speedup. In each cascade the payload counters registered 54,527,042 card bytes and the same amount from the primary. Metadata companions ran last. The last primary result followed most of the secondary work. Time to the first verified media file and time to a complete primary are different measurements. No early erase or eject permission follows from either.

A second test terminated the isolated writer process twice for each SSD order, after saving 8 MiB and 16 MiB of a 42 MiB + 271 byte clip. The third process copied the remaining 27,263,247 bytes from the card for the payload, checked the entire original separately and verified both fresh copies. The earlier folders were unchanged. These two runs used a deliberately small interval and a private test ticket.

### Journal recovery on the card and both SSDs

With the actual 256 MiB interval, the isolated helper stopped itself immediately after the journal accepted a checkpoint for a 264 MiB + 271 byte clip. A fresh process restored the interrupted row, linked a new attempt and reserved `A03-02`. It took 8,388,879 more payload bytes from the card. The separate full-card-file verification still ran. An external reader confirmed the original and both new copies and checked that the interrupted trees remained unchanged.

After binding saved hints to the source listing, another run reversed the drives and used a smaller interval. Recovery in `A02-02` passed the same checks. These used the preview engine and its actual journal, with a test-only process kill. No live user's journal or production media was changed.

Automated checks also reject an added clip, a replaced prior partial, a stale review and a second simultaneous recovery. With pipelining disabled, an app request for cascading falls back to regular copying. A separate test confirms that followers only start after the primary reports successful readback. The rolling read-ahead test is specific to strategies that overlap reads and writes on the same file.

### Workflow cross-check

[OffShoot’s cascade](https://docs.hedge.video/offshoot/features/cascading-transfers) can free the card early. BitMatch retains it through all readbacks. Its [stop and resume workflow](https://docs.hedge.video/offshoot/features/stop-and-resume) distinguishes completed files from partial ones. BitMatch keeps ordinary retry separate from explicit recovery into fresh folders. [Silverstack workflows](https://kb.pomfort.com/silverstack/hands-on/configuring-workflows/configuring-a-workflow/) distinguish multiple destinations from successive activities. Here users choose the first local drive and one scheduling method. They do not have to construct a workflow. These are documentation comparisons.

The mounted-volume drills below cover asymmetric destinations, three physical backups and constrained free space. A physical disconnect and mobile Files access still need testing. Killing a helper does not simulate every effect of power loss. The tests do not establish a speed ranking, card clearance on real footage or iOS filesystem behavior.

## How clip size and drive speed affect a transfer

Measure the same amount of media as one clip and as eight clips. Record the time when a drive has a verified result for **every clip** and when the **whole operation** returns. The first of those times says nothing about the final status of metadata, reports, other drives or permission to disconnect. A long file can benefit from overlapping reads and writes. Multiple file workers may already be overlapping that work on shorter clips.

### Repeat the local comparison

On a Mac, run this opt-in timing test from the repository root. It creates temporary files and three directories on the same local filesystem. It does not require external media. Keep the machine idle for comparative runs. The test reports timings without asserting that a particular mode wins.

```sh
BITMATCH_TIMING_SIZE=full xcrun swift test --package-path Packages/BitMatchEngine \
  --build-system native -c release --jobs 1 -Xswiftc -j1 -Xswiftc -gnone \
  -Xswiftc -enable-testing -Xswiftc -DBITMATCH_OFFLOAD_PREVIEW -Xswiftc -DBITMATCH_TIMING \
  --filter MixedSpeedTimingTests > timing.log 2> timing.stderr
```

Use fresh log paths. Keeping standard error separate prevents SwiftPM diagnostics from splitting a JSON line. Check for test success and 20 valid timing records. Omit `BITMATCH_TIMING_SIZE=full` for a 64 MiB check instead of 512 MiB. Set `BITMATCH_TIMING_PACE=none` to repeat without injected waits. The larger matrix writes about 30 GiB cumulatively, retaining only the current trial and source. Each successful `OFFLOAD_TIMING` line includes the per-file verification callbacks, completion time for each destination, time to the first complete set of clips, total operation time, write counts and payload reads from the source and relay. Independent SHA-256 comparisons are outside the timed interval. A missing result, unverified copy, unexpected reuse, changed original or digest mismatch fails the test.

### Three paced writers

A separate optimized preview driver ran this workload in both orders on December 20. Two copy workers and two verification workers processed 512 MiB of generated data per run. Each number below is the mean of two runs in seconds. The columns show **first drive with all clips verified / whole job**. Every payload was checked against an independent SHA-256 digest.

| Method | One 512 MiB clip | Eight 64 MiB clips |
| --- | ---: | ---: |
| Ordinary | 15.11 / 16.27 | 8.06 / 8.21 |
| Adaptive writes | 15.15 / 16.36 | 9.41 / 9.66 |
| Read-ahead | 10.85 / 12.08 | 8.07 / 8.24 |
| Independent writers | 9.71 / 10.93 | 7.99 / 8.15 |
| Cascading | 7.27 / 16.78 | 5.56 / 10.00 |

For each 4 MiB block, the source had a 30 ms pacing interval and the three writers had 0, 21 and 59 ms respectively, shared across workers. Reading a verified primary bypassed the source delay. These waits occur **outside** the measured write syscall. They test scheduling under backpressure, not the response of the adaptive controller to an actual slow device. All folders shared one internal SSD. Host load varied. This comparison cannot predict a RAID, HDD or specific camera reader.

Independent writers overlapped work on a long clip. With eight clips, ordinary copying already overlapped files. Cascade delivered the primary sooner in both cases, but the other writers had to wait for at least one verified file. An automatic policy would need to distinguish those goals. It should not infer the best strategy from capacity, model name or negotiated USB speed alone.

### Two physical drives with very different write speeds

The same preview engine copied four 64 MiB clips and their AppleDouble companions from a microSD card to two separate exFAT SSDs. The faster SSD was selected first. No delays were injected. These are single observations, in run order, in seconds. Each trial used fresh folders and Standard verification. An independent reader then checked each clip and companion on each drive against the source.

| Method | All clips verified on faster SSD | All clips verified on slower SSD | Job returned |
| --- | ---: | ---: | ---: |
| Cascading | 4.03 | 142.24 | 142.31 |
| Independent writers | 140.66 | 141.20 | 141.28 |
| Ordinary | 140.79 | 141.45 | 141.48 |

The fast-drive column measures callbacks for the four media files. Metadata companions can still be pending. The primary remains in use as the relay source, and no early eject or card clearance follows from that column. The independent writer buffer is bounded. It cannot absorb an entire card when a drive falls far behind. An initial instrumentation run in the opposite order rejected reused metadata and was excluded. The corrected driver permits reuse only for verified AppleDouble companions.

Both SSDs reported 10 Gb/s links. A separate test outside BitMatch wrote the same 16 MiB payload to fresh files, called fsync, reopened with caching disabled and checked each digest. With and without uncached writes, sync alone took 8.53–8.67 seconds on one SSD and 0.019–0.032 seconds on the other. That isolates a storage-path bottleneck. It does not identify a defective component or measure sustained write performance.

Replacing only the slow destination with local SSD storage, the same card completed in 3.19 seconds with ordinary copying, 3.31 with adaptive writes, 3.14 with read-ahead, 3.15 with independent writers and 3.76 with cascading. Each figure averages two runs in opposite orders, reversing the destinations as well. With both writers keeping up, the extra relay read did not help overall completion.

The checked-in timing test also passed locally in the 64 MiB configuration both with and without pacing. Each run produced 20 parseable results. These are functional checks, separate from the longer measurements above.

## Failure drills on mounted volumes

The Mac preview engine at `ee3e8650` ran in an isolated command-line host with Standard verification, two copy workers and two verify workers. Only generated files were used. The source was a FAT32 microSD, and the two surviving targets were an external exFAT SSD and internal APFS storage. A third destination was a disposable HFS+ disk image. For source-loss tests the image held the input instead. The driver stopped just before writing the third 4 MiB block on a chosen lane, changed the mount or its free space, then let the real write proceed. It did not inject a successful or failed result.

| Failure | Observed result |
| --- | --- |
| Too little space at start | A 192 MiB image was refused by the capacity check before copying a 64 MiB + 271 byte clip. |
| Only 6 MiB left after writing began | Ordinary, adaptive, read-ahead, independent and cascading modes all failed the full destination. Both healthy copies verified and passed independent SHA-256 checks. No live evidence for the job. |
| Follower detached mid-write | Independent and cascading modes each finished and verified both available copies. The detached copy failed. |
| Primary full or detached before readback | Neither case relayed any movie bytes. The followers reported missing proof. Metadata can still be copied from the card. |
| Primary detached **after** readback | The first verification callback succeeded. The engine read 24 MiB from the primary before losing it. The final check withdrew that success. All three movie results failed. APFS left no movie. exFAT retained a 16 MiB prefix with an incomplete status marker. |
| Source detached during independent copying or during relay | Both threw a source read failure. In the relay run, even two complete byte-matching movies could not satisfy the final source check. Neither run marked the transfer verified. |

Since December 22, 2026, a primary that cannot supply a file no longer fails the others: they copy that file from the card, and two card reads that differ fail as a card fault. A follower that already holds part of the file under its final name still fails and is never rewritten. The primary rows above describe the earlier behavior.

A fresh cascade of the same clip to three physical destinations (external exFAT, internal APFS and a second external exFAT SSD) passed independent checks on all three. Both surviving folders from the failed relay were byte-for-byte unchanged. The driver selected fresh output folders. The Retry button was outside this test. A normal filename in an exFAT transfer folder does not establish that a clip finished. Check the transfer verdict.

### Partial recovery with the normal checkpoint interval

The private journal and ordinary Standard writer used the default 256 MiB interval. For a 640 MiB + 271 byte movie, the test terminated the writer process immediately after saving 256 MiB and again after saving 512 MiB in the next attempt. Each relaunch used the journal to reserve fresh output folders. The third attempt read the remaining 128 MiB + 271 bytes as card payload, plus a separate 4 KiB AppleDouble file. The engine also checked the full original separately. Independent reads confirmed both final hashes, the unchanged card and both untouched prior attempts.

In a separate run, a one-byte change to the first saved prefix preserved its size and modification time. Recovery refused both movie results and withheld live evidence. A shorter partial remained under its original filename on exFAT with an incomplete warning. Retain the card and start a fresh attempt after this failure.

These are engine checks under concurrent system load. Forced disk-image detachment exercises a lost mount. It does not reproduce a USB controller losing power, an actual cable pull or a mobile Files provider suspending access. No production volume was filled, detached or repartitioned.

### A second interruption while checking a partial

[MediaBridge’s tests](https://github.com/blackkcold/MediaBridge/blob/637b24aa22485a93d07ddad8d10c2ed13a9a69f9/Tests/MediaBridgeCoreTests/MediaBridgeCoreTests.swift#L168-L205) and the MIT implementation above informed this check. BitMatch preserves the old attempt. While streaming that attempt into new folders, it must hash each block but withhold new recovery points until the entire saved portion matches its checksum and the open file still matches its recorded identity.

Before the fix, the small regression fixture saved a 4 MiB checkpoint while replaying an 8 MiB partial. After a one-byte change to the partial, a snapshot of the interrupted retry offered another recovery and accepted it into the queue. The failed copy never earned verification. After the fix, the same snapshot refused the request. Tests also change the last saved byte and interrupt writes on either side of the validation boundary.

A separate macOS process harness used a random 523 MiB + 191 byte file, two backup folders and the normal 256 MiB checkpoint interval. The preview engine ran first with forced direct writes on APFS, then with ordinary drive detection on two mounted exFAT disk images. Each case began with SIGKILL immediately after saving 512 MiB. A new process reopened the journal for each step.

| Next attempt | Result on both sets of destinations |
| --- | --- |
| Kill the writer again after 65 blocks | Both 260 MiB partials retained incomplete warnings. A fresh process refused recovery from the child attempt. |
| Flip one saved byte while preserving length and modification time | Both copies failed with 508 MiB written. Both warning files remained incomplete. The interrupted child supplied no recovery option. |
| Kill immediately after checking and saving 512 MiB again | The next process read the remaining 11 MiB + 191 bytes as payload, checked the full original and verified both backups in fresh folders. Independent SHA-256 checks matched. |

The harness checked the original and both prior output trees after each case. The injected mutation was included in the baseline for the damaged case. These tests simulate process loss on local storage. They do not simulate a power cut or establish transfer speeds on independent buses.

A fourth case remounted both exFAT images after the first process died. One attempt stopped at the free-space check with 1.196 GB available and 1.548 GB required, even though only 11 MiB + 191 bytes of new payload remained. After clearing the earlier fixtures and repeating with a new source, one image was temporarily busy. A normal detach succeeded on retry. Both volumes returned, the journal reopened and both new copies passed independent SHA-256 checks. The earlier files remained unchanged.

The first parallel preview run had five `.busy` errors. All 50 fan-out tests passed with `--no-parallel`. The suite now serializes separate test cases so they cannot flood the bounded drive workers. Each transfer still uses its concurrent writers. With that change, the default runner passed 50 preview tests and 75 experimental tests including both new regressions (overlapping counts). The unflagged macOS Release engine and the arm64 iOS 18 preview engine compiled. This pass exercised no iOS device or Files provider.

```sh
swift test --package-path Packages/BitMatchEngine --jobs 1 --no-parallel \
  -Xswiftc -DBITMATCH_OFFLOAD_PREVIEW --filter FanOutTests
swift test --package-path Packages/BitMatchEngine --jobs 1 --no-parallel \
  -Xswiftc -DBITMATCH_EXPERIMENTAL_DIT --filter 'FanOutTests|SchedulerTests'
```

### Three physical backup devices

One 640 MiB + 271 byte clip plus a 4 KiB AppleDouble companion, read from the microSD. Destinations in order were the faster external SSD, the internal SSD and the slower external SSD. The three media columns are seconds to the successful movie readback callback. The last column includes the companion and final checks.

| Method | First external SSD | Internal SSD | Second external SSD | Whole job |
| --- | ---: | ---: | ---: | ---: |
| Independent writers | 349.90 | 349.11 | 351.18 | 351.85 |
| Cascading | 12.46 | 360.76 | 363.04 | 363.09 |

Each method ran once in this order, with no delay injection. Both jobs verified every row, produced live evidence and passed separate SHA-256 checks. Cascading read 671,088,911 movie bytes from the verified primary to feed both followers. The primary had to stay connected. The other two writers still shared a bounded buffer, so the slow drive could limit the internal SSD. This is evidence for earlier **primary movie verification** under severe imbalance. Timing differences in whole-job duration are inconclusive given system load and run count. Do not infer a general speed ranking or enable early eject.

### Regression checks

The new tests in `FanOutTests` move a fixture directory after relay writing starts. One replaces the primary at the same path with a byte-identical copy. The other removes the source, then checks the source-read failure even though both destination movies contain every byte. The optimized physical runs above used the same engine source as these tests.

On macOS, six targeted tests passed with `BITMATCH_OFFLOAD_PREVIEW`. The broader debug run passed 74 tests with `BITMATCH_EXPERIMENTAL_DIT`, including the two new cases. The totals overlap. To repeat the checks, use an isolated scratch directory and a single build worker.

```sh
scratch=$(mktemp -d)
swift test --package-path Packages/BitMatchEngine --scratch-path "$scratch" --jobs 1 \
  -Xswiftc -DBITMATCH_OFFLOAD_PREVIEW \
  --filter 'FanOutTests.cascade|FanOutTests.applicationRouting|FanOutTests.journalRecovery'
swift test --package-path Packages/BitMatchEngine --scratch-path "$scratch" --jobs 1 \
  -Xswiftc -DBITMATCH_EXPERIMENTAL_DIT \
  --filter 'FanOutTests|IndependentWritersTests|PartialCheckpointTests|InterruptedCopyTrialTests|SchedulerPermitTests|SchedulerTests'
```

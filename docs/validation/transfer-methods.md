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

The next hardware pass should include asymmetric destinations, three independent physical backups, constrained free space, a true disconnect and mobile Files access. Killing a helper does not simulate every effect of power loss. The tests do not establish a speed ranking, card clearance on real footage or iOS filesystem behavior.

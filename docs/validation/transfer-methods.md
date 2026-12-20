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

Use the [experimental offload checks](experimental-offload.md) on disposable data. Keep independent queues, cascading and partial recovery behind both lab conditions. On all platforms, keep the ordinary copy path and the two existing opt-in choices unchanged.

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

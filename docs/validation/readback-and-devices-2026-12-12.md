# Readback recovery and physical device checks

December 12, 2026. Local candidate based on `ebca4b72` after the 0.3.0 release. The Mac and phone/tablet test builds used the same engine source. No public builds or feeds changed.

## Reproductions and changes

Two tests reproduced failures on the released engine using disposable files. A dangling link at the intended `.bitmatch-failed` name was replaced. A retry of `DCIM/100CAM/clip.bin` wrote a stray `clip.bin` at the destination root and failed to recover the nested clip.

Both the initial move and restoration now require a no-replace rename. A retry uses the selected source root and the original relative path, without preparing another status marker or repeating the directory walk. A retry refuses a newly occupied name. If marking is unavailable, the failed result keeps its actual path and the copy remains unverified.

## Card and backups

The source was a removable FAT32 microSD card in an SD adapter. The backups were a USB exFAT SSD and disposable local APFS storage on the Mac. All transfer tests used newly generated content in unique marked directories. The three volumes have distinct physical stores. Before testing, an independent reader saved and hashed the existing user files outside the checkout. File counts, modification times, sizes and SHA-256 digests were rechecked after fixture cleanup. No volume was erased, formatted or ejected.

- The empty-file and Standard retry test passed. Both backups were verified again and the saved ASC MHL histories were unchanged. A separate SHA-256 comparison matched all 134 generated files on each backup.
- An initial independent check expected every AppleDouble companion to be a standalone file on APFS. All 138 differences were companion paths. The independent comparison of the generated payloads passed. The engine separately validates the companions, records selection and checks the complete source snapshot.
- A disposable rename probe refused an occupied name on all three volumes. A free name succeeded on APFS and FAT32. The exFAT driver returned ENOTSUP. Plain rename is unsafe as a fallback.
- The first nested mismatch test assumed a single source file. The card also contained three OS-created companions. The revised test counts the full manifest and injects corruption only into the generated clip’s copy stream.
- That test passed both sequentially and with pipelining. APFS retained the bad copy under its marked name and verified the new nested copy. exFAT refused exclusive rename, kept the suspect bytes in place with one incomplete marker and withheld the verdict. Neither produced a stray copy at the root.
- All nine compact trials passed. Each of Quick, Standard, Thorough and Paranoid ran sequentially and pipelined, followed by a reuse check on the Standard pair. The 14 generated files and 18 system companions totaled 12,661,126 bytes. The source snapshot and prior history matched after the retry.

The local runner supplied a private folder on internal APFS for the second backup. The public drive script still requires three dedicated physical volumes. Its new `--compact` plan uses the same three XCTest methods. The script now accounts for all eight retained outputs per backup, including when a large case follows. All 30 Python runner checks passed using mocks and temporary directories.

## Link rates and time remaining

A read-only walk of the Mac’s IORegistry matched each mounted test volume to its parent disk. The SD slot reported SDR104, 200 MHz, four bits wide. The USB SSD negotiated 10 Gb/s. The [CablePeek project](https://github.com/diegobruegger-prog/cablepeek#good-to-know) describes link-based copy times as best cases. No external app was installed. The product’s time estimate still uses observed copy progress.

The Mac app then completed six runs of `PhysicalWorkflowEvidenceTests.testPhysicalCardToTwoBackupsAndSavedEvidence` with 67,110,046 selected bytes per run. These used the microSD, the USB SSD and a private APFS disk image on the Mac’s internal disk. The three pairs alternated order. All fresh outputs passed the independent file hashes, Check, saved history and regenerated PDF preview checks. The harness removed only its own fixtures and detached the private image.

| Median seconds over three runs | Copy | Verify | Overlap | Pipeline returned | ASC MHL | Queue settled |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Standard | 1.098 | 0.204 | 0.033 | 1.341 | 0.211 | 2.242 |
| Thorough | 1.987 | 0.209 | 0.029 | 2.230 | 0.214 | 3.100 |

Phases overlap. Queue settlement includes automatic reports and journal updates. Independent checks ran afterward. This was a small steady-state comparison with the same connections, no cache purge and other work on the Mac. It cannot predict full-card times. A slow negotiated USB link could support a diagnostic hint when the volume can be identified, without guessing whether the cable, hub, port or device caused it.

## Physical devices

On iPad Air (5th generation) with iPadOS 26.7.3 and iPhone 14 with iOS 26.7, each standalone run passed 118 tests, skipped 27 opt-in cases and reported no failures. Both exercised a two-destination local copy and withdrawal of the verified verdict after one backup changed. These used private device storage. External drives were attached to the Mac.

| Controller | First USB network reply | USB network to Wi-Fi | Wi-Fi to USB network |
| --- | ---: | ---: | ---: |
| iPad Air | 112 ms | 3.26 s | 3.16 s |
| iPhone 14 | 110 ms | 3.18 s | 3.15 s |

The controller dropped individual sockets with both paths available. Each leg required a fresh session, a new snapshot and an authenticated History reply. The final wired Start triggered a Mac copy. Both devices also passed the separate loopback-only USB bridge experiment. The bridge is a development test tool.

Both devices were paired, unlocked and connected to Xcode with Developer Mode enabled. These tests cannot establish cable-only behavior on a stock device with Developer Mode off. The paired walkthrough uses disposable Mac folders and a test receiver. It does not confirm any action in the vendor’s ParaShoot app.

The first iPad UI attempts stopped while Xcode was enabling automation mode. A later native retry succeeded. Both devices passed the paired walkthrough and lost-reply case. The Mac kept the existing card untouched in one of two identically named backup folders, applied the same new suffix on both and recorded only one Start. The controller required review of Mac history after the reply was deliberately lost.

Both devices also passed the changed-plan test. The Mac changed a transfer setting after preview. The first Start was refused with an empty journal. After review, a fresh Start produced one transfer. In the timeout test both controllers displayed that nothing was sent and the simulated ParaShoot receiver recorded zero requests.

The final cross-check matched 14 successful paired runs to 28 individual Mac and device result bundles. Each executed one passing test. These comprise seven cases on each device, including the mounted-card run below. The earlier iPad automation startup failures are excluded from the pass count.

### Remote with the mounted card

A local test-only variation of the Mac station used the same engine and checked the mounted volume IDs and owner markers before selecting the fixtures. Each controller established USB networking, switched to Wi-Fi and returned to USB networking. It then issued Start for a new card subfolder with two backup folders both named `Backup`. The media traveled between drives connected to the Mac. Neither mobile device mounted those drives.

| Controller | Initial USB | To Wi-Fi | Back to USB | Independent SHA-256 |
| --- | ---: | ---: | ---: | --- |
| iPad Air | 116 ms | 3.17 s | 3.15 s | 4/4 files on both backups |
| iPhone 14 | 117 ms | 3.33 s | 3.15 s | 4/4 files on both backups |

Each run used 4,263,938 generated bytes, including an empty file and a nested file one byte over 4 MiB. The Mac wrote one history record per run. Its internal `issues` state reflected expected exclusions. The selected files verified, and the card subfolder never qualified for whole-card clearance. Each run removed its marked test roots and rechecked all 455 pre-existing files with zero extra user files.

## Focused regression checks

The engine checks passed 35 XCTest and 84 Swift Testing cases. The Mac test bundle passed 113 tests across journal persistence, queue presentation, verdicts and mocked ParaShoot behavior. The physical cart runner passed 15 offline guard checks.

The first process-death smoke run rejected a new error classification. When a fully written private ASC MHL stage is abandoned before publication, classic MHL discovery sees the file but refuses its format. The regression now explicitly requires discovery to fail with `unsupportedEvidence` at that boundary. The test still requires preservation of prior evidence, independent readback on retry and a valid newly published history.

All 20 full-matrix cases then passed. An owned worker was terminated at copy and MHL boundaries on disposable APFS (4), HFS+ (4), exFAT (6) and FAT32 (6) images. All 20 reopened journals durably classified the transfer as interrupted. This tests process death. It does not test power loss or physical removal during a write.

## Reconnection and drive information

A separate Mac test saved a two-backup transfer as interrupted with one complete clip in its first destination. A new journal and coordinator reopened the record, checked the original locations and retried through the queue. Both files verified. The first clip kept its file number and modification time. The other destination received the missing clip. Reloading the saved results showed the interrupted attempt and the linked retry. A missing backup prevented admission in a separate test.

The connection panel read SDR104 from the real SD slot and 10 Gb/s from the SSD. A second lookup with deliberately wrong volume IDs produced no readings. The slow shared hub example used simulated registry data. Neither the speed nor a shared USB path changes a verification result, a count of independent copies or the time estimate.

The first device screenshots exposed a layout problem that text recognition alone missed. The Retry transfer title sat roughly 21 points to the right of the button center at default size and 30 points at a larger accessibility size. The snapshot test now uses text recognition to locate each row and compares the visible lettering with the center of the form, allowing three points. This check caught the offset in all six original captures.

All 87 focused checks passed with no skips in this pass. The drive engine had 9 tests, the Mac host had 70 and the physical iPhone 14 and iPad Air ran 4 snapshot tests each in isolated test apps. The final Retry transfer buttons were at least 48 points tall. Independent measurements of the light, dark and larger-text captures put the title within one point of horizontal center on both devices. The sampled white-on-blue contrast was about 7.6 to 1.

These device tests rendered Settings, reconnection and recovery with fixtures. They also checked that the out-of-space message appears and that merely opening Reconnect preserves the interrupted record. The Mac coordinator test exercised the retry itself. The iPad used the reported mini viewport for the Settings check. The reporter’s exact hardware and a live disconnection during a transfer remain untested.

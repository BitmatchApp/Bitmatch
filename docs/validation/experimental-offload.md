# Offload experiments and hardware checks

These checks live on the feature branch. The app still starts with the normal transfer engine. A trial never supplies a History row, a card verdict, an eject decision or a ParaShoot handoff.

## Repeat the synthetic checks

On a Mac with Xcode, run `Scripts/test-experimental-offload.sh` from the checkout. Allow several GB of free local space for the build and the temporary images. The script needs no hardware arguments. It uses one build worker and checks that the named cases actually ran. It also compiles the engine with the experiment flag and without DEBUG, then checks that experimental entry points are absent. This is a compiler check only. Signed app and TestFlight builds still need their own release checks.

- **Three destinations.** A FAT32 source feeds APFS, exFAT and FAT32 images. Compare ordinary, buffered and interrupted runs for the same clip. The expected payload is one source read in each run. Reopen the surviving files and check the SHA-256 digests. A dropped direct writer keeps an incomplete marker and its partial bytes. All images share the host disk.
- **Verified relay.** Scheduler tests use three disposable folders. The primary must support pinned publication and readback. Each file needs its own proof from the initial source read and the primary readback before the other two copies can start. Check missing evidence, a changed donor, collisions, duplicate basenames, stalls and cancellation. One worker slot stays available for the card while it still has work. A faster first backup does not establish a faster whole transfer or permission to remove the original.
- **Read-ahead.** The lab can overlap one future read with current writes. A scoped child must finish before the reader closes. Test cancellation during both card and donor reads. Read-ahead and buffered writes are mutually exclusive.
- **Adaptive writes.** Both DEBUG and BITMATCH_EXPERIMENTAL_DIT plus an internal test hook are required. Each destination writes in order. Faster drives can get ahead inside one shared batch. The next batch waits until all writers finish or fail. The maximum payload is four 4 MiB buffers per active file, shared across its destinations. Multiple file workers can hold separate windows. Timings measure writes, excluding waits in the test hook. This does not set bus priorities. No hardware speedup has been measured.
- **Recovery.** Only the private trial can create the fixture. It flushes a prefix, closes the files and records immutable identities and digests. The caller must keep the local ticket separate and trusted. A fresh output can use a prefix after comparison against the card. An optional complete primary can supply the remaining bytes only after an independent read against the original digest. The trial always rereads the card and complete result. Payload counters exclude verification I/O. Cancellation leaves the failed attempt untouched. A new UUID permits a separate attempt. The experiment never edits an existing partial, appends to a live copy or trusts an imported checkpoint.
- **Disconnection.** The writer receives ENOTCONN at a known chunk boundary. The journal reload follows a real detach and remount of private images. A retry must preserve the partial and keep the old marker incomplete. Only a separate, fresh folder receives a new copy. The simulated error does not reproduce server caching, broken credentials or a stalled network call.

Use [the mounted fault matrix](../TRANSFER_MATRIX.md) for other filesystems and an isolated SMB share. The direct-write cases require an explicit lack of hard-link support on SMB. A skipped case does not constitute a pass on that share. See the [ASC checks](ascmhl/README.md#experimental-handoff-audit) for interop.

## Software checks on December 20, 2026

The targeted run on Apple silicon with macOS 27.0.1 and Xcode 27.3 passed 80 XCTest tests and 93 Swift Testing tests. The ordinary, windowed and interrupted three-destination runs each read 8,388,799 bytes of source payload for the same 8,388,799-byte clip. The non-Debug object check found the normal writer and no experimental entry points. This check used the Release configuration with optimizations disabled.

On iOS 27 simulators the iPhone 14 and 11-inch iPad Air (M2) each passed 41 tests in seven selected suites. To repeat the disconnect case, run `BitMatch-iPadTests/IOSFileAccessTests` in the BitMatch-iPad scheme. The test uses the app's Files adapter, disposable app-container folders and an injected error between writes. Both sequential and pipelined verification check the surviving copy, the partial bytes and marker on the other destination, and a fresh retry. No physical USB path, provider permissions or background suspension is exercised.

The pinned ASC reference tool accepted the ordinary APFS handoff. On exFAT and FAT32 it returned 21 for extra files. After the audit checked the exact metadata exceptions, the official verification and inventory comparison succeeded on the original and moved fixtures. The altered clip was rejected on all three. The check covers a single BitMatch generation on a stationary volume.

## Hardware still needed

Use newly generated clips and disposable targets. Keep personal drives, existing camera negatives and production shares out of interruption tests. Record OS and build, reader, hub, cable, filesystem, source and backup identities, mount transitions and the exact result of every attempt.

1. Connect two physically separate backup drives. Repeat with two partitions on one disk as the negative control. Run one long clip and a small-file tree. Record copy and readback time separately. Check every destination against an independently recorded source digest. Do not count a shared disk twice.
2. Repeat through Files on an iPhone and an iPad. Select real external folders. Cover declined access, cancelled pickers, background and foreground transitions, termination, reopening History and revoked access. Retry on the original drive, then try a different drive with the same name. Never infer identity from a display name.
3. On a dedicated disposable SMB share, capture the server and share identity and advertised link capability. Interrupt only this test connection while a large clip is writing. Reconnect the original share, then test a different share using the old mount name. An uncertain identity must require a new transfer. Preserve all incomplete output. Do not change system sharing settings for the synthetic tests.
4. Keep the original source and failed output through recovery. Check the old attempt, the fresh folder, reports, Remote and card status. A partial copy, metadata exception or test measurement must never supply erase clearance.

Leave experimental behavior disabled until device results support a separate feature decision.

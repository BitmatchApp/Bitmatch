# Synthetic camera cards on a USB SSD

December 12, 2026 · BitMatch `49b7f117` · macOS 27.0.1 · Apple silicon

The shared transfer engine passed the ten checks below using temporary folders on the laptop’s APFS volume and one physical USB SSD formatted as exFAT. A separate Swift process ran each operation. The harness linked 51 cached engine objects and refreshed 15 objects from the checkout, including the transfer journal. It used the production file access, transfer pipeline, folder reservations, checksum history, Saved Check and completion verdict code.

## Results

| Check | What happened |
| --- | --- |
| Backup identity | Two folders named Shoot on the SSD resolved to one disk and produced a warning. |
| Copy in both directions | Quick, Standard, Thorough and Paranoid each copied the eight selected files in each direction. Quick never claimed checksum verification. The other modes produced readable ASC MHL histories. Standard reruns with pipelining disabled reused all eight files and preserved the existing histories. |
| Duplicate card names | Two different sources named A001 with matching filenames landed in A001 and A001-02. The first backup and its history stayed unchanged. |
| Changed and missing files | Saved Check identified exactly one changed file after a one-byte alteration. Moving the restored file out of the backup yielded exactly one missing file. Putting it back yielded eight matches. |
| Conflicting destination | All four modes refused a same-size file differing by one byte, preserved the existing file and withheld a verified history. |
| Relaunch and retry | In each direction, a process exited after reserving the output. One complete clip was staged. The next process recovered the interrupted job, reused that clip and completed the remaining seven files. |
| Two destinations and injected failures | A clean Standard run verified both copies. Injecting a full-disk error on the SSD’s second write chunk or a read error during verification preserved the good copy and withheld success for the transfer. Cancellation during writing and verification propagated. All four unsuccessful SSD outputs had incomplete warnings and no verified history. |
| Abrupt termination | A child process exited without unwinding after 4,194,304 of 4,194,305 bytes. The next process found an interrupted job. Retry rejected the partial clip and preserved its bytes and warning. A fresh A001-02 backup verified. |
| Folder identity | Eight attempts rejected a different backup with the same name and accepted the original locations. All eight resolved again after reopening the journal on the same mount. |
| 128-file batch | Standard verified 13,840,831 bytes including four repository MXF samples, an empty file, accented names and sizes immediately below, at and above 4 MiB. The second pass reused all 128 files. The independent source and backup manifests matched, and the ASC MHL history stayed unchanged. |

## How to interpret the evidence

Independent Python SHA-256 checks compared media bytes by relative path and checked source modification times. The batch manifest digest was `e520a451d955db86cf023b269a45f11b3afabb27f28744442f90d5034c9b2c9d`. Each sorted line contains the lowercase SHA-256, two spaces, the NFC relative path and a newline, encoded as UTF-8.

The first harness checks counted macOS metadata and BitMatch status files as extra media. The repeat accounted for the status records separately and used BitMatch’s normal AppleDouble review. The exFAT source had 12 recognized companions in addition to the eight selected files. The checksum modes verified those eight and correctly withheld a whole-card verdict. The generated file named `._legitimate.txt` was copied and hashed.

The runner used an exclusively created directory with an ownership marker. During cleanup, macOS listed an accented filename in decomposed form. Descriptor-relative removal required the composed spelling. The cleanup helper now rechecks that both spellings identify the same single-link regular file on the selected device and refuses an ambiguous name. All 26 tests in `Scripts/test_physical_drive_runner.py` passed. The external test directory and its metadata companion were confirmed absent after cleanup.

## Release limits

This pass exercised the Mac engine. It did not run a signed iOS app, a reader, a physical cable pull, sustained large-media workloads or a real ParaShoot receiver. One destination in the two-copy case shared the laptop’s storage with the source. No SSD was filled or unplugged. The full [physical test procedure](../HARDWARE_TESTING.md) still requires separate devices.

Before a public release, check the [Settings fix](ios-settings-2026-12-12.md) in the signed candidate, exercise [recovery](reconnect-2026-12-12.md) from Files on a physical device, and complete the [cart walkthrough](remote-parashoot-cart.md) for the features being released. Earlier [iPhone and iPad connection tests](physical-remote-2026-12-11.md) used Developer Mode.

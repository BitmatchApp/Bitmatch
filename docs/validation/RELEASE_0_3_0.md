# BitMatch 0.3.0 (35) release checks

December 12, 2026 · Source `cffff985` · macOS 27.0.1, Apple silicon, Xcode 27.2

## Why the candidate changed

The signed Mac app in build 34 copied a DCIM subfolder correctly but displayed “Safe to erase” in Queue and History and wrote `safeToErase: true` in its JSON report. The transfer only covered that folder. TestFlight build 34 was uploaded for processing and kept out of the public beta group. Its Mac disk image was withheld.

Build 35 recognizes subfolders beneath /Volumes on Mac and the LiveFiles provider and volume components on iOS. The classifier uses the saved selection and the path used during the run, even when the drive is offline. It can disqualify a whole-card claim. The actual Mac handoff still requires a matching live detected card, a qualified verification result and a fresh check that the queue no longer needs the volume. Other providers can hide the volume boundary. Select the entire card and independently check coverage before reuse.

## Local checks

- 58 engine tests in 10 suites passed, including transfer completion, evidence scope, volume naming and Remote safety tests. The coverage case checked 100,000 files across two backups.
- 230 Mac tests in eight suites passed. The final run included ParaShoot, Queue, History, finish notices, reporting, Remote and preferences. New tests exercise a mounted card root and subfolder for three path forms after an encode/decode round trip. They check CSV and JSON History exports, notification text, missing file evidence and the absence of ejection.
- On macOS I verified the signed ParaShoot 2.3.16 package and extracted its app into temporary storage. The shipping receiver check accepted its suspended process before it ran and rejected the test process. A private pipe received a single LF-terminated Unicode mount path. The Settings probe wrote nothing. Wrong file types, symlinks, absent and disappearing readers, 13 malformed names and an attempted duplicate send were rejected.
- On build 34, the BitMatch menu shortcut opened ParaShoot directly. The pane showed the stopped receiver, Get ParaShoot, Check Again and all three mutually exclusive choices. The signed app refused a 256 MB test destination with insufficient space. The sample report settings and after-verification preference were restored.

## Boundaries

No commercial footage or live drive was used in these release checks. Separate disk images share a physical device. These checks do not establish independent hardware redundancy. No erase request went to the live vendor application. A real camera card, two independent backup drives, a ParaShoot confirmation cancelled by the operator and a cable-only session with Developer Mode off remain field checks. See the [cart procedure](remote-parashoot-cart.md).

Earlier [physical iPhone and iPad tests](physical-remote-2026-12-11.md), [Settings appearance checks](ios-settings-2026-12-12.md), [synthetic USB SSD checks](synthetic-usb-ssd-2026-12-12.md) and [broader suites](overnight-2026-12-12.md) ran on earlier revisions. No full suites, iOS simulators or physical mobile installs were run for this final candidate.

## Signed build 35

- The Intel and Apple silicon app and the disk image passed notarization, stapling and Gatekeeper checks. Mounted the image read-only, verified the app’s signature and entitlements and compared its executable byte for byte with the smoke-tested copy.
- The subfolder test copied three files totaling 5,299,194 bytes. A fourth file outside DCIM was absent as expected. The row said “Selected files verified” without an Eject action. JSON contained `safeToErase: false` and the PDF said “Only the selected folder was checked. Do not erase the card.” History also downgraded the build 34 result on relaunch.
- Selecting the root of the same mounted image covered all four files. The signed app recognized the card, displayed “Safe to erase” and left it mounted with “Open ParaShoot on the Mac and review the card manually.” The receiver was closed. After quitting and reopening, Queue withheld the old live clearance. The test preference was restored to Do nothing.
- Independently checked all seven outputs against the source bytes, the CSV and JSON checksums, the SHA-256 manifests and the ASC MHL MD5 values. Parsed the MHL chain files and extracted text from both PDFs.
- Copied the same folder twice with 850 files and twice more with 1,970 files to four distinct directories. Each file matched. The next copy was cancelled from the File menu with 2,473 of 7,200 files on the destination. The queue paused with “Keep the card.” Removed the test rows from the queue, leaving their history intact.
- The iPhone and iPad device archive and exported IPA passed the release checks. The signed pair passed the Remote declarations, iOS background and privacy, and Mac sandbox and ParaShoot entitlement checks. The public TestFlight group contains build 35 with What to Test and automatic notifications. Submitted for external Beta App Review.

Mac disk image SHA-256
`34eec64c2c4618b81207f997951dc658cf6be922acbeb5bd5064dd56da04064e`

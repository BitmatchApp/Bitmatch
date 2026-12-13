# BitMatch 0.3.1 (36) validation

December 13, 2026. Final candidate `004d50fe` on Apple silicon, macOS 27, Xcode 27.2 (27B52). The Mac, iPhone and iPad use the approved folded check with an evenly segmented ring. Copy scheduling is unchanged. No SSD relay or adaptive buffering is included.

## First candidate checks at `d2d72028`

| Check | Passed | Skipped | Failed |
| --- | ---: | ---: | ---: |
| Engine XCTest | 425 | 95 | 0 |
| Engine Swift Testing | 579 | 7 | 0 |
| Mac app | 1,863 | 45 | 0 |
| iPhone 14 simulator, iOS 27.0 | 116 | 36 | 0 |
| iPad Pro 11-inch simulator, iOS 27.0, focused selection | 17 | 0 | 0 |
| Mac and iPad simulator paired walkthrough, one test on each side | 2 | 0 | 0 |
| Offline release entry point checks | 22 | 0 | 0 |

The tests used the project’s serial engine and Mac runners and both mobile test targets. Counts exclude skipped checks, including opt-in hardware, stress and capture probes. Debug simulator compilation and both Release builds passed. Launch policy was also exercised in isolation across all eight combinations of previous destination, local work and saved pairing. Removing the local work guard failed that check.

Both simulators opened Remote through the task navigation and returned to local setup. The iPad run also rendered phone, portrait and landscape setup at 393, 820 and 1,180 points, Settings, Retry and large text. In the paired walkthrough the iPad simulator paired, checked a live response, relaunched directly into the paired Mac, closed Remote and reconnected without a new invitation. The Mac changed the proposed plan before Start. Remote required a second review and a separate tap before the disposable transfer ran. The test reconnected, verified the result and checked History. ParaShoot was an in-memory receiver. No live erase request was sent.

The Remote wire format and versions are unchanged from 0.3.0. The live walkthrough tested matched 0.3.1 debug builds. See [previous physical checks](overnight-recovery-2026-12-13.md) for iPhone 14 and iPad Air results on earlier revisions. This pass used simulators, not physical devices. Charging alone does not establish USB networking. A cable-only connection with Developer Mode off and live ParaShoot confirmation remain field checks.

## Corrections at `004d50fe`

The signed first candidate copied and verified three files from one selected folder. Its queue header counted the transfer but used the word “files”. Its SHA-256 manifest passed all three individual comparisons, but `shasum --strict -a 256 -c` returned 1 because it counts the blank separator after the comments as malformed. Removing just that separator returned 0. The first candidate was withheld from distribution. Both new regression checks failed on its code.

The final candidate shares the singular and plural transfer count across the queue header and summary. Manifest generation omits the blank separator. Checksum values, paths, verification logic and the handling of existing files are unchanged.

| Final focused checks | Passed | Skipped | Failed |
| --- | ---: | ---: | ---: |
| Mac queue, integrity and evidence tests | 99 | 6 | 0 |
| Engine Swift Testing | 579 | 7 | 0 |
| iPad simulator queue, outcome, report, session and Remote navigation | 28 | 0 | 0 |

The debug mobile build, Mac Release build and iOS Simulator Release build passed again. The earlier full Mac, iPhone, engine XCTest and paired walkthrough results belong to the first candidate.

## Signed final candidate and distribution

- The Intel and Apple silicon app and DMG were notarized, stapled and accepted by Gatekeeper. Both tickets validated. The signed iOS archive and exported IPA passed the project checks for the bundle, device families, executable, background, Remote and privacy declarations. The unpacked app passed strict signature verification and used Apple Distribution. The signed pair also passed the declaration checks with each previous 0.3.0 artifact in turn. These mixed-version checks did not exercise a live connection.
- The signed Mac app used two disposable APFS images on one physical disk. Standard copied the three files under DCIM, totaling 5,242,894 bytes, without copying the fourth file outside it. The queue reported one selected transfer verified. It offered no eject action. The same selection verdict was present after relaunch. All source bytes remained intact. Destination bytes, JSON and CSV SHA-256 values, strict SHA-256 manifest verification and ASC MHL MD5 values matched. The JSON had `safeToErase: false` and the PDF warned against erasing the card.
- Cancellation was requested while copying 1,700 small files. All 1,700 results existed by the time cancellation settled. The journal recorded cancellation and the queue remained paused with “Keep the card” and Start disabled after relaunch. This tested late cancellation. It does not establish behavior after a physical drive pull. The source files were intact, the test queue rows were cleared, the test backup was deselected, and the images were detached. The attempts remain in History. Report, camera detection, MHL and handoff preferences were checked after restoration.
- [Mac release](https://github.com/BitmatchApp/Bitmatch/releases/tag/v0.3.1) published as Latest. The downloaded DMG matched the notarized file byte for byte. The Homebrew cask passed its online audit and contained the matching version and checksum. The live [Sparkle feed](https://bitmatchapp.github.io/appcast.xml) served build 36. Its Ed25519 signature verified against the downloaded DMG and the public key embedded in the signed application.
- The checked IPA was uploaded to TestFlight. App Store Connect reported build 36 valid with test notes and automatic notifications for the existing external group. External Beta App Review was pending at the time of the check. Build 35 remained available. No App Store submission was made.

DMG SHA-256 `e1e0d947615817d437e5004d79a5cfb5a84ffa589aec9bb9b653659345d52800`

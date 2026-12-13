# Live progress and queue layout

December 12, 2026. Local changes following `5f34182e`. These checks used synthetic transfer states, temporary files and isolated Cart Test app identifiers.

## Reproductions

The original Mac progress screen dropped the reel suffix from `Camera A.002`. At 380 points, it cut off both the total count and the copy estimate. Two destinations named Shuttle had identical labels. Both kept saying Copying while the transfer was paused.

The comparison used the same source, two backup slots, 12,345 of 28,000 files and a simulated low-battery pause. The revised screen kept the suffix, showed both counts, distinguished the backup slots in selection order and explained how to resume. Broader views retain the horizontal layout. Shorter rows wrap as needed.

A controlled clock advanced 30 seconds before the first 10 MB arrived, followed by two intervals of 10 MB in one second each. The original smoothed display read 5 MB/s. The revised display read 10 MB/s. A separate 41,000-byte-per-second sample changed from 0 MB/s to 41 KB/s. These are formatter and timing checks. They do not measure card or cable performance.

## Device checks

The first screen checks passed on the Mac and iPhone. Two iPad checks correctly found the bottom of the action bar 192 points above the bottom of the window. The screenshots showed that UIKit had centered the transfer sheet in the window. The check now requires the intended sheet in the same window, intersects its actual bounds with the viewport and measures the controls against that area. The minimum target size, overlap checks and maximum bottom gap remain in force.

The screenshots also showed a second Pause or Resume button in the scrolling row and setup text visible beneath the queue. The sheet now has an opaque background and keeps the active controls in the bottom bar. On the Mac, an expanded row keeps those controls with the progress details.

## Final checks

The isolated Mac and iOS test builds succeeded. All 147 focused cases passed with no skips.

- Mac passed 111 tests covering the presentation model, byte weighting, queue, menu bar, progress feed and rendered progress screens.
- The physical iPhone 14 and iPad Air each passed 18 tests covering the queue summary, progress at different widths and text sizes, handoff, reconnection, pinned actions and the transition to a completed transfer.
- Visual review confirmed that the mobile sheet keeps one set of active controls, the low-battery guidance is readable and the iPad action bar sits at the bottom of its sheet. Missing per-backup counts during report generation now show “Result pending.”

The device runs exercised seeded app views. They did not drain a battery, disconnect storage, measure sustained throughput or simulate an actual loss of power. The tests used the existing development signing setup. No distribution build was uploaded.

# Live progress and queue layout

December 12, 2026. Local changes following `5f34182e`. These checks used synthetic transfer states, temporary files and isolated Cart Test app identifiers.

## Reproductions

The original Mac progress screen dropped the reel suffix from `Camera A.002`. At 380 points, it cut off both the total count and the copy estimate. Two destinations named Shuttle had identical labels. Both kept saying Copying while the transfer was paused.

The comparison used the same source, two backup slots, 12,345 of 28,000 files and a simulated low-battery pause. The revised screen kept the suffix, showed both counts, distinguished the backup slots in selection order and explained how to resume. Broader views retain the horizontal layout. Shorter rows wrap as needed.

A controlled clock advanced 30 seconds before the first 10 MB arrived, followed by two intervals of 10 MB in one second each. The original smoothed display read 5 MB/s. The revised display read 10 MB/s. A separate 41,000-byte-per-second sample changed from 0 MB/s to 41 KB/s. These are formatter and timing checks. They do not measure card or cable performance.

## Device checks

The first screen checks passed on the Mac and iPhone. Two iPad checks correctly found the bottom of the action bar 192 points above the bottom of the window. The screenshots showed that UIKit had centered the transfer sheet in the window. The check now requires the intended sheet in the same window, intersects its actual bounds with the viewport and measures the controls against that area. The minimum target size, overlap checks and maximum bottom gap remain in force.

The screenshots also showed a second Pause or Resume button in the scrolling row and setup text visible beneath the queue. The sheet now has an opaque background and keeps the active controls in the bottom bar. On the Mac, an expanded row keeps those controls with the progress details.

## Progress and queue checks

The isolated Mac and iOS test builds succeeded. All 147 focused cases passed with no skips.

- Mac passed 111 tests covering the presentation model, byte weighting, queue, menu bar, progress feed and rendered progress screens.
- The physical iPhone 14 and iPad Air each passed 18 tests covering the queue summary, progress at different widths and text sizes, handoff, reconnection, pinned actions and the transition to a completed transfer.
- Visual review confirmed that the mobile sheet keeps one set of active controls, the low-battery guidance is readable and the iPad action bar sits at the bottom of its sheet. Missing per-backup counts during report generation now show “Result pending.”

The device runs exercised seeded app views. They did not drain a battery, disconnect storage, measure sustained throughput or simulate an actual loss of power. The tests used the existing development signing setup. No distribution build was uploaded.

## Card name follow-up

At 375 points, the full setup screen split `CameraCard` into “CameraC-” and “ard”. The separate setup preview had more room and missed the problem. The full-screen light and dark checks now look for the intact name. The picker gives up its decorative drive icon when the label needs the space.

An expanded run exposed another split on both mobile devices. At the largest accessibility size, the picker arrow squeezed “Location” onto two lines and the folder symbol extended beyond its control. Only the symbols have size limits. The name still uses the selected text size and as many lines as needed at accessibility sizes. The checks still require the full word, separate controls, and at least 44 by 44 points per touch target.

## Mobile setup instruction

The 760-point iPad capture showed “Choose a card to start” nearly disappearing in dark mode. Vision missed the word “a”. The mobile bar now gives disabled instructions neutral, readable text while keeping Start disabled. The full-screen checks cover the instruction in both appearances and check that setup cannot start without a card.

In the same iPad dark view, the approximate contrast of the instruction rose from 1.24:1 to 10.50:1. At 375 points, the final samples ranged from 9.21:1 to 11.29:1 across both devices and appearances. These estimates compare the most common background pixel with the bright or dark end of the text pixels in the center of the line, excluding the outermost 1%. They describe the saved images only.

Both test builds succeeded. The final focused run passed all 153 cases with zero skips, including the earlier progress coverage. The Mac passed 113. The physical iPhone 14 and iPad Air each passed 20, including the two additional setup checks. Each mobile device ran the same build concurrently with its own test fixtures. These counts replace the earlier totals.

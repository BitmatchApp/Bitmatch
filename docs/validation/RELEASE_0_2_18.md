# BitMatch 0.2.18 (build 29) release validation

Date: 2026-12-07. Host: macOS 27, Apple Silicon, local Xcode. GitHub Actions CI is disabled; everything below ran locally.

## What changed

One product change: the destination list in the expanded progress panel (`Shared/Views/Progress/ProgressScreen.swift`) is a `VStack` instead of a `LazyVStack`. GitHub issue #98.

## The freeze, reproduced

Opt-in probe `WorkflowSnapshotTests/testProbeExpandedRunningRowWhileScrolling` (`BITMATCH_ISSUE98_LAYOUT_PROBE=1`): seven queue rows, the running row expanded, a 420-point-tall window, the page scrolled and progress published on each of 120 ticks, with a watchdog that ends the process after a 20-second stall. One "run" is one window at one width.

| Build | Code | Result |
|---|---|---|
| Debug | unfixed | froze in 4 of about 13 runs (widths 940 and 952); one was left for 9 minutes at 100% CPU |
| Debug | unfixed, control after the fix | froze on run 1 |
| Debug | fixed | 40 of 40 runs completed, slowest tick 106 ms |
| Debug | fixed, 9 rows and 14 rows (queue in its own scroll view) | 20 of 20 each, slowest tick 74 ms |
| Release (testability on) | fixed | 40 of 40 runs completed, slowest tick 85 ms |
| Release (testability on) | unfixed, control | froze on run 2 (width 940) |

A sample of the frozen process showed repeated `GraphHost.flushTransactions` inside one run-loop callout with `LazyLayoutViewCache.updateItemPhases`. The reporter's spindump from 0.2.17 contains the same lazy-stack frames.

Rejected hypothesis: fixing `QueueRowContent` to one layout on the Mac (no `ViewThatFits`). The probe still froze on its first run.

## Suites (on the fix commit, before the version bump and test-only additions)

- Mac: 394 XCTest tests, 36 skipped, 0 failures; 1408 Swift Testing tests in 124 suites passed.
- iPhone/iPad simulator (iPad): XCTest 0 failures; 100 Swift Testing tests in 18 suites passed.

## iPhone and iPad

An equivalent probe on the iPad simulator (widths 393, 760 and 952) did not freeze on the unfixed code in 12 runs, and did not freeze on the fixed code in 12 runs. The freeze is not shown to affect iOS. No new TestFlight build was uploaded for this change.

## Not done

- No transfer through the signed, sandboxed app against real or disk-image volumes for this release; the probe uses synthetic progress.
- Destination rows with live read and write rates (their one-second timeline) were not in the probe.
- Nine-or-more-row queues were not run on the unfixed code, so whether that path ever froze is unknown.
- The reporter has not yet confirmed on their machine. Issue #98 stays open until they do.

# iOS Settings appearance · December 12, 2026

TestFlight 0.2.18 (31) feedback showed blank rows in light mode on an iPad mini running 27.2.1. The iPhone and iPad Settings sheet forced white text and a black background while the system still drew white form rows. The sheet now uses the system form, navigation and toolbar colors. The Mac uses a separate preferences window.

## Reproduction and checks

- On the development branch at `b7fb5a41`, the new test reproduced the blank rows at 1,158 × 756 points. Vision could read section headers but missed both toggle labels and both transfer actions in light mode. All four were readable in dark mode.
- The regression presents the real Settings sheet in a test window. It checks the rendered image for two toggle labels, both help paragraphs and the Import and Export actions in each appearance. Checking accessibility names alone would miss invisible text.

After the fix, the appearance test and all three portable settings tests passed on each iOS 27.0 simulator. I reviewed all four screenshots. The title, labels, help text and actions were visible in both appearances.

| Simulator | Test window in points | Appearance | Portable settings |
| --- | --- | --- | --- |
| iPad mini (A17 Pro) | 1,158 × 756 | Light and dark passed | 3 passed |
| iPhone 14 | 390 × 844 | Light and dark passed | 3 passed |

These were focused simulator runs. The exact iPad mini model and 27.2.1 runtime were unavailable. No physical device, Mac or engine run was part of this iOS-only change. For the next TestFlight build, open Settings in light mode on the reported model, scroll through the options, switch appearance and confirm the labels stay readable.

## Repeat locally

Set `TEST_RUNNER_BITMATCH_CAPTURE_WORKFLOW_SNAPSHOTS=1` for `xcodebuild test` with scheme `BitMatch-iPad` on each simulator. Select `BitMatch-iPadTests/WorkflowSnapshotTests/testCaptureSettingsSheetAppearance` and `BitMatch-iPadTests/PortableTransferSettingsIOSTests`. The appearance test attaches both PNGs to the test result.

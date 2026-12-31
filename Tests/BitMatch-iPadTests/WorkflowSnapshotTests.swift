import XCTest
import SwiftUI
import UIKit
import Vision
@testable import BitMatch_iPad
import BitMatchEngine
import CryptoKit

/// SwiftUI preference callbacks and the capture helper share this one bound.
/// No app state or global preference is used to locate the composer in pixels.
private final class ComposerCaptureBounds: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: CGRect?
    func update(_ frame: CGRect?) {
        lock.lock()
        defer { lock.unlock() }
        self.frame = frame
    }
    func current() -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        return frame
    }
}

/// Actual button rectangles arrive in window coordinates, including from a
/// native sheet. This latest-frame map proves geometry, not duplicate counts;
/// separate OCR assertions detect duplicate visible action labels.
private final class WorkflowActionCaptureBounds: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [WorkflowActionRole: CGRect] = [:]
    var frames: [WorkflowActionRole: CGRect] { lock.withLock { stored } }
    func update(_ role: WorkflowActionRole, _ frame: CGRect) { lock.withLock { stored[role] = frame } }
}

/// Retain the last source-control layout after the temporary window closes.
private final class SourceControlCaptureBounds: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [SetupSourceControlRole: CGRect] = [:]
    var frames: [SetupSourceControlRole: CGRect] { lock.withLock { stored } }
    func update(_ frames: [SetupSourceControlRole: CGRect]) {
        guard !frames.isEmpty else { return }
        lock.withLock { stored = frames }
    }
}

/// Opt-in production-view captures and always-on fixture routing checks.
///
/// Capture the workbench, expanded progress content and expanded History
/// outcome separately, matching the current queue-based UI. A scratch journal
/// and isolated settings keep these presentation fixtures independent of any
/// real transfer, device lifecycle action or remote service.
@MainActor
final class WorkflowSnapshotTests: XCTestCase {
    /// Presentation fixture only: retained legacy wording must not turn a
    /// known Quick attempt into verified recovery counts.
    func testCaptureQuickRecoverySummaries() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(),
            source: try LocalTransferResource(url: fixture.source),
            destinations: try [fixture.backup, fixture.secondBackup].map(LocalTransferResource.init(url:)),
            verificationMode: .quick, cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        record.state = .cancelled
        record.plannedFileCounts = [1, 1]
        record.results = [fixture.backup, fixture.secondBackup].map { backup in
            ResultRow(path: "DCIM/clip.txt", status: "✅ Match", size: 11,
                checksum: "synthetic-legacy-digest", destination: backup.lastPathComponent,
                destinationPath: backup.appendingPathComponent("DCIM/clip.txt").path, wasReused: true)
        }
        for width in [375.0, 760.0] {
            try await capture(TransferRecoveryDetails(record: record, history: [record]).padding()
                .frame(maxHeight: .infinity, alignment: .top),
                size: CGSize(width: width, height: 360), name: "ios-quick-recovery-\(Int(width))",
                expectedText: ["0 reused", "0 copied", "1 copied, unverified"])
        }
    }

    /// Run the standalone iOS pipeline without a Mac. Replace bytes on
    /// just one of the two backups while the app is away from the card.
    func testForegroundWithdrawsTheVerdictWhenOneBackupChanges() async throws {
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        let app = fixture.coordinator
        app.generateASCMHL = false
        app.reportSettings.makeReport = false
        let deadline = ContinuousClock.now + .seconds(25)
        while (!app.transferReadiness.isReady || app.isAnalysingSource), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        XCTAssertTrue(app.transferReadiness.isReady)
        await app.startOperation()
        let record = try XCTUnwrap(fixture.journal.records.first)
        XCTAssertEqual(record.state, .completed)
        XCTAssertTrue(app.hasLiveCardCheck(record.id))
        XCTAssertEqual(record.backupWrites?.map(\.bytes), [11, 11])
        XCTAssertTrue(record.backupWrites?.allSatisfy { $0.usbLinkRate == nil } == true)
        XCTAssertTrue(TransferHistoryMetrics.activeWrites(record).isEmpty)
        XCTAssertEqual(app.queuePresentation.rows.first?.safetyState, .safeToErase)
        let paths = record.results.compactMap(\.destinationPath)
        XCTAssertEqual(paths.count, 2)
        let first = URL(fileURLWithPath: try XCTUnwrap(paths.first)).resolvingSymlinksInPath()
        let last = URL(fileURLWithPath: try XCTUnwrap(paths.last)).resolvingSymlinksInPath()
        let root = fixture.root.resolvingSymlinksInPath().path + "/"
        guard last.path.hasPrefix(root), first != last else { return XCTFail("Expected two scratch copies") }
        let original = Data("seeded clip".utf8)
        XCTAssertEqual(try Data(contentsOf: first), original)
        XCTAssertEqual(try Data(contentsOf: last), original)
        try Data("edited clip".utf8).write(to: last)
        fixture.journal.applicationWillEnterForeground()
        XCTAssertFalse(app.hasLiveCardCheck(record.id))
        let settled = ContinuousClock.now + .seconds(10)
        while !fixture.journal.pendingChecks.isEmpty, ContinuousClock.now < settled {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(fixture.journal.pendingChecks.isEmpty)
        XCTAssertFalse(app.hasLiveCardCheck(record.id))
        XCTAssertEqual(app.queuePresentation.rows.first?.safetyState, .needsAttention)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: fixture.journal.records), .safeToErase)
        XCTAssertEqual(try Data(contentsOf: first), original)
        XCTAssertEqual(try Data(contentsOf: fixture.source.appendingPathComponent("DCIM/clip.txt")), original)
    }

    func testSeededProgressAndCompletionMatchCurrentRoutes() async throws {
        let running = try SnapshotFixture()
        defer { running.restoreGlobalPreferences() }
        try running.seedRunning()
        try running.assertRunningRoute()
        running.endRunning()

        let finished = try SnapshotFixture()
        defer { finished.restoreGlobalPreferences() }
        try finished.seedCompletion()
        try await finished.assertCompletionRoute()
    }

    func testCaptureLongTransferQueue() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedRunning()
        defer { fixture.endRunning() }
        let app = fixture.coordinator
        app.sourceURL = nil
        for index in 2...13 {
            let card = fixture.root.appendingPathComponent(String(format: "Roll %02d", index))
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            try Data("sample".utf8).write(to: card.appendingPathComponent("clip.mov"))
            _ = try app.enqueue(source: card, destinations: [fixture.backup, fixture.secondBackup])
        }
        await settle()
        for width: CGFloat in [375, 820] {
            try await capture(ScrollView {
                TransferQueueSection(coordinator: app, offersAddCard: true, hasPinnedTransferControls: true)
                    .padding()
            }, size: CGSize(width: width, height: 900), name: "mobile-queue-dozen-\(Int(width))",
                expectedText: ["CameraCard", "Roll 02", "Up next", "10 more queued", "Roll 13"],
                textOccurrences: ["Roll 06": 0], appearance: width == 375 ? .dark : .light)
        }
        for width: CGFloat in UIDevice.current.userInterfaceIdiom == .pad ? [375, 1_180] : [375] {
            try await capture(ContentView(coordinator: app), size: CGSize(width: width, height: 852),
                name: "mobile-queue-active-\(Int(width))", expectedText: ["CameraCard", "12 queued", "Pause", "Cancel"],
                textOccurrences: ["Cancel": 1, "Roll 13": 0])
            let bounds = WorkflowActionCaptureBounds()
            try await capture(ContentView(coordinator: app, initiallyShowingQueue: true),
                size: CGSize(width: width, height: 852), name: "mobile-queue-open-\(Int(width))",
                expectedText: ["Roll 02", "Up next", "Pause", "Cancel"],
                textOccurrences: ["Cancel": 1, "Roll 06": 0],
                actionBounds: bounds, expectedActions: [.primary, .cancel],
                actionsInSheet: true, sheetTitle: "Transfers")
        }

        // Exercise the actual durable order behind the collapsed middle.
        // The active card must keep both its position and its live progress.
        let active = try XCTUnwrap(app.queuePresentation.rows.first(where: \.isRunning))
        let waiting = app.queuePresentation.rows.filter(\.isEditable).map(\.id)
        let last = try XCTUnwrap(waiting.last)
        try app.moveQueuedTransfer(id: last, to: 0)
        let expected = [active.id, last] + Array(waiting.dropLast())
        XCTAssertEqual(app.queuePresentation.rows.map(\.id), expected)
        XCTAssertEqual(fixture.journal.loadQueueSession()?.recordIDs, expected)
        XCTAssertThrowsError(try app.reorderWaitingTransfers([last]))
        XCTAssertEqual(app.queueSessionRecordOrder, expected)
        XCTAssertEqual(app.queuePresentation.rows.first?.progressFraction, active.progressFraction)
    }

    func testCaptureQueueAdmission() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedRunning()
        defer { fixture.endRunning() }
        let app = fixture.coordinator
        let card = fixture.root.appendingPathComponent("Roll 02")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: card.appendingPathComponent("clip.mov"))
        _ = try app.enqueue(source: card, destinations: [fixture.backup, fixture.secondBackup])
        app.sourceURL = nil
        await settle()
        let id = try XCTUnwrap(app.queuePresentation.rows.first(where: \.isEditable)?.id)
        var reference: [WorkflowActionRole: CGRect]?
        for added in [false, true] {
            let state = MobileQueueState()
            let bounds = WorkflowActionCaptureBounds()
            try await capture(MobileQueuePresentation(coordinator: app, state: state, showsTransferActions: true) {
                PhoneContentView(coordinator: app, showingTransfers: .constant(false), openRemote: {})
            }.onAppear {
                if added { state.didAdmit(id, rows: app.queuePresentation.rows) }
            }, size: CGSize(width: 375, height: 852),
                name: added ? "mobile-queue-admitted" : "mobile-queue-before",
                expectedText: ["CameraCard", added ? "Roll 02 queued" : "1 queued", "Pause", "Cancel"],
                actionBounds: bounds, expectedActions: [.primary, .cancel])
            if let reference { XCTAssertEqual(bounds.frames, reference) }
            reference = bounds.frames
        }
    }

    func testCapturePhoneAndIPadWorkflowSnapshots() async throws {
        try requireCaptureConfiguration()
        let setup = try SnapshotFixture()
        defer { setup.restoreGlobalPreferences() }
        setup.seedSetup()
        await settle()
        try await capture(ContentView(coordinator: setup.coordinator), size: CGSize(width: 393, height: 852), name: "iphone-setup")
        try await capture(ContentView(coordinator: setup.coordinator), size: CGSize(width: 393, height: 1_300), name: "iphone-setup-full")
        try await capture(ContentView(coordinator: setup.coordinator), size: CGSize(width: 820, height: 1_100), name: "ipad-setup")
        for (name, width) in [("iphone", 375.0), ("ipad", 760.0)] {
            try await capture(ScrollView { MasterReportView(coordinator: setup.coordinator).padding() },
                size: CGSize(width: width, height: 700), name: "\(name)-master-report",
                expectedText: ["Daily transfer report", "Choose a backup drive", "PDF", "JSON"], appearance: .light)
        }
        setup.seedComparisonDifferences()
        await settle()
        try await capture(ContentView(coordinator: setup.coordinator), size: CGSize(width: 820, height: 1_100), name: "ipad-comparison-differences",
                    expectedText: ["Folders differ", "Content differs"], expectedFilenames: ["clip.txt"])
        try await capture(ContentView(coordinator: setup.coordinator), size: CGSize(width: 393, height: 852), name: "iphone-comparison-differences",
                    expectedText: ["Folders differ", "Content differs"], expectedFilenames: ["clip.txt"])

        // The current shell keeps Setup visible and shows the transfer in its
        // queue bar. Capture that workbench separately from
        // the production expanded progress content; do not label Setup as a
        // full-screen progress view.
        let running = try SnapshotFixture()
        defer { running.restoreGlobalPreferences() }
        try running.seedRunning()
        try running.assertRunningRoute()
        await settle()
        // The shell's small native footer varies with simulator safe areas.
        // Its route is asserted above; OCR checks the expanded content below.
        try await capture(ContentView(coordinator: running.coordinator), size: CGSize(width: 393, height: 852),
                    name: "iphone-progress-workbench")
        for (name, size) in [("iphone-progress", CGSize(width: 393, height: 852)),
                             ("narrowpad-progress", CGSize(width: 600, height: 1_000)),
                             ("ipad-progress", CGSize(width: 1_180, height: 820))] {
            try await capture(ScrollView {
                ProgressScreen(presentation: TransferProgressPresentation.make(coordinator: running.coordinator),
                    actions: ProgressActions(pause: {}, resume: {}, cancel: {}), confirmingCancel: .constant(false))
                    .padding()
            }, size: size, name: name, expectedText: ["Copying", "Current file"])
        }
        running.endRunning()

        let finished = try SnapshotFixture()
        defer { finished.restoreGlobalPreferences() }
        try finished.seedCompletion()
        try await finished.assertCompletionRoute()
        await settle()
        try await capture(ContentView(coordinator: finished.coordinator), size: CGSize(width: 393, height: 852),
                    name: "iphone-completion-workbench")
        let recordID = try XCTUnwrap(finished.coordinator.outcomeRecord?.id)
        for (name, size) in [("iphone-completion", CGSize(width: 393, height: 852)),
                             ("narrowpad-completion", CGSize(width: 500, height: 1_000)),
                             ("ipad-completion", CGSize(width: 820, height: 1_100))] {
            try await capture(TransferLibraryView(coordinator: finished.coordinator, journal: finished.journal, initialRecordID: recordID),
                        size: size, name: name, expectedText: ["Verified at transfer", "Verification"],
                        textOccurrences: ["Safe to erase": 0])
        }

        let recovery = try SnapshotFixture()
        defer { recovery.restoreGlobalPreferences() }
        try recovery.seedInterruptedTransfer()
        await settle()
        try await capture(TransferLibraryView(coordinator: recovery.coordinator, journal: recovery.journal),
                    size: CGSize(width: 393, height: 852), name: "iphone-queue-recovery", expectedText: ["CameraCard", "Interrupted", "BackupDrive"])
        try await capture(TransferLibraryView(coordinator: recovery.coordinator, journal: recovery.journal),
                    size: CGSize(width: 820, height: 1_100), name: "ipad-queue-recovery", expectedText: ["CameraCard", "Interrupted"])
    }

    func testCaptureDiagnosticsHistorySnapshots() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedInterruptedTransfer()
        await settle()
        try await capture(TransferLibraryView(coordinator: fixture.coordinator, journal: fixture.journal),
                    size: CGSize(width: 393, height: 852), name: "iphone-history-diagnostics")
        try await capture(TransferLibraryView(coordinator: fixture.coordinator, journal: fixture.journal),
                    size: CGSize(width: 820, height: 1_100), name: "ipad-history-diagnostics")
    }

    /// Issue #98 on iPhone and iPad: the running row expanded inside the
    /// queue's lazy stack, scrolled while progress publishes. Opt-in, with a
    /// watchdog because a layout pass that never returns cannot fail an assertion.
    func testProbeExpandedRunningRowWhileScrolling() async throws {
        guard ProcessInfo.processInfo.environment["BITMATCH_ISSUE98_LAYOUT_PROBE"] == "1" else {
            throw XCTSkip("Set BITMATCH_ISSUE98_LAYOUT_PROBE=1 to measure live queue layout")
        }
        let watchdog = Issue98Watchdog(limit: 20)
        watchdog.start()
        defer { watchdog.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var found: UIWindowScene?
        repeat {
            found = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            if found == nil { try await Task.sleep(for: .milliseconds(25)) }
        } while found == nil && ContinuousClock.now < deadline
        let scene = try XCTUnwrap(found, "A foreground scene is required")
        let clock = ContinuousClock()
        let repeats = ProcessInfo.processInfo.environment["BITMATCH_ISSUE98_REPEATS"].flatMap { Int($0) } ?? 4
        for round in 0..<repeats {
            for size in [CGSize(width: 393, height: 520), CGSize(width: 760, height: 420), CGSize(width: 952, height: 420)] {
                let fixture = try SnapshotFixture()
                defer { fixture.restoreGlobalPreferences() }
                for index in 1...5 {
                    let card = fixture.root.appendingPathComponent("Roll \(index) – Camera A")
                    try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
                    try Data("clip".utf8).write(to: card.appendingPathComponent("clip.mov"))
                    _ = try fixture.coordinator.enqueue(source: card, destinations: [fixture.backup, fixture.secondBackup])
                }
                try fixture.seedRunning()
                defer { fixture.endRunning() }
                let coordinator = fixture.coordinator
                let runningID = try XCTUnwrap(coordinator.queuePresentation.rows.first(where: \.isRunning)?.id)
                let host = UIHostingController(rootView: ScrollView {
                    TransferQueueSection(coordinator: coordinator, initiallyExpandedIDs: [runningID]).padding()
                })
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: size)
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                watchdog.beat("round=\(round) width=\(Int(size.width)) opening")
                try await Task.sleep(for: .milliseconds(400))
                let scroll = Self.issue98Descendants(of: host.view).compactMap { $0 as? UIScrollView }
                    .max { $0.contentSize.height < $1.contentSize.height }
                let span = max(0, (scroll?.contentSize.height ?? 0) - (scroll?.bounds.height ?? 0))
                XCTAssertGreaterThan(span, 0, "The page must scroll for this probe")
                var longest = 0.0
                for tick in 0..<120 {
                    let started = clock.now
                    watchdog.beat("round=\(round) width=\(Int(size.width)) tick=\(tick)")
                    let phase = Double(tick % 40) / 39
                    scroll?.contentOffset = CGPoint(x: 0, y: span * (tick / 40 % 2 == 0 ? phase : 1 - phase))
                    coordinator.progress = OperationProgress(
                        overallProgress: Double(tick + 1) / 130,
                        currentFile: tick.isMultiple(of: 2)
                            ? "DCIM/clip.mov"
                            : "AUX/REEL_2026_12_06_SEQUENCE_012/CLIP_042_CAMERA_A.MXF",
                        filesProcessed: tick, totalFiles: 162,
                        currentStage: .copying, speed: Double(3_900_000 + tick * 10_000),
                        elapsedTime: 100 + Double(tick), averageSpeed: 3_900_000, peakSpeed: nil,
                        bytesProcessed: Int64(tick) * 1_000_000, totalBytes: 5_700_000_000,
                        stageProgress: nil, reusedCopies: nil,
                        perDestinationTotals: [162, 162], perDestinationCompleted: [tick, max(0, tick - 3)])
                    window.layoutIfNeeded()
                    host.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                    let elapsed = started.duration(to: clock.now).components
                    longest = max(longest, Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
                }
                print("ISSUE98_SCROLL result ios round=\(round) size=\(Int(size.width))x\(Int(size.height)) span=\(Int(span)) ticks=120 max_ms=\(Int(longest))")
                XCTAssertLessThan(longest, 2_000, "A progress tick while scrolling took \(Int(longest)) ms")
            }
        }
    }

    private static func issue98Descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + issue98Descendants(of: $0) }
    }

    func testTransferErrorReturnsWhileQueueSheetAndAlertAreOpen() async throws {
        try requireCaptureConfiguration()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let oldKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            oldKey?.makeKey()
        }
        let queue = UIViewController()
        queue.modalPresentationStyle = .pageSheet
        root.present(queue, animated: false)
        await settle()
        XCTAssertTrue(root.presentedViewController === queue)
        let returned = expectation(description: "Error presentation returned without a tap")
        Task { @MainActor in
            await IOSPlatformManager.shared.presentAlert(title: "Transfer stopped", message: "Check the backup.")
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 3)
        // UIKit may attach the alert on the next run loop, after the
        // nonblocking presenter has already returned to the transfer task.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if let alert = queue.presentedViewController as? UIAlertController,
               alert.viewIfLoaded?.window != nil, !alert.isBeingPresented { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let alert = try XCTUnwrap(queue.presentedViewController as? UIAlertController)
        XCTAssertNotNil(alert.viewIfLoaded?.window)
        XCTAssertEqual(alert.title, "Transfer stopped")
        XCTAssertEqual(alert.message, "Check the backup.")
        await settle()
    }

    func testCaptureProjectDriveRequirement() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.coordinator.currentMode = .copyAndVerify
        fixture.coordinator.usesProjectWorkflow = true
        await settle()
        for size in [CGSize(width: 375, height: 1100), CGSize(width: 820, height: 1100)] {
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "project-drive-requirement-\(Int(size.width))",
                expectedText: ["Run projects on your Mac", "One-time", "Open Remote"])
        }
    }

    func testCaptureProjectWithAnOldServerUpload() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture(seed: { try SnapshotFixture.saveProjectWithPausedServerUpload(in: $0) })
        defer { fixture.restoreGlobalPreferences() }
        fixture.coordinator.usesProjectWorkflow = true
        await settle()
        // An iPhone shows the sentence above a longer page.
        try await capture(ContentView(coordinator: fixture.coordinator), size: CGSize(width: 375, height: 1400),
            name: "server-sentence-375", expectedText: ["count on them as a backup", "OK"])
        // Text recognition misreads the row's small grey line, so count its "never" with the sentence's.
        try await capture(ContentView(coordinator: fixture.coordinator), size: CGSize(width: 820, height: 1400),
            name: "project-old-server-upload", expectedText: ["Locally Safe", "count on them as a backup"],
            textOccurrences: ["never": 2, "remote backup continues": 0, "off-site backup": 0])
    }

    func testCaptureStagedSetupStorageNote() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        _ = try fixture.coordinator.enqueue(
            source: fixture.source,
            destinations: [fixture.backup, fixture.secondBackup]
        )
        fixture.coordinator.sourceURL = nil
        await settle()
        try await capture(ContentView(coordinator: fixture.coordinator),
                    size: CGSize(width: 393, height: 1_300), name: "iphone-staged-setup-full",
                    expectedText: ["Separate storage", "Start verified copy"])
        try await capture(ContentView(coordinator: fixture.coordinator),
                    size: CGSize(width: 820, height: 1_100), name: "ipad-staged-setup",
                    expectedText: ["Separate storage", "Start verified copy"])
    }

    func testCaptureFirstBackupChoices() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.coordinator.currentMode = .copyAndVerify
        fixture.coordinator.verificationMode = .standard
        XCTAssertNil(fixture.coordinator.sourceURL)
        XCTAssertTrue(fixture.coordinator.destinationURLs.isEmpty)
        await settle()
        for size in [CGSize(width: 390, height: 844), CGSize(width: 820, height: 1_100)] {
            let phoneWidth = size.width < 400
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "first-backup-\(Int(size.width))", expectedText: ["Choose a card", "Add a backup"],
                appearance: phoneWidth ? .light : .dark)
        }
    }

    func testCaptureInterruptedReceipt() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        let coordinator = fixture.coordinator
        let id = try coordinator.enqueue(source: fixture.source,
            destinations: [fixture.backup, fixture.secondBackup], verificationMode: .standard)
        try fixture.journal.markRunning(id: id)
        try fixture.journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        try fixture.journal.interrupt(id: id, summary: "Interrupted while verifying. Reconnect and retry.", results: [])
        coordinator.reviewQueuedTransfer(id)
        let width = UIDevice.current.userInterfaceIdiom == .phone ? 375.0 : 820.0
        try await capture(ScrollView {
            TransferQueueSection(coordinator: coordinator, initiallyExpandedIDs: [id]).padding()
        }, size: CGSize(width: width, height: 1150), name: "interrupted-\(Int(width))",
           expectedText: ["Keep the card", "Retry", "Copy Summary"], textOccurrences: ["Safe to erase": 0, "Mark reviewed": 0])
    }

    func testCaptureExpandedReceipt() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedCompletion()
        try await fixture.assertCompletionRoute()
        let coordinator = fixture.coordinator
        let id = try XCTUnwrap(coordinator.outcomeRecord?.id)
        let width = UIDevice.current.userInterfaceIdiom == .phone ? 375.0 : 820.0
        let content = ScrollView {
            TransferQueueSection(coordinator: coordinator, initiallyExpandedIDs: [id])
                .padding()
        }
        try await capture(content, size: CGSize(width: width, height: 850),
            name: "receipt-\(Int(width))", expectedText: ["Safe to erase", "BackupDrive", "SecondBackup", "Copy Summary", "Export Report", "Clear finished"])
        try await capture(content.environment(\.dynamicTypeSize, .accessibility2),
            size: CGSize(width: width, height: 1450), name: "receipt-large-\(Int(width))", appearance: .light)
    }

    func testCaptureVerifiedSelectedFilesWithoutMetadataWarnings() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let id = try fixture.seedSelectedFileCompletion()
        for width in [375.0, 760.0] {
            try await capture(TransferQueueSection(coordinator: fixture.coordinator, initiallyExpandedIDs: [id]).padding()
                .frame(maxHeight: .infinity, alignment: .top), size: CGSize(width: width, height: 800),
                name: "mobile-selected-files-verified-\(Int(width))", expectedText: ["Selected files verified", "Keep the card", "1 file verified on 2 destinations"],
                textOccurrences: ["needs attention": 0, "excluded": 0, "retry": 0])
        }
    }

    func testCaptureAppleDoubleControls() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        let coordinator = fixture.coordinator
        let source = try XCTUnwrap(coordinator.sourceURL)
        let media = source.appendingPathComponent("Camera clip.bin")
        try Data("media".utf8).write(to: media)
        var bytes = [UInt8](repeating: 0, count: 42)
        func put(_ value: UInt32, _ offset: Int) {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        put(0x00051607, 0); put(0x00020000, 4); bytes[25] = 1
        put(2, 26); put(38, 30); put(4, 34)
        try Data(bytes).write(to: source.appendingPathComponent("._Camera clip.bin"))
        let review = coordinator.appleDoubleSelection
        review.enabled = true
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (review.paths == nil || coordinator.sourceFolderInfo?.fileCount != 3 || coordinator.isAnalysingSource)
                && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(review.paths, ["._Camera clip.bin"])
        XCTAssertEqual(coordinator.sourceFolderInfo?.fileCount, 3)
        try await capture(ContentView(coordinator: coordinator), size: CGSize(width: 375, height: 1_100),
            name: "mobile-selected-source-count-375", expectedText: ["2 files"],
            textOccurrences: ["3 files": 0, "excluded": 0])
        try await capture(AppleDoubleSelectionView(review: review).padding(), size: CGSize(width: 320, height: 650), name: "iphone-appledouble-selection")
        try await capture(AppleDoubleSelectionView(review: review).padding(), size: CGSize(width: 500, height: 650), name: "narrowpad-appledouble-selection")
        try await capture(AppleDoubleSelectionView(review: review).padding(), size: CGSize(width: 820, height: 650), name: "ipad-appledouble-selection")
    }

    func testCaptureActiveWriteHistory() async throws {
        try requireCaptureConfiguration()
        let f = try SnapshotFixture()
        defer { f.restoreGlobalPreferences() }
        let destinations = [f.backup, f.secondBackup]
        let bytes: Int64 = 2_100_000_000
        let id = try f.journal.enqueue(sourceURL: f.source, destinationURLs: destinations,
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false),
            generateASCMHL: false)
        try f.journal.markRunning(id: id)
        try f.journal.recordPlan(id: id, fileCounts: [1, 1])
        let results = destinations.map { url in
            ResultRow(path: f.source.appendingPathComponent("A004_C01.mov").path,
                status: ResultOutcome.verified.statusText, size: bytes, checksum: "synthetic",
                destination: url.lastPathComponent, destinationPath: url.appendingPathComponent("A004_C01.mov").path)
        }
        try f.journal.finish(id: id, results: results, summary: "Fixture", hadIssues: false,
            performanceTelemetry: .init(copyDurationSeconds: 72, verifyDurationSeconds: 39, copyBytes: bytes * 2),
            backupWrites: [.init(bytes: bytes, seconds: 3), .init(bytes: bytes, seconds: 60)])
        let record = try XCTUnwrap(f.journal.storedRecord(id: id))
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let device = phone ? "iphone" : "ipad"
        let view = TransferMeasurementsView(record: record).padding()
            .frame(maxHeight: .infinity, alignment: .top)
        try await capture(view, size: CGSize(width: phone ? 320 : 520, height: phone ? 900 : 700),
            name: "\(device)-drive-record", expectedText: ["Active write speed", "700", "35", "Backup 1", "Backup 2"],
            appearance: phone ? .light : .dark)
    }

    func testCaptureExpandedHistoryMetrics() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedInterruptedTransfer()
        let record = try XCTUnwrap(fixture.journal.records.first)
        for width in [320.0, 500.0, 820.0] {
            await settle()
            try await capture(TransferLibraryView(coordinator: fixture.coordinator, journal: fixture.journal,
                                            initialRecordID: record.id),
                        size: CGSize(width: width, height: 1400), name: "history-metrics-\(Int(width))")
        }
    }

    /// A Form with isolated rows misses styling inherited from the sheet.
    /// Check the rendered text because invisible labels still have accessibility names.
    func testCaptureSettingsSheetAppearance() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let size = phone ? CGSize(width: 390, height: 844) : CGSize(width: 1158, height: 756)
        let device = phone ? "iphone" : "ipad-mini"
        let pages: [(name: String, path: [SettingsPane], expected: [String])] = [
            ("list", [], ["General", "Transfers", "Cards", "Reports", "BitMatch guide"]),
            ("general", [.general], ["Notify me when", "Keep screen awake"]),
            ("transfers", [.transfers], ["Verification", "spot checks", "Technical details"]),
            ("cards", [.cards], ["Label first", "Label last", "A folder for each label", "Join with"]),
            ("reports", [.reports], ["Create PDF", "clip pictures", "Operator", "Client"])
        ]
        for page in pages {
            for appearance in [UIUserInterfaceStyle.light, .dark] {
                let style = appearance == .light ? "light" : "dark"
                let sheet = Color(uiColor: .systemBackground).sheet(isPresented: .constant(true)) {
                    SettingsSheetView(coordinator: fixture.coordinator, path: page.path)
                }
                try await capture(sheet, size: size, name: "\(device)-settings-\(page.name)-\(style)",
                                  expectedText: page.expected, appearance: appearance)
            }
            let largeType = Color(uiColor: .systemBackground).sheet(isPresented: .constant(true)) {
                SettingsSheetView(coordinator: fixture.coordinator, path: page.path).dynamicTypeSize(.accessibility2)
            }
            try await capture(largeType, size: size, name: "\(device)-settings-\(page.name)-large-type",
                              expectedText: [page.path.first?.title ?? "General"], appearance: .light)
        }
    }

    func testCaptureReconnectRetry() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedInterruptedTransfer()
        let record = try XCTUnwrap(fixture.journal.records.first { $0.state == .interrupted })
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let device = phone ? "iphone" : "ipad"
        let reconnect = ReauthorizeLocationsView(coordinator: fixture.coordinator, journal: fixture.journal,
                                                 recordID: record.id, onRetryAdmitted: {})
        for appearance in [UIUserInterfaceStyle.light, .dark] {
            let style = appearance == .light ? "light" : "dark"
            try await capture(reconnect, size: phone ? CGSize(width: 390, height: 844) : CGSize(width: 560, height: 680),
                              name: "\(device)-reconnect-\(style)",
                              expectedText: ["Source"], centeredLabels: ["Retry transfer", "Check again"],
                              appearance: appearance)
        }
        try await capture(reconnect.dynamicTypeSize(.accessibility2),
                          size: phone ? CGSize(width: 390, height: 844) : CGSize(width: 560, height: 680),
                          name: "\(device)-reconnect-large-type",
                          centeredLabels: ["Retry transfer", "Check again"], appearance: .light)
        XCTAssertEqual(fixture.journal.records.count, 1)
        XCTAssertEqual(fixture.journal.records.first?.state, .interrupted)
    }

    func testCaptureAppleDoubleSettings() async throws {
        try requireCaptureConfiguration()
        let suite = "AppleDoubleCapture-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = AppleDoubleReviewModel(defaults: defaults)
        XCTAssertTrue(review.enabled)
        for width in [320.0, 500.0, 820.0] {
            try await capture(Form { Section(SettingsText.hiddenFiles) { AppleDoubleSelectionView(review: review) } },
                        size: CGSize(width: width, height: 300), name: "mobile-appledouble-settings-\(Int(width))")
        }
    }

    func testCaptureHistoryRepairAndArchive() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture(damagedResults: true)
        defer { fixture.restoreGlobalPreferences() }
        let plan = try XCTUnwrap(fixture.journal.repairPlan)
        let original = try Data(contentsOf: fixture.journal.fileURL)
        let screen = TransferLibraryView(coordinator: fixture.coordinator, journal: fixture.journal)
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let device = phone ? "iphone" : "ipad"
        let size = phone ? CGSize(width: 375, height: 812) : CGSize(width: 500, height: 680)
        try await capture(screen.dynamicTypeSize(.accessibility1), size: size,
                          name: "\(device)-history-repair", expectedText: ["Review recovery", "Keep the cards"],
                          appearance: .light)
        XCTAssertEqual(try Data(contentsOf: fixture.journal.fileURL), original)
        await fixture.journal.repairUnreadableResults(plan)
        XCTAssertFalse(fixture.journal.historyAvailable)
        XCTAssertNil(fixture.journal.repairPlan)
        try await capture(screen, size: size, name: "\(device)-history-archived",
                          expectedText: ["Original History archived", "reopen"], appearance: .dark)
        let rows = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: fixture.journal.fileURL))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.state, .interrupted)
        XCTAssertTrue(rows.first?.results.isEmpty == true)
    }

    func testCaptureUnreadableSavedEvidence() async throws {
        try requireCaptureConfiguration()
        let url = URL(fileURLWithPath: "/fixture/Shuttle")
        let left = CompareFolderSlot.make(url: url, infoURL: url, fileCount: 3, totalSize: 1024, isFetching: false)
        let right = CompareFolderSlot.make(url: nil, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: false)
        let presentation = ComparePresentation.make(left: left, right: right,
            savedAvailability: .unreadable(message: SavedChecksumCheck.CheckError.unsupportedEvidence.localizedDescription),
            mode: .standard, isRunning: false, progress: nil, stats: nil, end: nil)
        for width in [320.0, 500.0, 820.0] {
            try await capture(CompareScreen(presentation: presentation, checkAgainst: .constant(.anotherFolder),
                verificationMode: .constant(.standard), advancedExpanded: .constant(false),
                actions: CompareActions(pickLeft: {}, pickRight: {}, clearLeft: {}, clearRight: {}, compare: {}, cancel: {})).padding(),
                size: CGSize(width: width, height: 1000), name: "mobile-unreadable-evidence-\(Int(width))")
        }
    }

    /// Seeded actual Check screen, not a transfer or an interactive picker test.
    func testCaptureClassicMHLCheck() async throws {
        try requireCaptureConfiguration()
        let root = URL(fileURLWithPath: "/fixture/Shuttle")
        let left = CompareFolderSlot.make(url: root, infoURL: root, fileCount: 3,
            totalSize: 1024, isFetching: false)
        let right = CompareFolderSlot.make(url: nil, infoURL: nil, fileCount: nil,
            totalSize: nil, isFetching: false)
        let record = SavedChecksumCheck.Record(url: root.appendingPathComponent("classic-md5-sha1.mhl"),
            date: .distantPast, kind: .classicMHL)
        for differences in [false, true] {
            let result = SavedChecksumCheck.Result(root: root,
                matchingPaths: differences ? ["clip-1.mov"] : ["clip-1.mov", "clip-2.mov", "sidecar.xml"],
                changedPaths: differences ? ["clip-2.mov"] : [],
                missingPaths: differences ? ["sidecar.xml"] : [],
                newPaths: ["added.txt"], records: [record])
            let presentation = ComparePresentation.make(left: left, right: right,
                choice: .savedChecksums, savedAvailability: .found(fileCount: 3),
                mode: .standard, isRunning: false, progress: nil, stats: nil,
                savedResult: result, end: .completed)
            // Check exact copy in the model. In the image, verify the same
            // counts, affected filenames and scope without relying on Vision
            // to distinguish a small lowercase f from t in "file".
            let detail = try XCTUnwrap(presentation.verdict?.detail)
            XCTAssertEqual(detail.components(separatedBy: "1 file changed").count - 1, differences ? 1 : 0)
            // Plant: omit the classic-MHL scope from makeSaved; OCR must fail.
            for width in [375.0, 760.0] {
                try await capture(CompareScreen(presentation: presentation, checkAgainst: .constant(.savedChecksums),
                    verificationMode: .constant(.standard), advancedExpanded: .constant(false),
                    actions: CompareActions(pickLeft: {}, pickRight: {}, clearLeft: {}, clearRight: {}, compare: {}, cancel: {})).padding(),
                    size: CGSize(width: width, height: 1150),
                    name: "mobile-classic-mhl-\(differences ? "differences" : "intact")-\(Int(width))",
                    expectedText: [differences ? "found differences" : "matches recorded checksums",
                        "classic MHL", "authenticity were not verified", "Records used", "Check again"],
                    expectedFilenames: differences ? ["added.txt", "sidecar.xml", "clip-2.mov"] : ["added.txt"],
                    textOccurrences: ["classic-md5-sha1.mhl": 0, "hash mismatch": 0,
                        "changed, 1 missing": differences ? 1 : 0, "1 new file": 1])
            }
        }
    }

    /// A single file count can be wider than a quarter of the phone. Test
    /// the expanded progress content independently of the scrolling shell.
    func testCaptureImportedBackupLibrary() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let size = phone ? CGSize(width: 390, height: 844) : CGSize(width: 540, height: 600)
        let name = phone ? "iphone-import" : "ipad-import"
        let history = TransferLibraryView(coordinator: fixture.coordinator, journal: fixture.journal)
        try await capture(NavigationStack { history }, size: size, name: name + "-entry",
                          expectedText: ["History from a backup", "Export diagnostics"], appearance: .light)
        try fixture.seedCompletion()
        var saved = try XCTUnwrap(fixture.journal.records.first)
        saved.results = saved.results.map { row in
            ResultRow(path: fixture.source.appendingPathComponent(row.path).path,
                      status: row.status, size: row.size, checksum: row.checksum,
                      destination: row.destination, destinationPath: row.destinationPath)
        }
        try PortableBackup.publish(record: saved, index: 0)
        let imported = try ImportedBackup.scan(fixture.backup, journal: fixture.journal.fileURL)
        XCTAssertEqual(imported.added, 1)
        let library = try ImportedBackup.load(journal: fixture.journal.fileURL)
        try XCTUnwrap(library.items.first).plan().check()
        let view = ImportedBackupView(coordinator: fixture.coordinator, journal: fixture.journal.fileURL)
        try await capture(view, size: size, name: name, expectedText: ["Choose backup folder", "Check recorded files"], appearance: .light)
    }

    func testCaptureCartAndBackupTools() async throws {
        try requireCaptureConfiguration()
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let size = phone ? CGSize(width: 390, height: 844) : CGSize(width: 1158, height: 756)
        let prefix = phone ? "iphone" : "ipad"
        let id = UUID()
        var snapshot = RemoteSnapshot(
            host: HostID(), hostName: "Cart Mac", session: SessionID(), takenAt: .now,
            revisions: ResourceRevisions(selection: 1, queue: 1, operation: 1, settings: 1, state: 1),
            mode: AppMode.copyAndVerify.rawValue, verificationMode: .standard,
            cards: [], backups: [], selectedCardID: nil, selectedBackupIDs: [],
            readinessWording: "", readinessStatus: "ready",
            queue: [RemoteQueueRow(recordID: id, title: "A014 · Camera A", stateLabel: "Copying", summary: "", stateRaw: "running")],
            outcome: nil, safetyClaim: nil, appleDoubleReview: nil,
            settings: RemoteSettings(generateASCMHL: true, copyWorkers: 0, verifyWorkers: 0,
                                     verifyWhileCopying: true, queueNewCardsAutomatically: false,
                                     autoEjectWhenSafe: false, reportSettingsJSON: Data("{}".utf8)))
        snapshot.operationID = id
        var sample = RemoteProgressSample(operationID: id, hostTime: .now, progress: OperationProgress(
            overallProgress: 0.64, currentFile: nil, filesProcessed: 128, totalFiles: 200, currentStage: .copying, speed: nil))
        sample.display = RemoteProgressDisplay(title: "Copying", fraction: 0.64, speed: "283 MB/s", timeRemaining: "6 min",
            issue: nil, destinations: ["DIT SSD · Copying · 72 of 100", "Shuttle · Copying · 56 of 100"])
        // An empty pair store keeps this first-run check off the network.
        let unpaired = MobileRemoteSession(loadPairs: { [] })
        try await capture(MobileRemoteView(session: unpaired),
            size: CGSize(width: 390, height: 844), name: "remote-pairing",
            expectedText: ["Settings → Connections", "Let paired devices", "Approve this device", "Device name"])
        // A live operator should be able to identify and pause the current
        // card without scrolling through setup for the next one. No sender.
        let remote = RemoteCoordinatorView()
        remote.receive(.snapshot(snapshot), at: .now)
        remote.receive(.progress(sample), at: .now)
        try await capture(NavigationStack {
            RemoteTransferControls(remote: remote, networkPath: MobileRemotePath(interfaces: "wifi"),
                                   message: "", forget: {})
                .navigationTitle("BitMatch Remote").navigationBarTitleDisplayMode(.inline)
        }, size: size, name: "\(prefix)-remote-live",
            expectedText: ["Cart Mac", "Camera A", "Copying", "64%", "6 min", "Pause", "Shuttle"])
        let panel = RemoteCartPanel(display: .init(snapshot: snapshot, sample: sample))
        try await capture(NavigationStack { panel.navigationTitle("Cart display").navigationBarTitleDisplayMode(.inline) },
                          size: size, name: "\(prefix)-cart", expectedText: ["Copying", "Shuttle", "Camera A"])
        if !phone {
            try await capture(NavigationStack { panel.navigationTitle("Cart display").navigationBarTitleDisplayMode(.inline) },
                              size: CGSize(width: 820, height: 1180), name: "ipad-portrait-cart",
                              expectedText: ["Camera A", "Shuttle", "72 of 100", "left to copy"], appearance: .light)
            try await capture(NavigationStack { panel.navigationTitle("Cart display").navigationBarTitleDisplayMode(.inline) },
                              size: CGSize(width: 390, height: 844), name: "ipad-compact-cart",
                              expectedText: ["Copying", "Shuttle", "left to copy"], appearance: .light)
            try await capture(RemoteCartPanel(display: nil), size: size, name: "ipad-cart-offline",
                              expectedText: ["Waiting for the Mac"])
        }
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedCompletion()
        let record = try XCTUnwrap(fixture.journal.records.first)
        try await capture(BackupHistoryView(coordinator: fixture.coordinator, tool: .init(record: record, sound: false),
                                             journal: fixture.journal.fileURL),
                          size: phone ? size : CGSize(width: 560, height: 620), name: "\(prefix)-backup",
                          expectedText: ["Check recorded files"], appearance: .light)
    }

    /// The Mac's drives and folders on both widths, with the replies a Mac
    /// sends. The button to use a folder must stay on screen.
    func testCaptureRemoteFolderBrowser() async throws {
        try requireCaptureConfiguration()
        let card = RemoteFolderEntry(id: "card", name: "A014_CAMERA_A", kind: .drive, freeBytes: 12_000_000_000,
                                     totalBytes: 512_000_000_000, isCard: true)
        let ssd = RemoteFolderEntry(id: "ssd", name: "Shuttle SSD", kind: .drive, freeBytes: 1_400_000_000_000,
                                    totalBytes: 4_000_000_000_000)
        let shared = RemoteFolderEntry(id: "shared", name: "Offloads", kind: .shared)
        let project = RemoteFolderEntry(id: "project", name: "Harbor Lights Season Two Episode Four", kind: .folder)
        let days = (1...30).map { RemoteFolderEntry(id: "day\($0)", name: "Day \($0)", kind: .folder) }
        func page(_ entries: [RemoteFolderEntry], files: Int? = nil, whole: Bool = false, denied: Bool = false) -> RemoteFolderPage {
            RemoteFolderPage(entries: entries, nextCursor: nil, fileCount: files, isWholeDrive: whole, needsDriveAccess: denied)
        }
        let pages: [String?: RemoteFolderPage] = [
            nil: page([card, ssd, shared]), "card": page([], files: 2, whole: true),
            "ssd": page([project], whole: true), "project": page(days, files: 1)]
        for (device, size) in [("iphone", CGSize(width: 390, height: 844)), ("ipad", CGSize(width: 820, height: 1_180))] {
            let (remote, mac) = browsingRemote(pages)
            defer { withExtendedLifetime(mac) {} }
            try await capture(NavigationStack {
                RemoteTransferControls(remote: remote, networkPath: MobileRemotePath(interfaces: "wifi"), message: "", forget: {})
                    .navigationTitle("BitMatch Remote").navigationBarTitleDisplayMode(.inline)
            }, size: size, name: "\(device)-remote-choose", expectedText: ["Choose source", "Add backup"], appearance: .light)
            try await capture(RemoteFolderBrowserView(remote: remote, use: .source), size: size,
                name: "\(device)-remote-drives",
                expectedText: ["Choose Source", "Connected Drives", "Shared Folders", "Shuttle SSD", "Offloads", "Cancel"])
            try await capture(RemoteFolderBrowserView(remote: remote, use: .source, path: [card]), size: size,
                name: "\(device)-remote-card", expectedText: ["No folders inside", "Use Whole Drive"], appearance: .light)
            try await capture(RemoteFolderBrowserView(remote: remote, use: .backup, path: [ssd, project]), size: size,
                name: "\(device)-remote-folder", expectedText: ["Day 1", "Use This Folder"])
            let (locked, lockedMac) = browsingRemote([nil: page([], denied: true)])
            defer { withExtendedLifetime(lockedMac) {} }
            try await capture(RemoteFolderBrowserView(remote: locked, use: .backup), size: size,
                name: "\(device)-remote-no-access", expectedText: ["Add Backup", "Allow drive access"], appearance: .light)
            // The copy just ended, which cleared the source on the Mac.
            let (finished, finishedMac) = browsingRemote([:], finishedCard: true)
            defer { withExtendedLifetime(finishedMac) {} }
            try await capture(NavigationStack {
                RemoteTransferControls(remote: finished, networkPath: MobileRemotePath(interfaces: "wifi"), message: "", forget: {})
                    .navigationTitle("BitMatch Remote").navigationBarTitleDisplayMode(.inline)
            }, size: size, name: "\(device)-remote-finished",
                expectedText: ["Last finished transfer", "Safe to erase", "Eject A014"],
                // Under the finished transfer and beside its card.
                textOccurrences: ["Safe to erase": 2], appearance: .light)
        }
    }

    private func browsingRemote(_ pages: [String?: RemoteFolderPage], finishedCard: Bool = false) -> (RemoteCoordinatorView, FolderReplies) {
        let revisions = ResourceRevisions(selection: 1, queue: 1, operation: 1, settings: 1, state: 1)
        var snapshot = RemoteSnapshot(
            host: HostID(), hostName: "Cart Mac", session: SessionID(), takenAt: .now, revisions: revisions,
            mode: AppMode.copyAndVerify.rawValue, verificationMode: .standard,
            cards: [], backups: [], selectedCardID: nil, selectedBackupIDs: [],
            readinessWording: "Choose a source and a backup folder.", readinessStatus: "blocked", queue: [], outcome: nil, safetyClaim: nil, appleDoubleReview: nil,
            settings: RemoteSettings(generateASCMHL: true, copyWorkers: 0, verifyWorkers: 0,
                                     verifyWhileCopying: true, queueNewCardsAutomatically: false,
                                     autoEjectWhenSafe: false, reportSettingsJSON: Data("{}".utf8)))
        snapshot.controls = RemoteTransferControlsState(paused: false, runningQueue: false, pausedCard: nil,
                                                        message: nil, selectedSourceName: nil)
        snapshot.controls?.canBrowseFolders = true
        if finishedCard {
            let media = MediaIncarnation(volumeIdentity: "A014", mountGeneration: 1), record = UUID()
            snapshot.cards = [RemoteCardSummary(id: "card", name: "A014_CAMERA_A", capacityBytes: 512_000_000_000,
                                                detectedCamera: nil, hasAccess: true, media: media)]
            snapshot.backups = [RemoteBackupSummary(id: "backup", name: "Backups · SHUTTLE", freeBytes: nil, policyVerdict: "ok")]
            snapshot.selectedBackupIDs = ["backup"]
            snapshot.outcome = RemoteOutcome(recordID: record, title: "A014_CAMERA_A", message: "Verified at transfer", isSuccess: true)
            snapshot.safetyClaim = RemoteSafetyClaim(recordID: record, media: media, isSafeToErase: true,
                                                     wording: "Safe to erase", revision: 1)
        }
        let remote = RemoteCoordinatorView()
        let mac = FolderReplies(remote: remote, pages: pages, revisions: revisions)
        remote.useSender(mac)
        remote.receive(.snapshot(snapshot), at: .now)
        return (remote, mac)
    }

    func testCaptureReadableTransferProgress() async throws {
        try requireCaptureConfiguration()
        let update = OperationProgress(overallProgress: 0.42, currentFile: "DCIM/A001_C025_1212B5.mov",
            filesProcessed: 12_345, totalFiles: 28_000, currentStage: .copying,
            speed: nil, elapsedTime: 540, averageSpeed: nil, peakSpeed: nil,
            bytesProcessed: nil, totalBytes: nil, perDestinationTotals: [14_000, 14_000],
            perDestinationCompleted: [6_200, 6_145])
        let destinations = ["North", "South"].map { URL(fileURLWithPath: "/fixture/\($0)/Backup") }
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let device = phone ? "iphone" : "ipad"
        for (variant, width, large, paused) in [
            ("copy", phone ? 375.0 : 760.0, false, false),
            ("waiting", phone ? 375.0 : 500.0, false, false),
            ("large", phone ? 375.0 : 500.0, true, false),
            ("paused", phone ? 320.0 : 390.0, false, true)
        ] {
            let state: OperationState = paused ? .paused(PauseInfo(pausedAt: Date(), currentFile: nil,
                filesProcessed: 12_345, totalFiles: 28_000, bytesProcessed: 0, reason: .lowBattery)) : .inProgress
            let presentation = TransferProgressPresentation.make(state: state, isRunning: true, progress: update,
                waitingForProgress: variant == "waiting", sourceName: "Camera A.002",
                destinations: destinations, destinationNames: ["Shuttle", "Shuttle"],
                speed: "128 MB/s", timeRemaining: "12 min 34 sec", elapsed: "9 min", issueCount: 0,
                device: .iOS(keepsScreenAwake: true, backgroundSecondsLeft: nil))
            let screen = ProgressScreen(presentation: presentation,
                actions: ProgressActions(pause: {}, resume: {}, cancel: {}), confirmingCancel: .constant(false))
                .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .dynamicTypeSize(large ? .accessibility1 : .large)
            let metrics = variant == "waiting" ? ["No progress", "30 seconds"] : ["128 MB/s", "12 min 34 sec"]
            let expected = ["Backup 1", "Backup 2", "Current file", "Camera A.002", update.totalFiles.formatted()]
                + (paused ? ["Connect power", "then resume"] : metrics)
            try await capture(screen, size: CGSize(width: width, height: large ? 1_440 : 860),
                name: "\(device)-progress-\(variant)", expectedText: expected,
                textOccurrences: (paused || variant == "waiting") ? ["Time left": 0, "128 MB/s": 0] : [:],
                appearance: large ? .dark : .light)
        }
    }

    /// Actual shared progress content. The ASC MHL stage status must not be
    /// repeated as a pretend current filename beneath the explanation.
    /// Plant: remove phaseDetail's Text from ProgressScreen; OCR must fail.
    func testCaptureMHLProgressExplanation() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedHandoff()
        await settle()
        for width in [375.0, 760.0] {
            let bounds = WorkflowActionCaptureBounds()
            // A seeded expanded disclosure is UI state, not an engine run or
            // a claim that this test tapped the row or dragged the native sheet.
            let rowID = try XCTUnwrap(fixture.coordinator.queuePresentation.rows.first?.id)
            try await capture(ContentView(coordinator: fixture.coordinator, initiallyShowingQueue: true,
                initiallyExpandedQueueRows: [rowID]),
                size: CGSize(width: width, height: 1_000), name: "mobile-mhl-progress-\(Int(width))",
                expectedText: ["Creating ASC MHL for CameraCard", "Cancel", "Checking destination media", "saving handoff records",
                    "Keep source media intact"],
                textOccurrences: ["Current file": 0, "Resume": 0, "Keep BitMatch open": 1],
                actionBounds: bounds, expectedActions: [.cancel], actionsInSheet: true)
        }
    }

    func testCaptureMobileNavigation() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        let app = fixture.coordinator
        // Vision reads a small "fy" as "ty" on some displays.
        // Check the actual title verbatim, then locate its unique prefix in pixels.
        XCTAssertEqual(AppMode.copyAndVerify.shortTitle, "Copy & Verify")
        let copyTitle = "Copy & Veri"
        let tasks = [copyTitle, "Check", "Master Report", "Remote"]
        if UIDevice.current.userInterfaceIdiom == .pad {
            for width: CGFloat in [600, 760, 1_180] {
                try await capture(ContentView(coordinator: app).environment(\.horizontalSizeClass, .regular),
                    size: CGSize(width: width, height: width > 1_000 ? 820 : 1_000),
                    name: "mobile-navigation-\(Int(width))", expectedText: tasks,
                    textOccurrences: ["Remote": 1, "Master Report": 1],
                    appearance: width == 760 ? .light : .dark)
            }
            try await capture(ContentView(coordinator: app).environment(\.horizontalSizeClass, .regular)
                .dynamicTypeSize(.accessibility2), size: CGSize(width: 760, height: 1_000),
                name: "mobile-navigation-type", expectedText: [copyTitle], textOccurrences: ["Remote": 0])
            try await capture(ContentView(coordinator: app).environment(\.horizontalSizeClass, .compact),
                size: CGSize(width: 390, height: 844), name: "mobile-navigation-split",
                expectedText: [copyTitle], textOccurrences: ["Remote": 0])
        } else {
            try await capture(ContentView(coordinator: app), size: CGSize(width: 375, height: 852),
                name: "mobile-navigation-phone", expectedText: [copyTitle, "CameraCard"],
                textOccurrences: [copyTitle: 1, "Remote": 0], appearance: .light)
            try await capture(ContentView(coordinator: app).dynamicTypeSize(.accessibility2),
                size: CGSize(width: 375, height: 852), name: "mobile-navigation-phone-type",
                expectedText: [copyTitle], textOccurrences: [copyTitle: 1, "Remote": 0])
            try await capture(ContentView(coordinator: app), size: CGSize(width: 320, height: 640),
                name: "mobile-navigation-narrow", expectedText: [copyTitle],
                textOccurrences: [copyTitle: 1, "Remote": 0])
        }

        // Exercise the real coordinator and views even when the physical
        // UI runner is unavailable. The XCUITest separately verifies taps.
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let size = isPad ? CGSize(width: 760, height: 1_000) : CGSize(width: 375, height: 852)
        app.switchMode(to: .compareFolders)
        try await capture(ContentView(coordinator: app), size: size,
            name: "mobile-navigation-check", expectedText: ["Check does not change your files"])
        app.switchMode(to: .masterReport)
        try await capture(ContentView(coordinator: app), size: size,
            name: "mobile-navigation-report", expectedText: ["Master Report", "Daily transfer report"],
            textOccurrences: ["Master Report": 1])
        app.switchMode(to: .copyAndVerify)
        XCTAssertEqual(app.sourceURL, fixture.source)
        XCTAssertEqual(app.destinationURLs, [fixture.backup, fixture.secondBackup])

        try fixture.seedRunning()
        defer { fixture.endRunning() }
        XCTAssertTrue(app.isModeSwitchLocked)
        app.switchMode(to: .masterReport)
        XCTAssertEqual(app.currentMode, .copyAndVerify)
        try await capture(ContentView(coordinator: app), size: size,
            name: "mobile-navigation-locked", expectedText: [copyTitle, "Pause", "Cancel"],
            textOccurrences: ["Remote": isPad ? 1 : 0, "Cancel": 1])
    }

    /// Whole production shell, including navigation, scrolling, queue chrome,
    /// safe-area inset and actual button geometry. No transfer engine runs.
    /// Plant: move mobile controls back into the scrolling setup/progress view;
    /// viewport/action-geometry or duplicate-action assertions must fail.
    func testCaptureViewportTransferActions() async throws {
        try requireCaptureConfiguration()
        var sizes = [CGSize(width: 375, height: 852), CGSize(width: 760, height: 1_000)]
        if UIDevice.current.userInterfaceIdiom == .pad {
            sizes.append(CGSize(width: 1_180, height: 1_000))
        }
        for size in sizes {
            let fixture = try SnapshotFixture()
            defer { fixture.restoreGlobalPreferences() }
            fixture.seedSetup()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !SetupPresentation.make(coordinator: fixture.coordinator).start.canStart,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(SetupPresentation.make(coordinator: fixture.coordinator).start.canStart)
            let ready = WorkflowActionCaptureBounds()
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "mobile-whole-ready-\(Int(size.width))", expectedText: ["CameraCard", "Start verified copy"],
                textOccurrences: ["Start verified copy": 1], actionBounds: ready, expectedActions: [.primary])

            if size.width == 375 {
                let light = WorkflowActionCaptureBounds()
                try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                    name: "mobile-whole-ready-light", expectedText: ["CameraCard", "Start verified copy"],
                    textOccurrences: ["Start verified copy": 1], actionBounds: light,
                    expectedActions: [.primary], appearance: .light)
            }

            fixture.coordinator.sourceURL = nil
            let blocked = WorkflowActionCaptureBounds()
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "mobile-whole-blocked-\(Int(size.width))", expectedText: ["Choose a card to start"],
                actionBounds: blocked, expectedActions: [.primary])
            XCTAssertFalse(SetupPresentation.make(coordinator: fixture.coordinator).start.canStart)
            if size.width == 375 {
                let light = WorkflowActionCaptureBounds()
                try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                    name: "mobile-whole-blocked-light", expectedText: ["Choose a card to start"],
                    actionBounds: light, expectedActions: [.primary], appearance: .light)
            }

            try fixture.seedRunning()
            let running = WorkflowActionCaptureBounds()
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "mobile-whole-copying-\(Int(size.width))", expectedText: ["Pause", "Cancel"],
                textOccurrences: ["Cancel": 1], actionBounds: running, expectedActions: [.primary, .cancel])

            if size.width == 375 {
                let light = WorkflowActionCaptureBounds()
                try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                    name: "mobile-whole-copying-light", expectedText: ["Pause", "Cancel"],
                    textOccurrences: ["Cancel": 1], actionBounds: light,
                    expectedActions: [.primary, .cancel], appearance: .light)
                let sheet = WorkflowActionCaptureBounds()
                try await capture(ContentView(coordinator: fixture.coordinator, initiallyShowingQueue: true), size: size,
                    name: "mobile-whole-queue-sheet", expectedText: ["Pause", "Cancel"],
                    textOccurrences: ["Cancel": 1], actionBounds: sheet, expectedActions: [.primary, .cancel],
                    actionsInSheet: true, sheetTitle: "Transfers")
            }
            if size.width > 1_000 {
                let modal = WorkflowActionCaptureBounds()
                try await capture(ContentView(coordinator: fixture.coordinator, initiallyShowingQueue: true), size: size,
                    name: "mobile-whole-regular-with-queue-sheet", expectedText: ["Pause", "Cancel"],
                    textOccurrences: ["Cancel": 1], actionBounds: modal, expectedActions: [.primary, .cancel],
                    actionsInSheet: true, sheetTitle: "Transfers")
            }

            fixture.coordinator.operationState = .paused(PauseInfo(pausedAt: Date(), currentFile: "DCIM/clip.txt",
                filesProcessed: 0, totalFiles: 2, bytesProcessed: 9, reason: .userRequested))
            let paused = WorkflowActionCaptureBounds()
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "mobile-whole-paused-\(Int(size.width))", expectedText: ["Resume", "Cancel"],
                textOccurrences: ["Cancel": 1], actionBounds: paused, expectedActions: [.primary, .cancel])

            if size.width == 375 {
                fixture.coordinator.operationState = .paused(PauseInfo(pausedAt: Date(), currentFile: "DCIM/clip.txt",
                    filesProcessed: 0, totalFiles: 2, bytesProcessed: 9, reason: .lowBattery))
                let battery = WorkflowActionCaptureBounds()
                try await capture(ContentView(coordinator: fixture.coordinator, initiallyShowingQueue: true),
                    size: size, name: "mobile-queue-low-battery",
                    expectedText: ["Paused", "Connect power", "Resume", "Cancel"],
                    textOccurrences: ["Copying to": 0, "Cancel": 1],
                    actionBounds: battery, expectedActions: [.primary, .cancel], actionsInSheet: true,
                    appearance: .light)
            }

            let history = WorkflowActionCaptureBounds()
            try await capture(ContentView(coordinator: fixture.coordinator, initiallyShowingTransfers: true), size: size,
                name: "mobile-whole-history-\(Int(size.width))", actionBounds: history, expectedActions: [])
            fixture.endRunning()
            fixture.coordinator.currentMode = .compareFolders
            let check = WorkflowActionCaptureBounds()
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "mobile-whole-check-\(Int(size.width))", actionBounds: check, expectedActions: [])

            let finished = try SnapshotFixture()
            defer { finished.restoreGlobalPreferences() }
            try finished.seedCompletion()
            await settle()
            let settled = WorkflowActionCaptureBounds()
            // At 375 pt the card title wraps as "CameraC-ard", so match the
            // part of the name that survives the break.
            try await capture(ContentView(coordinator: finished.coordinator), size: size,
                name: "mobile-whole-settled-\(Int(size.width))", expectedText: ["CameraC"],
                actionBounds: settled, expectedActions: [.primary])
        }
    }

    /// Advanced expanded in the whole shell, then scrolled as far as the page
    /// goes: every control in it must end above the pinned action bar.
    func testCaptureExpandedAdvancedAboveActionBar() async throws {
        try requireCaptureConfiguration()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }, "A foreground scene is required")
        for (name, size) in [("ipad-portrait", CGSize(width: 820, height: 1_180)),
                             ("ipad-landscape", CGSize(width: 1_180, height: 820)),
                             ("iphone", CGSize(width: 393, height: 852))] {
            let fixture = try SnapshotFixture()
            defer { fixture.restoreGlobalPreferences() }
            fixture.seedSetup()
            let actions = WorkflowActionCaptureBounds()
            let host = UIHostingController(rootView: ContentView(coordinator: fixture.coordinator)
                .environment(\.setupAdvancedInitiallyExpanded, true)
                .environment(\.workflowActionBoundsObserver, { role, frame in actions.update(role, frame) }))
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.rootViewController = host
            window.overrideUserInterfaceStyle = .dark
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            func layout() async throws {
                for _ in 0..<8 {
                    window.layoutIfNeeded()
                    host.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(75))
                }
            }
            func write(_ suffix: String) throws {
                let image = UIGraphicsImageRenderer(size: size).image { _ in
                    window.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
                }
                guard let directory = outputDirectoryURL() else { return }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try XCTUnwrap(image.pngData()).write(
                    to: directory.appendingPathComponent("advanced-\(name)-\(suffix).png"), options: .atomic)
            }
            try await layout()
            try await Task.sleep(for: .milliseconds(600))
            try await layout()
            try write("top")
            let views = Self.issue98Descendants(of: host.view)
            let scrolls = views.compactMap { $0 as? UIScrollView }.filter { !($0 is UITextView) }
            for scroll in scrolls {
                print("ADVANCED_SCROLL \(name) frame=\(scroll.convert(scroll.bounds, to: nil)) content=\(scroll.contentSize) inset=\(scroll.adjustedContentInset) offset=\(scroll.contentOffset)")
            }
            let scroll = try XCTUnwrap(scrolls.max { $0.contentSize.height < $1.contentSize.height })
            let end = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            scroll.setContentOffset(CGPoint(x: 0, y: max(end, -scroll.adjustedContentInset.top)), animated: false)
            try await layout()
            try write("bottom")
            let bar = try XCTUnwrap(actions.frames[.primary], "No pinned action in \(name)")
            // Text fields are the only UIKit-backed controls on Setup: Operator
            // and Notes in Transfer details below the boxes, and the custom
            // label in Advanced.
            let fields = Self.issue98Descendants(of: host.view).filter { $0 is UITextField || $0 is UITextView }
                .map { $0.convert($0.bounds, to: nil) }
            print("ADVANCED_FRAME \(name) fields=\(fields) bar=\(bar)")
            XCTAssertEqual(fields.count, 3, "Advanced and Transfer details must both be open in \(name)")
            // The bar pads its button by 12 pt; leave ~24 for a caption under the field.
            let lowest = fields.map(\.maxY).max() ?? .infinity
            XCTAssertLessThanOrEqual(lowest + 24, bar.minY - 12, "Advanced ends under the action bar in \(name)")
        }
    }

    /// Setup with a card and backups chosen, in the three shells an owner
    /// actually sees: iPad portrait (compact shell), iPad landscape and iPhone.
    func testCaptureSetupScreenSizes() async throws {
        try requireCaptureConfiguration()
        for (name, size) in [("ipad-portrait", CGSize(width: 820, height: 1_180)),
                             ("ipad-landscape", CGSize(width: 1_180, height: 820)),
                             ("iphone", CGSize(width: 393, height: 852))] {
            let fixture = try SnapshotFixture()
            defer { fixture.restoreGlobalPreferences() }
            fixture.seedSetup()
            await settle()
            for (suffix, appearance) in [("dark", UIUserInterfaceStyle.dark), ("light", .light)] {
                try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                    name: "setup-\(name)-\(suffix)",
                    expectedText: ["CameraCard", "Standard", "BackupDrive", "SecondBackup"], appearance: appearance)
            }
            fixture.coordinator.verificationMode = .quick
            await settle()
            try await capture(ContentView(coordinator: fixture.coordinator), size: size,
                name: "setup-\(name)-quick", expectedText: ["Quick", "Sizes only", "verified"], appearance: .light)
        }
    }

    /// Extra-large system text and an occluded bottom safe area exercise the
    /// same shell. The inset models a keyboard; this is not a typing walkthrough.
    func testCaptureLargeTextAndKeyboardSafeArea() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !SetupPresentation.make(coordinator: fixture.coordinator).start.canStart,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(SetupPresentation.make(coordinator: fixture.coordinator).start.canStart)
        let ready = WorkflowActionCaptureBounds()
        try await capture(ContentView(coordinator: fixture.coordinator)
            .environment(\.dynamicTypeSize, .accessibility2),
            size: CGSize(width: 375, height: 1_000), name: "mobile-whole-large-type-ready",
            expectedText: ["Start verified copy"], textOccurrences: ["Start verified copy": 1],
            actionBounds: ready, expectedActions: [.primary])
        try fixture.seedRunning()
        let bounds = WorkflowActionCaptureBounds()
        try await capture(ContentView(coordinator: fixture.coordinator)
            .environment(\.dynamicTypeSize, .accessibility2),
            size: CGSize(width: 375, height: 1_000), name: "mobile-whole-large-type",
            expectedText: ["CameraCard", "Pause", "Cancel"], actionBounds: bounds, expectedActions: [.primary, .cancel])
        fixture.coordinator.operationState = .paused(PauseInfo(pausedAt: Date(), currentFile: "DCIM/clip.txt",
            filesProcessed: 0, totalFiles: 2, bytesProcessed: 9, reason: .userRequested))
        let largePaused = WorkflowActionCaptureBounds()
        try await capture(ContentView(coordinator: fixture.coordinator)
            .environment(\.dynamicTypeSize, .accessibility2),
            size: CGSize(width: 375, height: 1_000), name: "mobile-whole-large-type-paused",
            expectedText: ["Resume", "Cancel"], actionBounds: largePaused, expectedActions: [.primary, .cancel])
        fixture.coordinator.operationState = .inProgress
        let keyboard = WorkflowActionCaptureBounds()
        try await capture(ContentView(coordinator: fixture.coordinator).safeAreaPadding(.bottom, 280),
            size: CGSize(width: 375, height: 852), name: "mobile-whole-keyboard-inset",
            expectedText: ["Pause", "Cancel"], actionBounds: keyboard,
            expectedActions: [.primary, .cancel], bottomOcclusion: 280)
    }

    /// OCR is restricted to the actual source/destination boxes. The summary
    /// below repeats these names and must not hide truncation in the composer.
    /// Plant: lower the composer breakpoint to 600; CameraCard truncates.
    func testCaptureReadableSetupComposer() async throws {
        try requireCaptureConfiguration()
        let source = URL(fileURLWithPath: "/Volumes/CameraCard")
        let backups = ["Backup A", "Backup B"].map { URL(fileURLWithPath: "/Volumes/\($0)/Offload") }
        let actions = SetupLocationsActions(pickSource: {}, clearSource: {}, addAnotherCard: { nil },
            chooseConnectedSource: { _ in }, chooseFolderOnSource: { _ in },
            chooseConnectedBackup: { _ in }, chooseFolderOnBackup: { _ in },
            editStagedCard: { _ in false }, cancelEdit: {}, moveStagedCard: { _, _ in },
            removeStagedCard: { _ in }, pickBackups: {}, removeBackup: { _ in })
        for width in [375.0, 760.0] {
            let bounds = ComposerCaptureBounds()
            let presentation = SetupLocationsPresentation.make(sourceURL: source,
                sourceFileCount: 12, sourceBytes: 4_096, isAnalysingSource: false,
                cameraName: "Camera", destinationURLs: backups,
                capacity: { _ in .init(availableBytes: 50_000_000_000, totalBytes: 100_000_000_000) },
                isOperationInProgress: false, nextStep: nil,
                layout: AdaptiveNavigationPolicy.presentation(for: width))
            try await capture(ScrollView {
                SetupLocationsView(presentation: presentation, actions: actions,
                    verificationMode: .constant(.standard), connectedSources: [],
                    connectedDestinations: [], editingID: nil, stacksVertically: false,
                    advanced: AnyView(EmptyView())).padding()
            }
            .coordinateSpace(name: QueueFlightSpace.name)
            .onPreferenceChange(ComposerFrameKey.self, perform: bounds.update),
                size: CGSize(width: width, height: 800), name: "mobile-readable-composer-\(Int(width))",
                expectedComposerText: ["CameraCard", "Backup A", "Backup B"], composerBounds: bounds)
        }
    }

    /// Full source names must remain readable inside the composer, not only
    /// in its repeated summary or accessibility label. Unicode stays unchanged.
    /// Plant: restore Text(source.title).lineLimit(1); OCR loses name tokens.
    func testCaptureAccessibleSourceNames() async throws {
        try requireCaptureConfiguration()
        let actions = SetupLocationsActions(pickSource: {}, clearSource: {}, addAnotherCard: { nil },
            chooseConnectedSource: { _ in }, chooseFolderOnSource: { _ in },
            chooseConnectedBackup: { _ in }, chooseFolderOnBackup: { _ in },
            editStagedCard: { _ in false }, cancelEdit: {}, moveStagedCard: { _, _ in },
            removeStagedCard: { _ in }, pickBackups: {}, removeBackup: { _ in })
        let names = ["Camera Card Montréal 東京 Day 05 Finale 099",
                     "Camera Card Remote Location Night Interior Scene 42 Finale 099"]
        for (index, title) in names.enumerated() {
            for width in [375.0, 760.0] {
                for typeSize in [DynamicTypeSize.accessibility2, .accessibility5] {
                    let composer = ComposerCaptureBounds()
                    let controls = SourceControlCaptureBounds()
                    let presentation = SetupLocationsPresentation.make(
                        sourceURL: URL(fileURLWithPath: "/fixture/" + title),
                        sourceFileCount: 12, sourceBytes: 4_096, isAnalysingSource: false,
                        cameraName: "Sony VENICE", destinationURLs: [], capacity: { _ in nil },
                        isOperationInProgress: false, nextStep: nil,
                        layout: AdaptiveNavigationPolicy.presentation(for: width))
                    XCTAssertEqual(presentation.source?.title, title)
                    let size = CGSize(width: width, height: 1_600)
                    try await capture(ScrollView {
                        SetupLocationsView(presentation: presentation, actions: actions,
                            verificationMode: .constant(.standard), connectedSources: [],
                            connectedDestinations: [], editingID: nil, stacksVertically: false,
                            advanced: AnyView(EmptyView())).padding()
                    }
                    .environment(\.dynamicTypeSize, typeSize)
                    .coordinateSpace(name: QueueFlightSpace.name)
                    .onPreferenceChange(ComposerFrameKey.self, perform: composer.update)
                    .onPreferenceChange(SetupSourceControlBoundsKey.self, perform: controls.update),
                        size: size,
                        name: "mobile-accessible-source-\(index)-\(Int(width))-\(typeSize)",
                        expectedComposerText: index == 0
                            ? ["Camera", "Card", "Day", "05", "Finale", "099"]
                            : ["Camera", "Remote", "Location", "Night", "Interior", "Scene", "42", "Finale", "099"],
                        composerBounds: composer, scrollableComposer: true)
                    let frames = controls.frames
                    XCTAssertEqual(Set(frames.keys), [.choose, .remove, .subfolder])
                    for frame in frames.values {
                        XCTAssertGreaterThanOrEqual(frame.width, 44)
                        XCTAssertGreaterThanOrEqual(frame.height, 44)
                        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame))
                    }
                    let choose = try XCTUnwrap(frames[.choose])
                    let remove = try XCTUnwrap(frames[.remove])
                    let subfolder = try XCTUnwrap(frames[.subfolder])
                    XCTAssertLessThanOrEqual(choose.maxY, min(remove.minY, subfolder.minY),
                        "Auxiliary controls must leave the name its own row at accessibility sizes")
                    XCTAssertFalse(remove.intersects(subfolder))
                }
            }
        }
    }

    func testCaptureTransferDetails() async throws {
        try requireCaptureConfiguration()
        let prefs = ReportPrefs(notes: "Card 01 · backups to Alex.\nKeep the source until both drives are checked.", operatorName: "Alex Morgan")
        for width in [320.0, 500.0, 820.0] {
            try await capture(TransferDetailsSection(prefs: .constant(prefs), isExpanded: true).padding(),
                        size: CGSize(width: width, height: 400), name: "mobile-transfer-details-\(Int(width))")
        }
    }

    func testCaptureHistorySearchStates() async throws {
        try requireCaptureConfiguration()
        for width in [375.0, 760.0] {
            for state in TransferHistorySearchPlaceholder.allCases {
                let expected = state == .failed ? ["Search", "finish", "Try again"]
                    : [state.title.replacingOccurrences(of: "…", with: "")] + (state == .noMatches ? ["Clear search"] : [])
                try await capture(TransferHistorySearchPlaceholderView(state: state, clearSearch: {}),
                            size: CGSize(width: width, height: 560),
                            name: "ios-history-search-\(state)-\(Int(width))", expectedText: expected)
            }
        }
    }

    private func requireCaptureConfiguration() throws {
        let environment = ProcessInfo.processInfo.environment
        let enabled = environment["BITMATCH_CAPTURE_WORKFLOW_SNAPSHOTS"] == "1"
            || environment["TEST_RUNNER_BITMATCH_CAPTURE_WORKFLOW_SNAPSHOTS"] == "1"
        guard enabled else {
            throw XCTSkip("Set BITMATCH_CAPTURE_WORKFLOW_SNAPSHOTS=1 to capture seeded workflow snapshots")
        }
    }

    func testPortraitCaptureDoesNotInheritLandscapeSafeArea() async throws {
        try requireCaptureConfiguration()
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("Phone notch regression; iPad captures assert usable width without forcing device orientation")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeLeft))
        defer { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !scene.interfaceOrientation.isLandscape && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(scene.interfaceOrientation.isLandscape, "The regression must start from a landscape scene")
        try await capture(Text("Portrait viewport").frame(maxWidth: .infinity, maxHeight: .infinity),
            size: CGSize(width: 375, height: 852), name: "mobile-portrait-after-landscape",
            expectedText: ["Portrait viewport"])
    }

    /// Vision can pad just one side of a large title. Use it to find the
    /// text row, then measure the visible strokes against the solid fill.
    private func titleCenter(_ observation: VNRecognizedTextObservation, in image: CGImage) throws -> CGFloat {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let box = observation.boundingBox
        // Skip the form margins and the rounded ends of the full-width button.
        let band = CGRect(x: width / 8, y: (1 - box.midY - box.height / 3) * height,
                          width: width * 0.75, height: box.height * height * 2 / 3).integral
        let crop = try XCTUnwrap(image.cropping(to: band))
        let context = try XCTUnwrap(CGContext(data: nil, width: crop.width, height: crop.height,
            bitsPerComponent: 8, bytesPerRow: crop.width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(crop, in: CGRect(origin: .zero, size: band.size))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var left = crop.width
        var right = -1
        for y in 0..<crop.height {
            let row = pixels.advanced(by: y * context.bytesPerRow)
            for x in 0..<crop.width where abs(Int(row[x]) - Int(row[0])) > 50 {
                left = min(left, x)
                right = max(right, x)
            }
        }
        XCTAssertLessThan(left, right, "No contrasting title found")
        return (band.minX + CGFloat(left + right + 1) / 2) / width
    }

    private func capture<V: View>(_ view: V, size: CGSize, name: String,
                                 expectedText: [String] = [], expectedFilenames: [String] = [], textOccurrences: [String: Int] = [:],
                                 centeredLabels: [String] = [],
                                 expectedComposerText: [String] = [], composerBounds: ComposerCaptureBounds? = nil,
                                 scrollableComposer: Bool = false,
                                 actionBounds: WorkflowActionCaptureBounds? = nil,
                                 expectedActions: Set<WorkflowActionRole> = [], bottomOcclusion: CGFloat = 0,
                                 actionsInSheet: Bool = false, sheetTitle: String? = nil,
                                 appearance: UIUserInterfaceStyle = .dark) async throws {
        // NavigationStack and native sheets need a foreground scene and actor
        // yields. An unattached UIWindow can produce a black image while SwiftUI
        // still reports plausible layout preferences.
        // The first launch of a freshly booted simulator may take more than
        // five seconds. Proceed immediately once the scene is active.
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        var scene: UIWindowScene?
        repeat {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            if scene == nil { try await Task.sleep(for: .milliseconds(25)) }
        } while scene == nil && ContinuousClock.now < deadline
        let foregroundScene = try XCTUnwrap(scene, "A foreground scene is required for \(name)")
        let orientationBeforeCapture = foregroundScene.interfaceOrientation
        let portraitViewport = size.height >= size.width
        let orientationMatches = {
            portraitViewport ? foregroundScene.interfaceOrientation.isPortrait : foregroundScene.interfaceOrientation.isLandscape
        }
        if UIDevice.current.userInterfaceIdiom == .phone && !orientationMatches() {
            // iPad window dimensions do not require a device orientation. A
            // portrait-sized phone UIWindow does not rotate its scene. Inheriting
            // landscape would subtract both notch insets from the
            // fixture width and test an impossible portrait/landscape hybrid.
            foregroundScene.requestGeometryUpdate(.iOS(interfaceOrientations: portraitViewport ? .portrait : .landscapeLeft))
            let orientationDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !orientationMatches() && ContinuousClock.now < orientationDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            _ = try XCTUnwrap(orientationMatches() ? true : nil,
                "Scene did not reach the requested capture orientation: \(name)")
        }
        let oldKeyWindow = foregroundScene.windows.first { $0.isKeyWindow }
        let host = UIHostingController(rootView: view
            .environment(\.workflowActionBoundsObserver, { role, frame in actionBounds?.update(role, frame) })
            .transaction { $0.disablesAnimations = true })
        let window = UIWindow(windowScene: foregroundScene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.overrideUserInterfaceStyle = appearance
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            oldKeyWindow?.makeKey()
        }
        host.view.backgroundColor = .systemBackground
        // Let the hosting controller propose its safe-area content size. A fixed
        // SwiftUI root frame would add that height to the scene's safe-area inset.
        for _ in 0..<8 {
            window.layoutIfNeeded()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(75))
        }

        func rect(_ value: CGRect) -> [String: CGFloat] {
            ["x": value.minX, "y": value.minY, "width": value.width, "height": value.height]
        }
        func insets(_ value: UIEdgeInsets) -> [String: CGFloat] {
            ["top": value.top, "left": value.left, "bottom": value.bottom, "right": value.right]
        }
        let geometry: [String: Any] = [
            "sceneOrientationBeforeCapture": orientationBeforeCapture.rawValue,
            "sceneOrientation": foregroundScene.interfaceOrientation.rawValue,
            "sceneBounds": rect(foregroundScene.coordinateSpace.bounds),
            "requestedSize": ["width": size.width, "height": size.height],
            "windowFrame": rect(window.frame),
            "windowBounds": rect(window.bounds),
            "windowSafeAreaInsets": insets(window.safeAreaInsets),
            "hostBounds": rect(host.view.bounds),
            "hostSafeAreaInsets": insets(host.view.safeAreaInsets),
            "hostSafeAreaLayoutFrame": rect(host.view.safeAreaLayoutGuide.layoutFrame),
            "horizontalSizeClass": host.traitCollection.horizontalSizeClass.rawValue,
            "verticalSizeClass": host.traitCollection.verticalSizeClass.rawValue
        ]
        if let directory = outputDirectoryURL() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: geometry, options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appendingPathComponent("\(name)-geometry.json"), options: .atomic)
        }

        XCTAssertEqual(window.bounds.width, size.width, accuracy: 0.5, "Wrong scene capture width: \(name)")
        XCTAssertEqual(window.bounds.height, size.height, accuracy: 0.5, "Wrong scene capture height: \(name)")
        XCTAssertEqual(host.view.bounds.width, size.width, accuracy: 0.5, "Wrong capture width: \(name)")
        XCTAssertEqual(host.view.bounds.height, size.height, accuracy: 0.5, "Wrong capture height: \(name)")
        if size.height > size.width {
            XCTAssertEqual(host.view.safeAreaInsets.left, 0, accuracy: 0.5,
                "Portrait capture inherited a horizontal safe area: \(name)")
            XCTAssertEqual(host.view.safeAreaInsets.right, 0, accuracy: 0.5,
                "Portrait capture inherited a horizontal safe area: \(name)")
            XCTAssertEqual(host.view.safeAreaLayoutGuide.layoutFrame.width, size.width, accuracy: 0.5,
                "Portrait capture lost usable width: \(name)")
        }
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in
            window.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        // Preserve raw images even if a later assertion or geometry unwrap fails.
        let data = try XCTUnwrap(image.pngData(), "Could not encode \(name)")
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = outputDirectoryURL() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
        }
        if let actionBounds {
            let frames = actionBounds.frames
            XCTAssertEqual(Set(frames.keys), expectedActions, "Wrong visible actions in \(name)")
            // An iPad sheet can float in the middle of the window. Measure
            // its controls against the actual sheet, still in window coordinates.
            var viewport = CGRect(origin: .zero, size: size)
            if actionsInSheet {
                let sheet = try XCTUnwrap(host.presentedViewController?.presentationController?.presentedView,
                                         "No presented sheet in \(name)")
                XCTAssertTrue(sheet.window === window, "Sheet is in another window in \(name)")
                viewport = viewport.intersection(sheet.convert(sheet.bounds, to: window))
                XCTAssertFalse(viewport.isEmpty, "Sheet outside window in \(name)")
                if let sheetTitle {
                    // Vision can read the small native title as "transters".
                    // Inspect the title on the visible bar of this sheet only.
                    func hasTitle(_ view: UIView) -> Bool {
                        guard !view.isHidden, view.alpha > 0.01, view.window === window else { return false }
                        if let bar = view as? UINavigationBar, bar.topItem?.title == sheetTitle {
                            let frame = bar.convert(bar.bounds, to: window)
                            return !frame.isEmpty && viewport.contains(CGPoint(x: frame.midX, y: frame.midY))
                        }
                        return view.subviews.contains { hasTitle($0) }
                    }
                    XCTAssertTrue(hasTitle(sheet), "No visible navigation bar titled \(sheetTitle) in \(name)")
                }
            }
            let usableBottom = viewport.maxY - bottomOcclusion
            for role in expectedActions {
                let frame = try XCTUnwrap(frames[role], "Missing action geometry in \(name)")
                XCTAssertGreaterThanOrEqual(frame.width, 44, "Narrow touch target in \(name)")
                XCTAssertGreaterThanOrEqual(frame.height, 44, "Short touch target in \(name)")
                XCTAssertTrue(viewport.contains(frame), "Action outside viewport in \(name): \(frame)")
                XCTAssertLessThanOrEqual(frame.maxY, usableBottom, "Action is hidden by the bottom safe area in \(name)")
                XCTAssertGreaterThan(frame.midY, viewport.minY + (usableBottom - viewport.minY) * 0.6,
                                     "Action is not near the bottom in \(name)")
            }
            if !expectedActions.isEmpty {
                let lastActionBottom = frames.values.map(\.maxY).max() ?? 0
                XCTAssertLessThanOrEqual(usableBottom - lastActionBottom, 100,
                    "Actions float above the viewport bottom in \(name)")
            }
            if let primary = frames[.primary], let cancel = frames[.cancel] {
                XCTAssertFalse(primary.intersects(cancel), "Action targets collide in \(name)")
            }
        }
        if !expectedText.isEmpty || !expectedFilenames.isEmpty || !textOccurrences.isEmpty || !centeredLabels.isEmpty {
            let cgImage = try XCTUnwrap(image.cgImage)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: cgImage).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
            // Inspect the rendered title, since the button frame can be centered
            // while Form reserves a leading gutter inside the button.
            for title in centeredLabels {
                let match = try XCTUnwrap(request.results?.first {
                    $0.topCandidates(1).first?.string.lowercased() == title.lowercased()
                }, "\(name) did not render \(title). Recognized: \(text)")
                XCTAssertEqual(try titleCenter(match, in: cgImage) * size.width, size.width / 2, accuracy: 3,
                               "\(title) is off center in \(name)")
            }
            // Vision can split a monospaced extension ("sidecar. xml").
            // Keep the complete filename assertion and normalize only that gap.
            for file in expectedFilenames {
                let filenames = text.replacingOccurrences(of: ". ", with: ".")
                XCTAssertTrue(filenames.contains(file.lowercased()), "\(name) missing \(file). Recognized: \(text)")
            }
            for expected in expectedText {
                XCTAssertTrue(text.contains(expected.lowercased()), "\(name) did not render \(expected). Recognized: \(text)")
            }
            for (phrase, count) in textOccurrences {
                let occurrences = text.components(separatedBy: phrase.lowercased()).count - 1
                XCTAssertEqual(occurrences, count, "\(name) should render \(phrase) \(count) time(s). Recognized: \(text)")
            }
        }
        if !expectedComposerText.isEmpty {
            let frame = try XCTUnwrap(composerBounds?.current(), "Composer geometry was not reported")
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThan(frame.height, 0)
            let viewport = CGRect(origin: .zero, size: size)
            if !scrollableComposer {
                XCTAssertTrue(viewport.contains(frame), "Composer must fit in its capture")
            }
            // Source-only accessibility captures may scroll past the backups.
            // Keep the default full-composer assertion, but never send Vision
            // an invalid region after any failed containment assertion.
            let visible = frame.intersection(viewport)
            guard !visible.isNull, visible.width > 0, visible.height > 0 else {
                XCTFail("Composer has no visible area in \(name)")
                return
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.regionOfInterest = CGRect(x: visible.minX / size.width,
                y: 1 - visible.maxY / size.height, width: visible.width / size.width, height: visible.height / size.height)
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
            for expected in expectedComposerText {
                XCTAssertTrue(text.contains(expected.lowercased()), "\(name) composer did not render \(expected). Recognized: \(text)")
            }
        }

    }

    func testCaptureRecoveryDetails() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        var previous = LocalTransferRecord(id: UUID(), createdAt: Date(timeIntervalSince1970: 1791600000),
            source: try LocalTransferResource(url: fixture.source),
            destinations: try [fixture.backup, fixture.secondBackup].map(LocalTransferResource.init(url:)),
            verificationMode: .standard, cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        previous.state = .interrupted
        var retry = LocalTransferRecord(id: UUID(), createdAt: Date(), source: previous.source,
            destinations: previous.destinations, verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), retryOf: previous.id)
        retry.state = .interrupted
        retry.plannedFileCounts = [5, 5]
        retry.results = [ResultRow(path: "a.mov", status: ResultOutcome.verified.statusText, size: 1,
            checksum: "abc", destination: fixture.backup.lastPathComponent,
            destinationPath: fixture.backup.appendingPathComponent("a.mov").path, wasReused: true),
            ResultRow(path: "b.mov", status: ResultOutcome.failed.statusText, size: 1, checksum: nil,
            destination: fixture.secondBackup.lastPathComponent,
            destinationPath: fixture.secondBackup.appendingPathComponent("b.mov").path,
            failureReason: ResultFailureReason.outOfSpace.rawValue)]
        try await capture(TransferRecoveryDetails(record: retry, history: [retry, previous])
            .padding().frame(maxWidth: .infinity, alignment: .leading),
            size: CGSize(width: 393, height: 480), name: "iphone-recovery-details",
            expectedText: ["ran out of space"])
        try await capture(TransferRecoveryDetails(record: retry, history: [retry, previous])
            .padding().frame(maxWidth: .infinity, alignment: .leading),
            size: CGSize(width: 820, height: 600), name: "ipad-recovery-details",
            expectedText: ["ran out of space"])

        // Same-named backup folders with contradictory saved results.
        let folders = [fixture.backup, fixture.secondBackup].map { $0.appendingPathComponent("Shoot") }
        retry.runDestinationURLs = folders
        retry.results = folders.enumerated().map { index, folder in
            ResultRow(path: "a.mov", status: ResultOutcome.verified.statusText, size: 1,
                checksum: index == 0 ? "abc" : "def", destination: "Shoot",
                destinationPath: folder.appendingPathComponent("a.mov").path)
        }
        for width in [320.0, 760.0] {
            try await capture(TransferRecoveryDetails(record: retry, history: [retry, previous])
                .padding().frame(maxHeight: .infinity, alignment: .top),
                size: CGSize(width: width, height: 520), name: "ios-recovery-conflict-\(Int(width))",
                expectedText: ["Backup 1", "Backup 2", "Conflicting results", "unverified", "pending count"])
        }
    }

    private func settle() async {
        for _ in 0..<8 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private func outputDirectoryURL() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let path = environment["BITMATCH_WORKFLOW_SNAPSHOT_OUTPUT_DIR"]
            ?? environment["TEST_RUNNER_BITMATCH_WORKFLOW_SNAPSHOT_OUTPUT_DIR"]
        return path.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}

/// Answers folder requests the way a Mac does, with fixed pages.
@MainActor
private final class FolderReplies: RemoteCommandSender {
    private weak var remote: RemoteCoordinatorView?
    private let pages: [String?: RemoteFolderPage]
    private let revisions: ResourceRevisions
    init(remote: RemoteCoordinatorView, pages: [String?: RemoteFolderPage], revisions: ResourceRevisions) {
        self.remote = remote
        self.pages = pages
        self.revisions = revisions
    }
    func send(_ body: RemoteCommandBody, request: RequestID) async throws {
        guard case .browseFolders(let folder, _) = body, let page = pages[folder] else { return }
        let result = RemoteCommandResult(request: request, revisions: revisions, payload: try JSONEncoder().encode(page))
        remote?.receive(.outcome(request: request, .done(result)), at: .now)
    }
}

/// Ends the test process when the main thread stops reporting progress.
private final class Issue98Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBeat = Date()
    private var label = "start"
    private var running = false
    private let limit: TimeInterval

    init(limit: TimeInterval) { self.limit = limit }

    func beat(_ label: String) {
        lock.lock(); lastBeat = Date(); self.label = label; lock.unlock()
    }

    func start() {
        lock.lock(); running = true; lastBeat = Date(); lock.unlock()
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 1)
                lock.lock()
                let alive = running
                let stalled = Date().timeIntervalSince(lastBeat)
                let stuckAt = label
                lock.unlock()
                if !alive { return }
                if stalled > limit {
                    print("ISSUE98_SCROLL HUNG \(stuckAt) stalled_s=\(Int(stalled))")
                    fflush(stdout)
                    exit(98)
                }
            }
        }
    }

    func stop() { lock.lock(); running = false; lock.unlock() }
}

@MainActor
private final class SnapshotFixture {
    let root: URL
    let source: URL
    let backup: URL
    let secondBackup: URL
    let journal: LocalTransferJournal
    let store: UserDefaultsPhotographerJobStore
    let coordinator: SharedAppCoordinator
    private let isolatedDefaults: UserDefaults
    private let isolatedSuiteName: String

    init(damagedResults: Bool = false,
         seed: (UserDefaultsPhotographerJobStore) throws -> Void = { _ in }) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-ipad-workflow-snapshots-\(UUID().uuidString)", isDirectory: true)
        source = root.appendingPathComponent("CameraCard", isDirectory: true)
        backup = root.appendingPathComponent("BackupDrive", isDirectory: true)
        secondBackup = root.appendingPathComponent("SecondBackup", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondBackup, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("DCIM", isDirectory: true), withIntermediateDirectories: true)
        try Data("seeded clip".utf8).write(to: source.appendingPathComponent("DCIM/clip.txt"), options: .atomic)

        isolatedSuiteName = "BitMatch.iPadWorkflowSnapshots.\(UUID().uuidString)"
        isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: isolatedSuiteName))
        isolatedDefaults.removePersistentDomain(forName: isolatedSuiteName)
        store = UserDefaultsPhotographerJobStore(defaults: isolatedDefaults)
        try seed(store)
        let history = root.appendingPathComponent("transfer-history.json")
        if damagedResults {
            var record = try LocalTransferRecord(id: UUID(), createdAt: .now, source: LocalTransferResource(url: source),
                destinations: [LocalTransferResource(url: backup)], verificationMode: .standard,
                cameraSettings: .init(), reportSettings: .init())
            record.state = .completed
            let data = try JSONEncoder().encode([record])
            var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            rows[0]["results"] = "bad row"
            try JSONSerialization.data(withJSONObject: rows).write(to: history, options: .withoutOverwriting)
        }
        journal = LocalTransferJournal(fileURL: history)
        coordinator = SharedAppCoordinator(
            platformManager: IOSPlatformManager.shared,
            transferJournal: journal,
            projectStore: store,
            defaults: isolatedDefaults
        )
    }

    /// A project from an older version: one safe card whose server upload stopped.
    @MainActor static func saveProjectWithPausedServerUpload(in store: any PhotographerJobStore) throws {
        let when = Date(timeIntervalSince1970: 1_000)
        let profile = RemoteDestinationProfile(
            id: UUID(), name: "Studio archive", host: "archive.example", port: 2222, username: "anna",
            root: try RemoteRelativePath(components: ["Backups"]), verificationMode: .sha256)
        let card = CardIngest(
            id: UUID(),
            provenance: CardProvenance(
                photographerID: UUID(), photographerName: "Anna", cameraName: "Sony A7 IV", cardNumber: 1,
                preliminaryFingerprint: "preliminary", confirmedFingerprint: "confirmed"),
            sourceDisplayName: "CARD1", renderedRelativePath: "Smith/Card-001", localState: .locallySafe,
            startedAt: when, locallySafeAt: when, fileCount: 1, totalBytes: 10, verifiedDestinationCount: 2,
            remoteBackupSummaries: [profile.id: RemoteBackupCardSummary(
                targetID: profile.id, state: .paused, totalFileCount: 1, totalByteCount: 10, updatedAt: when)])
        try store.save(profile)
        try store.save(PhotographerJob(
            id: UUID(), eventDate: when, clientName: "Smith", jobName: "Old project", eventType: .wedding,
            photographers: [], recipe: .wedding, requiredLocalCopyCount: 2, cardIngests: [card],
            remoteBackupConfiguration: RemoteBackupConfiguration(isEnabled: true, destinationProfileID: profile.id),
            createdAt: when, updatedAt: when))
    }

    func seedSetup() {
        coordinator.currentMode = .copyAndVerify
        coordinator.verificationMode = .standard
        coordinator.sourceURL = source
        coordinator.destinationURLs = [backup, secondBackup]
        coordinator.operationState = .notStarted
        coordinator.results = []
    }

    /// A copy in progress, for the shared progress screen (UI plan 4.9).
    /// It sets the running flags without starting the engine.
    func seedRunning() throws {
        coordinator.currentMode = .copyAndVerify
        coordinator.verificationMode = .standard
        coordinator.sourceURL = source
        coordinator.destinationURLs = [backup, secondBackup]
        coordinator.results = []
        let id = try coordinator.enqueue(
            source: source,
            destinations: [backup, secondBackup],
            verificationMode: .standard
        )
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        let destinationFile = backup.appendingPathComponent("DCIM/clip.txt")
        try FileManager.default.createDirectory(at: destinationFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sourceBytes = try Data(contentsOf: source.appendingPathComponent("DCIM/clip.txt"))
        try Data(sourceBytes.prefix(9)).write(to: destinationFile)
        coordinator.isOperationInProgress = true
        coordinator.stateService.startOperation(id: id, sourceURL: source,
            destinationURLs: [backup, secondBackup], totalFiles: 2, totalBytes: 22)
        coordinator.progress = OperationProgress(
            overallProgress: 0.42,
            currentFile: "DCIM/clip.txt",
            filesProcessed: 0,
            totalFiles: 2,
            currentStage: .copying,
            speed: 92_000_000,
            elapsedTime: 20,
            averageSpeed: 92_000_000,
            peakSpeed: nil,
            bytesProcessed: 9,
            totalBytes: 22,
            stageProgress: nil,
            reusedCopies: nil,
            perDestinationTotals: [1, 1],
            perDestinationCompleted: [0, 0]
        )
    }

    /// Seed verified media bytes and their real digests before depicting MHL.
    /// Presentation fixture only; this never claims an engine transfer ran.
    func seedHandoff() throws {
        try seedRunning()
        let bytes = try Data(contentsOf: source.appendingPathComponent("DCIM/clip.txt"))
        let checksum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        coordinator.results = try [backup, secondBackup].map { destination in
            let file = destination.appendingPathComponent("DCIM/clip.txt")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
            return ResultRow(path: "DCIM/clip.txt", status: ResultOutcome.verified.statusText,
                size: Int64(bytes.count), checksum: checksum, destination: destination.lastPathComponent,
                destinationPath: file.path)
        }
        coordinator.operationState = .verifying
        let media = OperationProgress(overallProgress: 1, currentFile: nil, filesProcessed: 2,
            totalFiles: 2, currentStage: .completed, speed: nil,
            elapsedTime: nil, averageSpeed: nil, peakSpeed: nil, bytesProcessed: 22, totalBytes: 22,
            perDestinationTotals: [1, 1], perDestinationCompleted: [1, 1])
        coordinator.progress = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 5, totalBytes: 22,
            filesProcessed: 0, totalFiles: 2, published: false), mediaProgress: media)
    }

    func endRunning() {
        coordinator.isOperationInProgress = false
        coordinator.progress = nil
        coordinator.operationState = .notStarted
    }

    func seedComparisonDifferences() {
        coordinator.currentMode = .compareFolders
        coordinator.verificationMode = .standard
        coordinator.leftURL = source
        coordinator.rightURL = backup
        coordinator.lastCompareStats = CompareStats(
            onlyInLeftCount: 1,
            onlyInRightCount: 1,
            commonCount: 2,
            mismatchedCount: 1,
            onlyInLeftPaths: ["DCIM/missing.txt"],
            onlyInRightPaths: ["DCIM/generated-index.json"],
            mismatchedPaths: ["DCIM/clip.txt"]
        )
        coordinator.operationState = .notStarted
    }

    /// Presentation fixture with an explicit saved qualification, not a transfer.
    func seedSelectedFileCompletion() throws -> UUID {
        seedSetup()
        var settings = CameraLabelSettings()
        settings.excludedAppleDoublePaths = ["DCIM/._clip.txt"]
        let destinations = [backup, secondBackup]
        let rows = destinations.flatMap { destination in
            let output = SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: settings)
            return [ResultRow(path: source.appendingPathComponent("DCIM/clip.txt").path,
                status: ResultOutcome.verified.statusText, size: 11, checksum: "synthetic-digest",
                destination: destination.lastPathComponent, destinationPath: output.appendingPathComponent("DCIM/clip.txt").path),
                ResultRow(path: source.appendingPathComponent("DCIM/._clip.txt").path,
                status: ResultOutcome.excludedAppleDouble.statusText, size: 42, checksum: nil,
                destination: destination.lastPathComponent, destinationPath: output.appendingPathComponent("DCIM/._clip.txt").path)]
        }
        let id = try coordinator.enqueue(source: source, destinations: destinations,
            verificationMode: .standard, cameraSettings: settings)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        try journal.finish(id: id, results: rows,
            summary: "Selected files verified; 1 AppleDouble file intentionally excluded. Keep the source",
            hadIssues: true, expectedExclusionQueueQualification: .ordinaryTransfer,
            sourceFingerprint: "synthetic-source-fingerprint")
        coordinator.reviewQueuedTransfer(id)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(TransferOutcomePresentation.hasVerifiedSelectedFiles(record))
        return id
    }

    func seedCompletion() throws {
        coordinator.currentMode = .copyAndVerify
        coordinator.verificationMode = .standard
        coordinator.sourceURL = source
        coordinator.destinationURLs = [backup, secondBackup]
        coordinator.progress = OperationProgress(
            overallProgress: 1,
            currentFile: "DCIM/clip.txt",
            filesProcessed: 2,
            totalFiles: 2,
            currentStage: .completed,
            speed: 92_000_000,
            elapsedTime: 14,
            averageSpeed: 92_000_000,
            peakSpeed: 108_000_000,
            bytesProcessed: 22,
            totalBytes: 22
        )
        // Identical scratch bytes and their real digest seed the presentation;
        // this capture remains a fixture, not evidence of an engine transfer.
        let sourceBytes = try Data(contentsOf: source.appendingPathComponent("DCIM/clip.txt"))
        let digest = SHA256.hash(data: sourceBytes).map { String(format: "%02x", $0) }.joined()
        for destination in [backup, secondBackup] {
            let file = destination.appendingPathComponent("DCIM/clip.txt")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sourceBytes.write(to: file)
        }
        let rows = [
            ResultRow(path: "DCIM/clip.txt", status: ResultOutcome.verified.statusText, size: 11, checksum: digest, destination: backup.lastPathComponent, destinationPath: backup.appendingPathComponent("DCIM/clip.txt").path),
            ResultRow(path: "DCIM/clip.txt", status: ResultOutcome.verified.statusText, size: 11, checksum: digest, destination: secondBackup.lastPathComponent, destinationPath: secondBackup.appendingPathComponent("DCIM/clip.txt").path)
        ]
        coordinator.results = rows
        let id = try coordinator.enqueue(
            source: source,
            destinations: [backup, secondBackup],
            verificationMode: .standard
        )
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        try journal.finish(
            id: id,
            results: rows,
            summary: "Copied and verified 1 file to 2 destinations",
            hadIssues: false, liveCheck: LiveCardCheck { _, _ in true }
        )
        coordinator.reviewQueuedTransfer(id)
    }

    func seedInterruptedTransfer() throws {
        seedSetup()
        let id = try journal.enqueue(
            sourceURL: source,
            destinationURLs: [backup],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(),
            generateASCMHL: false
        )
        try journal.markRunning(id: id)
        try journal.interrupt(id: id, summary: "Interrupted while verifying. Reconnect the original folders and retry.", results: [
            ResultRow(path: "DCIM/clip.txt", status: ResultOutcome.verified.statusText, size: 11, checksum: "sha256:seeded", destination: backup.lastPathComponent, destinationPath: backup.appendingPathComponent("DCIM/clip.txt").path)
        ])
    }

    func assertRunningRoute(file: StaticString = #filePath, line: UInt = #line) throws {
        let rows = coordinator.queuePresentation.rows
        XCTAssertEqual(rows.count, 1, file: file, line: line)
        let row = try XCTUnwrap(rows.first, file: file, line: line)
        XCTAssertTrue(row.isRunning, file: file, line: line)
        XCTAssertEqual(row.safetyState, .copying(progress: 42), file: file, line: line)
        XCTAssertNil(row.outcome, file: file, line: line)
        XCTAssertFalse(coordinator.showsOutcomeSummary, file: file, line: line)
        XCTAssertEqual(TransferProgressPresentation.make(coordinator: coordinator).phase, .copying, file: file, line: line)
        XCTAssertEqual(QueueAccessoryPresentation.make(queue: coordinator.queuePresentation).tone, .progress, file: file, line: line)
    }

    func assertCompletionRoute(file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !journal.pendingChecks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(journal.pendingChecks.isEmpty, file: file, line: line)
        let record = try XCTUnwrap(coordinator.outcomeRecord, file: file, line: line)
        XCTAssertEqual(record.plannedFileCounts, [1, 1], file: file, line: line)
        XCTAssertEqual(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record), true, file: file, line: line)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .safeToErase, file: file, line: line)
        XCTAssertTrue(coordinator.showsOutcomeSummary, file: file, line: line)
        XCTAssertEqual(coordinator.queuePresentation.rows.first?.outcome?.safetyState, .safeToErase, file: file, line: line)
    }

    func restoreGlobalPreferences() {
        isolatedDefaults.removePersistentDomain(forName: isolatedSuiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

private enum SnapshotError: LocalizedError {
    case couldNotEncodePNG(String)

    var errorDescription: String? {
        switch self {
        case .couldNotEncodePNG(let name): return "Could not encode PNG for \(name)"
        }
    }
}

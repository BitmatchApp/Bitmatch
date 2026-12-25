import XCTest
import SwiftUI
import AppKit
import Vision
@testable import BitMatch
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
/// outcome separately, matching the current queue-based UI. These presentation
/// fixtures use scratch folders, a journal and isolated settings; they do not
/// perform an engine transfer or contact a remote service.
@MainActor
final class WorkflowSnapshotTests: XCTestCase {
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

    func testCaptureUSBCopyHistory() throws {
        try requireCaptureConfiguration()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("Card")
        let backup = root.appendingPathComponent("Shuttle SSD")
        for url in [card, backup] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let journal = TransferJournal(fileURL: root.appendingPathComponent("history.json"))
        let volumeID = try XCTUnwrap(backup.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let row = DriveConnectionDetail(url: backup, title: "Shuttle SSD", connection: .usb2HighSpeed)
        let selection = DriveConnectionDetailsSection.Selection(mount: backup, volumeID: volumeID,
            role: "Backup 1", isBackup: true)
        for (rate, mbps, captureRun) in [(10_000_000_000, 742, false), (10_000_000_000, 742, true),
                                         (480_000_000, 38, false), (480_000_000, 38, true)] {
            let bytes = Int64(mbps) * 10_000_000
            let id = try journal.enqueue(sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
                cameraSettings: .init(), reportSettings: .init(makeReport: false), generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1])
            let result = ResultRow(path: card.appendingPathComponent("A.mov").path, status: ResultOutcome.verified.statusText,
                size: bytes, checksum: "synthetic", destination: backup.lastPathComponent,
                destinationPath: backup.appendingPathComponent("A.mov").path)
            try journal.finish(id: id, results: [result], summary: "Fixture", hadIssues: false,
                performanceTelemetry: .init(copyDurationSeconds: 10, copyBytes: bytes), copyUSBLinkRate: UInt64(rate))
            guard captureRun else { continue }
            let history = USBCopyHistory(records: journal.records)
            for expanded in [false, true] {
                let view = DriveConnectionReadings(rows: [row], selection: [selection], expanded: .constant(expanded),
                    history: history, mode: .standard, workload: .large, showHistory: true)
                try capture(view.padding(), size: CGSize(width: expanded ? 480 : 380, height: expanded ? 275 : 106),
                    name: "mac-usb-\(mbps)-\(expanded ? "expanded" : "compact")",
                    expectedText: ["Slower USB connection", "742"] + (mbps == 38 ? ["38"] : []))
            }
        }
    }

    func testCaptureMultiDriveSpeeds() throws {
        try requireCaptureConfiguration()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("A004")
        let names = ["Shuttle SSD", "Edit RAID", "Field backup"]
        // Each drive has the same selected folder. Keep its actual drive name in History.
        let mounts = names.map { root.appendingPathComponent("Volumes").appendingPathComponent($0) }
        let backups = mounts.map { $0.appendingPathComponent("Offloads") }
        for url in [card] + backups { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let journal = TransferJournal(fileURL: root.appendingPathComponent("history.json"))
        let rates: [UInt64] = [10_000_000_000, 5_000_000_000, 480_000_000]
        let bytes: Int64 = 2_100_000_000
        let measurements = zip(rates, [3.0, 14.0, 60.0]).map {
            BackupWriteMeasurement(bytes: bytes, seconds: $1, usbLinkRate: $0)
        }
        let id = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init(makeReport: false), generateASCMHL: false)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1, 1])
        let results = backups.map { backup in
            ResultRow(path: card.appendingPathComponent("A004_C01.mov").path, status: ResultOutcome.verified.statusText,
                      size: bytes, checksum: "synthetic", destination: backup.lastPathComponent,
                      destinationPath: backup.appendingPathComponent("A004_C01.mov").path)
        }
        try journal.finish(id: id, results: results, summary: "Fixture", hadIssues: false,
            performanceTelemetry: .init(copyDurationSeconds: 72, verifyDurationSeconds: 39, copyBytes: bytes * 3),
            backupWrites: measurements)
        let record = try XCTUnwrap(journal.records.first)
        let metrics = TransferHistoryMetrics.activeWrites(record)
        XCTAssertEqual(metrics.map(\.title), names.indices.map { "Backup \($0 + 1) · \(names[$0])" })
        XCTAssertEqual(metrics.map(\.value), ["700.0 MB/s", "150.0 MB/s", "35.0 MB/s"])
        try capture(TransferMeasurementsView(record: record).padding(),
            size: CGSize(width: 440, height: 440), name: "mac-drive-record",
            expectedText: ["Active write speed", "700", "150", "35", "Shuttle SSD", "Edit RAID", "Field backup"])

        // Only the rendering fixture assigns distinct UUIDs to folders on the same test disk.
        let ids = backups.map { _ in UUID().uuidString }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        var destinations = try XCTUnwrap(json["destinations"] as? [[String: Any]])
        for i in destinations.indices { destinations[i]["volumeID"] = ids[i] }
        json["destinations"] = destinations
        let sample = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: json))
        let rows = backups.indices.map { i in
            DriveConnectionDetail(url: mounts[i], title: names[i],
                                  connection: .usbLink(rate: rates[i], devices: [UInt64(i + 1)]))
        }
        let selection = backups.indices.map { i in
            DriveConnectionDetailsSection.Selection(mount: mounts[i], volumeID: ids[i],
                role: "Backup \(i + 1)", isBackup: true)
        }
        let drives = DriveConnectionReadings(rows: rows, selection: selection, expanded: .constant(true),
            history: USBCopyHistory(records: [sample]), mode: .standard, workload: .large, showHistory: true)
        try capture(drives.padding(), size: CGSize(width: 530, height: 500), name: "mac-drive-history",
            expectedText: ["Active writes", "700", "150", "35", "Shuttle SSD", "Edit RAID", "Field backup"])

        let now = ProcessInfo.processInfo.systemUptime
        let io = TransferIOProgress(sequence: 6, destinations: measurements.map {
            DestinationIOProgress(writtenBytes: 1_050_000_000, readbackBytes: 420_000_000,
                writeBytesPerSecond: $0.measuredRate, readbackBytesPerSecond: nil,
                writeRateWindowStartUptime: now - 1, readbackRateWindowStartUptime: nil,
                lastWriteUptime: now, lastReadbackUptime: nil)
        })
        let progress = OperationProgress(overallProgress: 0.42, currentFile: "DCIM/A004_C012_1102.mov",
            filesProcessed: 36, totalFiles: 72, currentStage: .copying, speed: nil, elapsedTime: 540,
            averageSpeed: nil, peakSpeed: nil, bytesProcessed: nil, totalBytes: nil,
            perDestinationTotals: [24, 24, 24], perDestinationCompleted: [12, 12, 12])
        let screen = TransferProgressPresentation.make(state: .inProgress, isRunning: true, progress: progress,
            ioProgress: io, sourceName: "Camera A004", destinations: backups, destinationNames: names,
            speed: "96 MB/s", timeRemaining: "12 min 34 sec", elapsed: "9 min", issueCount: 0, device: .mac(isLaptop: false))
        try capture(ProgressScreen(presentation: screen, actions: ProgressActions(pause: {}, resume: {}, cancel: {}),
            confirmingCancel: .constant(false)).padding(20).frame(maxHeight: .infinity, alignment: .top),
            size: CGSize(width: 560, height: 640), name: "mac-drive-progress",
            expectedText: ["Camera A004", "Shuttle SSD", "Edit RAID", "Field backup", "Current file", "96 MB/s"])
    }

    func testCaptureMacWorkbenchSizes() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let sizes = [
            CGSize(width: WindowPresentationPolicy.minimumWidth, height: 480),
            CGSize(width: WindowPresentationPolicy.initialWidth, height: WindowPresentationPolicy.initialHeight),
            CGSize(width: WindowPresentationPolicy.maximumWidth, height: 800)
        ]
        // Check what is actually readable without scrolling. At the smallest
        // size both the warning and the running row previously fell below Start.
        var setupOrigins: [CGFloat: CGPoint] = [:]
        func render(_ state: String, expected: [String], occurrences: [String: Int] = [:]) throws {
            for size in sizes {
                let bounds = ComposerCaptureBounds()
                try capture(ContentView(environment: fixture.environment)
                            .onPreferenceChange(ComposerFrameKey.self, perform: bounds.update), size: size,
                            name: "mac-workbench-\(state)-\(Int(size.width))",
                            expectedText: expected, textOccurrences: occurrences)
                let origin = try XCTUnwrap(bounds.current()).origin
                if let original = setupOrigins[size.width] {
                    XCTAssertEqual(origin.x, original.x, accuracy: 1, state)
                    XCTAssertEqual(origin.y, original.y, accuracy: 1, state)
                } else {
                    setupOrigins[size.width] = origin
                }
            }
        }
        fixture.sharedCoordinator.currentMode = .copyAndVerify
        await settle()
        try render("empty", expected: ["Choose a card", "Add a backup", "Verification"])
        fixture.seedSetup()
        await settle()
        try render("ready", expected: ["Start", "2 folders"], occurrences: ["same drive": 1])
        fixture.sharedCoordinator.verificationMode = .quick
        await settle()
        try render("quick", expected: ["Sizes only", "verified", "Quick"])
        fixture.sharedCoordinator.verificationMode = .standard
        try fixture.seedActiveQueue(rowCount: 3)
        defer { fixture.endRunning() }
        await settle()
        try render("active", expected: ["Copying", "42%", "Add to queue", "Pause", "Keep Roll 2", "Backups", "1 queued"])
    }

    func testCaptureCardNotesBeforeStart() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let coordinator = fixture.sharedCoordinator
        let size = CGSize(width: WindowPresentationPolicy.initialWidth, height: WindowPresentationPolicy.initialHeight)
        for (name, path, expected) in [("ascmhl", "ascmhl/0001_A001.mhl", "add to this card’s ASC MHL record"),
                                       ("hde", "A001C001.mxf", "CODEX HDE")] {
            let card = fixture.root.appendingPathComponent("Card \(name)")
            let file = card.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((name == "hde" ? "" : "record").utf8).write(to: file)
            if name == "hde" { XCTAssertEqual(setxattr(file.path, "codex.decodedSize", "9", 1, 0, 0), 0) }
            fixture.seedSetup()
            coordinator.generateASCMHL = true
            coordinator.sourceURL = card
            let scanned = await waitUntil(timeout: .seconds(20)) { @MainActor in
                coordinator.sourceURL == card && !coordinator.isAnalysingSource
            }
            XCTAssertTrue(scanned)
            // The start bar says "Preparing transfer…" until its own check ends.
            let settled = await waitUntil(timeout: .seconds(20)) { @MainActor in
                name == "hde" ? !coordinator.transferReadiness.blockers.isEmpty : coordinator.transferReadiness.isReady
            }
            XCTAssertTrue(settled)
            await settle()
            try capture(ContentView(environment: fixture.environment), size: size, name: "mac-card-note-\(name)", expectedText: [expected])
        }
    }

    func testReturnQueuesNextCardWithoutMovingRunningRow() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let previousWindowFrame = UserDefaults.standard.object(forKey: "BitMatch.windowFrame")
        defer { UserDefaults.standard.set(previousWindowFrame, forKey: "BitMatch.windowFrame") }
        try fixture.seedRunning()
        defer { fixture.endRunning() }
        let coordinator = fixture.sharedCoordinator
        let card = fixture.root.appendingPathComponent("Roll 02")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
        try Data("clip".utf8).write(to: card.appendingPathComponent("clip.mov"))
        coordinator.destinationURLs = [fixture.backup]
        coordinator.sourceURL = card
        let size = CGSize(width: 940, height: 718)
        let current = try XCTUnwrap(coordinator.queuePresentation.rows.first(where: \.isRunning)?.id)
        let runningBounds = ComposerCaptureBounds()
        let setupBounds = ComposerCaptureBounds()
        let host = NSHostingView(rootView: ContentView(environment: fixture.environment)
            .onPreferenceChange(QueueRowFramesKey.self) { runningBounds.update($0[current]) }
            .onPreferenceChange(ComposerFrameKey.self, perform: setupBounds.update)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
            styleMask: .borderless, backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        defer { window.orderOut(nil); window.close() }
        window.orderFront(nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !SetupPresentation.make(coordinator: coordinator).start.canStart && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(500))
        let priorRunning = try XCTUnwrap(runningBounds.current())
        let priorSetup = try XCTUnwrap(setupBounds.current())
        // Deliver Return only to this host. A real engine run must never
        // start, even if an unrelated presentation change alters the action.
        let setup = SetupPresentation.make(coordinator: coordinator)
        guard setup.start.action == .addToQueue, setup.start.canStart else {
            return XCTFail("Expected the next card to be ready to queue")
        }
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(host.performKeyEquivalent(with: enter))
        let admissionDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while coordinator.sourceURL != nil && ContinuousClock.now < admissionDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .seconds(Motion.settleDuration + 0.3))
        let rows = coordinator.queuePresentation.rows
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first(where: \.isRunning)?.id, current)
        XCTAssertEqual(rows.first(where: \.isEditable)?.cardName, "Roll 02")
        XCTAssertNil(coordinator.sourceURL)
        XCTAssertEqual(coordinator.destinationURLs, [fixture.backup])
        let afterRunning = try XCTUnwrap(runningBounds.current())
        let afterSetup = try XCTUnwrap(setupBounds.current())
        XCTAssertEqual(priorRunning.minY, afterRunning.minY, accuracy: 1)
        XCTAssertEqual(priorRunning.minX, afterRunning.minX, accuracy: 1)
        XCTAssertEqual(priorSetup.minY, afterSetup.minY, accuracy: 1)
        XCTAssertEqual(priorSetup.minX, afterSetup.minX, accuracy: 1)
    }

    func testMacQueueJump() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let previousWindowFrame = UserDefaults.standard.object(forKey: "BitMatch.windowFrame")
        defer { UserDefaults.standard.set(previousWindowFrame, forKey: "BitMatch.windowFrame") }
        try fixture.seedActiveQueue(rowCount: 3)
        defer { fixture.endRunning() }
        let size = CGSize(width: 760, height: 480)
        let host = NSHostingView(rootView: ContentView(environment: fixture.environment)
            .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
            styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.orderOut(nil); window.close() }
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(600))
        let scrolls = Self.descendants(of: host).compactMap { $0 as? NSScrollView }
        let scroll = try XCTUnwrap(scrolls.max { $0.frame.height < $1.frame.height })
        let origin = scroll.contentView.bounds.minY
        func jump() async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
            XCTAssertTrue(host.performKeyEquivalent(with: event))
            try await Task.sleep(for: .milliseconds(600))
        }
        try await jump()
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, origin + 100)
        try await jump()
        XCTAssertEqual(scroll.contentView.bounds.minY, origin, accuracy: 1)
    }

    func testCaptureMacQueueHandoff() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedRunning()
        defer { fixture.endRunning() }
        let coordinator = fixture.sharedCoordinator
        coordinator.sourceURL = nil
        for index in 2...13 {
            let card = fixture.root.appendingPathComponent(String(format: "Roll %02d", index))
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
            try Data("clip".utf8).write(to: card.appendingPathComponent("clip.mov"))
            _ = try coordinator.enqueue(source: card, destinations: [fixture.backup, fixture.secondBackup],
                                        verificationMode: .standard)
        }
        await settle()
        try capture(ContentView(environment: fixture.environment), size: CGSize(width: 980, height: 900),
                    name: "mac-queue-dozen", expectedText: ["Roll 02", "Up next", "10 more queued", "Roll 13", "12 in queue", "42%"],
                    textOccurrences: ["Roll 06": 0])
    }

    func testCaptureProjectWithAnOldServerUpload() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture(seed: { try SnapshotFixture.saveProjectWithPausedServerUpload(in: $0) })
        defer { fixture.restoreGlobalPreferences() }
        fixture.sharedCoordinator.usesProjectWorkflow = true
        await settle()
        try capture(ContentView(environment: fixture.environment), size: CGSize(width: 980, height: 1400),
                    name: "mac-project-old-server-upload",
                    expectedText: ["Server upload never finished", "count on them as a backup"],
                    textOccurrences: ["queue off-site": 0, "retry off-site": 0, "cancel off-site": 0,
                                      "off-site backup": 0])
    }

    func testCaptureMacWorkflowSnapshots() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        await settle()
        try capture(ContentView(environment: fixture.environment), size: CGSize(width: 680, height: 900), name: "mac-setup")
        try capture(TransferLibraryView(coordinator: fixture.sharedCoordinator, journal: fixture.journal),
                    size: CGSize(width: 680, height: 500), name: "mac-history-diagnostics")
        try capture(ScrollView { MasterReportView(coordinator: fixture.sharedCoordinator).padding() },
                    size: CGSize(width: 580, height: 480), name: "mac-master-report",
                    expectedText: ["Daily transfer report", "Choose a backup drive", "PDF", "JSON"])
        fixture.seedComparisonDifferences()
        await settle()
        try capture(ContentView(environment: fixture.environment), size: CGSize(width: 680, height: 900), name: "mac-comparison-differences",
                    expectedText: ["Folders differ", "Content differs"], expectedFilenames: ["clip.txt"])
        try capture(ContentView(environment: fixture.environment), size: CGSize(width: 1_180, height: 700),
                    name: "mac-comparison-wide",
                    expectedText: ["Folders differ", "Content differs", "Compare with"], expectedFilenames: ["clip.txt"])

        let finished = try SnapshotFixture()
        defer { finished.restoreGlobalPreferences() }
        try finished.seedCompletion()
        try await finished.assertCompletionRoute()
        await settle()
        try capture(ContentView(environment: finished.environment), size: CGSize(width: 680, height: 900), name: "mac-completion-workbench")
        try capture(ContentView(environment: finished.environment), size: CGSize(width: 760, height: 480),
                    name: "mac-completion-short", expectedText: ["Safe to erase", "CameraCard", "Backups"])
        let recordID = try XCTUnwrap(finished.sharedCoordinator.outcomeRecord?.id)
        try capture(TransferLibraryView(coordinator: finished.sharedCoordinator, journal: finished.journal, initialRecordID: recordID),
                    size: CGSize(width: 680, height: 900), name: "mac-completion", expectedText: ["Verified at transfer", "Verification"],
                        textOccurrences: ["Safe to erase": 0])

        let running = try SnapshotFixture()
        defer { running.restoreGlobalPreferences() }
        try running.seedRunning()
        try running.assertRunningRoute()
        await settle()
        try capture(ContentView(environment: running.environment), size: CGSize(width: 680, height: 900), name: "mac-progress-workbench")
        for (name, width) in [("mac-progress", 680.0), ("mac-progress-wide", 1_100.0)] {
            try capture(ScrollView {
                ProgressScreen(presentation: TransferProgressPresentation.make(coordinator: running.sharedCoordinator),
                    actions: ProgressActions(pause: {}, resume: {}, cancel: {}), confirmingCancel: .constant(false)).padding()
            }, size: CGSize(width: width, height: 900), name: name, expectedText: ["Copying", "Current file", "Pause", "Cancel"])
        }
        running.endRunning()
    }

    /// Opt-in live layout probe for issue #98. Uses the normal Mac workbench
    /// and queue, with synthetic progress and scratch journal records.
    func testProbeActiveQueueLayout() async throws {
        guard ProcessInfo.processInfo.environment["BITMATCH_ISSUE98_LAYOUT_PROBE"] == "1" else {
            throw XCTSkip("Set BITMATCH_ISSUE98_LAYOUT_PROBE=1 to measure live queue layout")
        }
        let previousFrame = UserDefaults.standard.object(forKey: "BitMatch.windowFrame")
        defer { UserDefaults.standard.set(previousFrame, forKey: "BitMatch.windowFrame") }
        let clock = ContinuousClock()
        for rowCount in [1, 8, 9, 29] {
            let fixture = try SnapshotFixture()
            defer { fixture.restoreGlobalPreferences() }
            try fixture.seedActiveQueue(rowCount: rowCount)
            defer { fixture.endRunning() }
            for width in [580.0, 820.0, 1_100.0] {
                let frame = CGRect(x: 0, y: 0, width: width, height: 680)
                let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable],
                    backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: ContentView(environment: fixture.environment))
                window.contentView = host
                defer { window.orderOut(nil); window.close() }
                window.orderFront(nil)
                try await Task.sleep(for: .milliseconds(250))
                var intervals: [Double] = []
                var layoutIntervals: [Double] = []
                for tick in 0..<30 {
                    let started = clock.now
                    fixture.sharedCoordinator.progress = OperationProgress(
                        overallProgress: Double(tick + 1) / 32,
                        currentFile: tick.isMultiple(of: 2)
                            ? "DCIM/clip.mov"
                            : "AUX/REEL_2026_12_06_SEQUENCE_012/CLIP_042_CAMERA_A.MXF",
                        filesProcessed: tick, totalFiles: 32,
                        currentStage: .copying, speed: Double(60_000_000 + tick * 100_000))
                    window.layoutIfNeeded()
                    host.layoutSubtreeIfNeeded()
                    let layout = started.duration(to: clock.now).components
                    layoutIntervals.append(Double(layout.seconds) * 1_000 + Double(layout.attoseconds) / 1e15)
                    try await Task.sleep(for: .milliseconds(40))
                    let elapsed = started.duration(to: clock.now).components
                    intervals.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
                }
                let ordered = intervals.sorted()
                let longestTick = try XCTUnwrap(ordered.last)
                let longestLayout = try XCTUnwrap(layoutIntervals.max())
                print("ISSUE98 rows=\(rowCount) width=\(Int(host.bounds.width)) samples=\(ordered.count) median_ms=\(ordered[ordered.count / 2]) max_ms=\(longestTick) max_sync_layout_ms=\(longestLayout)")
            }
        }
    }

    /// Issue #98, second report: seven cards, the running row expanded, a
    /// short window, and the page scrolled while progress publishes. Before
    /// the fix one layout pass at a 952-point-wide window never returned.
    func testProbeExpandedRunningRowWhileScrolling() async throws {
        guard ProcessInfo.processInfo.environment["BITMATCH_ISSUE98_LAYOUT_PROBE"] == "1" else {
            throw XCTSkip("Set BITMATCH_ISSUE98_LAYOUT_PROBE=1 to measure live queue layout")
        }
        // A layout pass that never returns cannot fail an assertion, so a
        // watchdog reports the stuck tick and ends the process.
        let watchdog = Issue98Watchdog(limit: 20)
        watchdog.start()
        defer { watchdog.stop() }
        let requested = ProcessInfo.processInfo.environment["BITMATCH_ISSUE98_WIDTHS"]?
            .split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
        let widths: [CGFloat] = requested ?? [580, 640, 700, 760, 820, 900, 952, 1_100]
        // Nine or more rows move the queue into its own scroll view and lazy
        // stack inside the page's scroll view.
        let rowCount = ProcessInfo.processInfo.environment["BITMATCH_ISSUE98_ROWS"].flatMap { Int($0) } ?? 7
        let clock = ContinuousClock()
        for width in widths {
            let size = CGSize(width: width, height: 420)
            let fixture = try SnapshotFixture()
            defer { fixture.restoreGlobalPreferences() }
            try fixture.seedActiveQueue(rowCount: rowCount)
            defer { fixture.endRunning() }
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let runningID = try XCTUnwrap(fixture.sharedCoordinator.queuePresentation.rows.first(where: \.isRunning)?.id)
            let host = NSHostingView(rootView: Issue98QueuePage(coordinator: fixture.sharedCoordinator, expandedID: runningID))
            window.contentView = host
            defer { window.orderOut(nil); window.close() }
            watchdog.beat("width=\(Int(width)) opening")
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(400))
            let scrollViews = Self.descendants(of: host).compactMap { $0 as? NSScrollView }
            let scroll = scrollViews.max { $0.frame.height < $1.frame.height }
            let documentHeight = scroll?.documentView?.frame.height ?? 0
            let visibleHeight = scroll?.contentView.bounds.height ?? 0
            XCTAssertGreaterThan(documentHeight, visibleHeight, "The page must scroll for this probe")
            var longest = 0.0
            var total = 0.0
            for tick in 0..<120 {
                let started = clock.now
                watchdog.beat("width=\(Int(width)) tick=\(tick)")
                if let scroll, documentHeight > visibleHeight {
                    let span = documentHeight - visibleHeight
                    let phase = Double(tick % 40) / 39
                    let y = span * (tick / 40 % 2 == 0 ? phase : 1 - phase)
                    scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
                // The queue's own scroll view, when it has one, moves at a
                // different rate so the two offsets do not stay in step.
                for inner in scrollViews where inner !== scroll {
                    let span = max(0, (inner.documentView?.frame.height ?? 0) - inner.contentView.bounds.height)
                    let phase = Double(tick % 28) / 27
                    inner.contentView.scroll(to: CGPoint(x: 0, y: span * (tick / 28 % 2 == 0 ? 1 - phase : phase)))
                    inner.reflectScrolledClipView(inner.contentView)
                }
                fixture.sharedCoordinator.progress = OperationProgress(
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
                // Real progress also keeps each drive's rate timeline alive
                // while the expanded row is scrolled through the viewport.
                let now = ProcessInfo.processInfo.systemUptime
                let sample = DestinationIOProgress(
                    writtenBytes: Int64(tick + 1) * 1_000_000, readbackBytes: Int64(tick) * 500_000,
                    writeBytesPerSecond: Double(90_000_000 + tick * 500_000), readbackBytesPerSecond: 85_000_000,
                    writeRateWindowStartUptime: now - 0.1, readbackRateWindowStartUptime: now - 0.1,
                    lastWriteUptime: now, lastReadbackUptime: now)
                fixture.sharedCoordinator.liveProgress.ioProgress = .init(sequence: UInt64(tick + 1),
                                                                          destinations: [sample, sample])
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
                let elapsed = started.duration(to: clock.now).components
                let ms = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
                longest = max(longest, ms)
                total += ms
            }
            print("ISSUE98_SCROLL result rows=\(rowCount) scrollViews=\(scrollViews.count) size=\(Int(width))x420 document=\(Int(documentHeight)) ticks=120 max_ms=\(Int(longest)) total_ms=\(Int(total))")
            XCTAssertLessThan(longest, 2_000, "A progress tick while scrolling took \(Int(longest)) ms at width \(Int(width))")
        }
    }

    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    /// Exercise the width breakpoints while the live row changes phase.
    func testProbeActiveQueueResizeAndPhaseChange() async throws {
        guard ProcessInfo.processInfo.environment["BITMATCH_ISSUE98_LAYOUT_PROBE"] == "1" else {
            throw XCTSkip("Set BITMATCH_ISSUE98_LAYOUT_PROBE=1 to measure live queue layout")
        }
        let previousFrame = UserDefaults.standard.object(forKey: "BitMatch.windowFrame")
        defer { UserDefaults.standard.set(previousFrame, forKey: "BitMatch.windowFrame") }
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedActiveQueue(rowCount: 29)
        defer { fixture.endRunning() }
        fixture.sharedCoordinator.sourceURL = nil
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 680),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ContentView(environment: fixture.environment))
        window.contentView = host
        defer { window.orderOut(nil); window.close() }
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(250))
        let clock = ContinuousClock()
        var longest = Duration.zero
        let widths: [CGFloat] = [580, 820, 1_100]
        let stages: [ProgressStage] = [.copying, .verifying, .generating]
        for (index, stage) in stages.enumerated() {
            for tick in 0..<10 {
                let start = clock.now
                window.setContentSize(CGSize(width: widths[tick % widths.count], height: 680))
                fixture.sharedCoordinator.progress = OperationProgress(
                    overallProgress: Double(index * 10 + tick + 1) / 32,
                    currentFile: "ROLL_029/Camera_A_2026_12_06_Clip_\(tick).mxf",
                    filesProcessed: index * 10 + tick, totalFiles: 32,
                    currentStage: stage, speed: 80_000_000)
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(40))
                longest = max(longest, start.duration(to: clock.now))
            }
        }
        print("ISSUE98 resize_and_phase rows=29 samples=30 max_interval=\(longest)")
    }

    func testCaptureMenuBarTransferStates() throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let progress = OperationProgress(overallProgress: 0.42, currentFile: "clip.mov",
            filesProcessed: 84, totalFiles: 200, currentStage: .copying,
            speed: 92_000_000, elapsedTime: 120, averageSpeed: 92_000_000, peakSpeed: nil,
            bytesProcessed: nil, totalBytes: nil,
            perDestinationTotals: [100, 100], perDestinationCompleted: [45, 39])

        func render(_ name: String, state: OperationState, waiting: Bool = false, expected: [String]) throws {
            let live = TransferProgressPresentation.make(
                state: state, isRunning: true, progress: progress,
                waitingForProgress: waiting, sourceName: "A014 · Camera A",
                destinations: [fixture.backup, fixture.secondBackup], speed: "92 MB/s",
                timeRemaining: "6 min", elapsed: "2 min", issueCount: 0, device: .mac(isLaptop: false))
            XCTAssertEqual(live.sourceName, "A014 · Camera A")
            try capture(MenuBarTransferStatus(presentation: live)
                .padding(16).frame(maxHeight: .infinity, alignment: .top),
                size: CGSize(width: 320, height: 300), name: "mac-menu-\(name)",
                expectedText: ["A014", "Camera", "BackupDrive", "SecondBackup"] + expected,
                textOccurrences: ["Safe to erase": 0, "left to copy": name == "copying" ? 1 : 0])
        }
        try render("copying", state: .copying, expected: ["42%", "92 MB/s", "6 min"])
        try render("waiting", state: .copying, waiting: true, expected: ["Waiting for progress", "30 seconds", "connected"])
        try render("paused", state: .paused(.init(pausedAt: Date(), currentFile: nil, filesProcessed: 84,
            totalFiles: 200, bytesProcessed: 9, reason: .lowBattery)), expected: ["Paused", "Connect power"])
    }

    func testCaptureWelcomePanel() throws {
        try requireCaptureConfiguration()
        try capture(WelcomeView(starOnGitHub: {}, getIOSAlpha: {}, joinDiscussion: {}, close: {}),
                    size: WelcomeView.size, name: "mac-welcome",
                    expectedText: ["Welcome to BitMatch", "Choose a card", "Pick your backups", "Copy and verify",
                                   "iPhone and iPad", "ParaShoot", "Star on GitHub", "Join the discussion",
                                   "your day on set", "Get Started"])
    }

    func testCaptureHistorySearchStates() throws {
        try requireCaptureConfiguration()
        for width in [580.0, 1_100.0] {
            for state in TransferHistorySearchPlaceholder.allCases {
                let expected = state == .failed ? ["Search", "finish", "Try again"]
                    : [state.title.replacingOccurrences(of: "…", with: "")] + (state == .noMatches ? ["Clear search"] : [])
                try capture(TransferHistorySearchPlaceholderView(state: state, clearSearch: {}),
                            size: CGSize(width: width, height: 500),
                            name: "mac-history-search-\(state)-\(Int(width))", expectedText: expected)
            }
        }
    }

    func testCaptureInterruptedReceipt() throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        let coordinator = fixture.sharedCoordinator
        let id = try coordinator.enqueue(source: fixture.source,
            destinations: [fixture.backup, fixture.secondBackup], verificationMode: .standard)
        try fixture.journal.markRunning(id: id)
        try fixture.journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        try fixture.journal.interrupt(id: id, summary: "Interrupted while verifying. Reconnect the original folders and retry.", results: [])
        try capture(ScrollView {
            TransferQueueSection(coordinator: coordinator, initiallyExpandedIDs: [id]).padding()
        }, size: CGSize(width: 580, height: 800), name: "mac-unreviewed",
           expectedText: ["Keep the card", "Mark reviewed", "Retry"], textOccurrences: ["Safe to erase": 0])
        coordinator.reviewQueuedTransfer(id)
        XCTAssertEqual(coordinator.queuePresentation.rows.first?.safetyState, .interrupted)
        try capture(ScrollView {
            TransferQueueSection(coordinator: coordinator, initiallyExpandedIDs: [id]).padding()
        }, size: CGSize(width: 760, height: 900), name: "mac-interrupted",
           expectedText: ["Keep the card", "Retry"], textOccurrences: ["Safe to erase": 0, "Mark reviewed": 0, "Review": 1])
        try capture(TransferLibraryView(coordinator: coordinator, journal: fixture.journal, initialRecordID: id),
                    size: CGSize(width: 760, height: 640), name: "mac-interrupted-history",
                    expectedText: ["Interrupted", "Do not erase", "Verification", "No results", "Reconnect"],
                    textOccurrences: ["Safe to erase": 0, "0/0": 0])
    }

    func testCaptureExpandedReceipt() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedCompletion()
        try await fixture.assertCompletionRoute()
        let coordinator = fixture.sharedCoordinator
        let id = try XCTUnwrap(coordinator.outcomeRecord?.id)
        let width = 780.0
        let content = ScrollView {
            TransferQueueSection(coordinator: coordinator, initiallyExpandedIDs: [id])
                .padding()
        }
        try capture(content, size: CGSize(width: width, height: 850),
            name: "receipt-\(Int(width))", expectedText: ["Safe to erase", "BackupDrive", "SecondBackup", "Copy Summary", "Export Report", "Clear finished"])
        try capture(content.environment(\.dynamicTypeSize, .accessibility2),
            size: CGSize(width: width, height: 1450), name: "receipt-large-\(Int(width))")
    }

    func testCaptureVerifiedSelectedFilesWithoutMetadataWarnings() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let id = try fixture.seedSelectedFileCompletion()
        for width in [580.0, 1100.0] {
            try capture(TransferQueueSection(coordinator: fixture.sharedCoordinator, initiallyExpandedIDs: [id]).padding()
                .frame(maxHeight: .infinity, alignment: .top), size: CGSize(width: width, height: 650),
                name: "mac-selected-files-verified-\(Int(width))", expectedText: ["Selected files verified", "Keep the card", "1 file verified on 2 destinations"],
                textOccurrences: ["needs attention": 0, "excluded": 0, "retry": 0])
        }
    }

    func testCaptureAppleDoubleControls() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        fixture.seedSetup()
        let coordinator = fixture.sharedCoordinator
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
        try capture(ContentView(environment: fixture.environment), size: CGSize(width: 580, height: 1_000),
            name: "mac-selected-source-count-580", expectedText: ["2 files"],
            textOccurrences: ["3 files": 0, "excluded": 0])
        try capture(Form { Section(SettingsText.hiddenFiles) { AppleDoubleSelectionView(review: review) } }.formStyle(.grouped), size: CGSize(width: 580, height: 260), name: "mac-appledouble-settings")
    }

    func testCaptureImportedBackupLibrary() throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        let size = CGSize(width: 525, height: 560)
        let name = "mac-import"
        let history = TransferLibraryView(coordinator: fixture.sharedCoordinator, journal: fixture.journal)
        try capture(history, size: size, name: name + "-entry",
                    expectedText: ["History from a backup", "Export diagnostics"])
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
        let view = ImportedBackupView(coordinator: fixture.sharedCoordinator, journal: fixture.journal.fileURL)
        try capture(view, size: size, name: name, expectedText: ["Choose backup folder", "Check recorded files"])
    }

    func testCaptureBackupHistoryTools() throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture()
        defer { fixture.restoreGlobalPreferences() }
        try fixture.seedCompletion()
        let record = try XCTUnwrap(fixture.journal.records.first)
        let view = BackupHistoryView(coordinator: fixture.sharedCoordinator, tool: .init(record: record, sound: false),
                                     journal: fixture.journal.fileURL)
        try capture(view, size: CGSize(width: 520, height: 575), name: "mac-recovery",
                    expectedText: ["Check recorded files", "separate drive"])
    }

    func testCaptureHistoryRepairAndArchive() async throws {
        try requireCaptureConfiguration()
        let fixture = try SnapshotFixture(damagedResults: true)
        defer { fixture.restoreGlobalPreferences() }
        let plan = try XCTUnwrap(fixture.journal.repairPlan)
        let original = try Data(contentsOf: fixture.journal.fileURL)
        let screen = TransferLibraryView(coordinator: fixture.sharedCoordinator, journal: fixture.journal)
        try capture(screen, size: CGSize(width: 380, height: 320), name: "mac-history-repair",
                    expectedText: ["Review recovery", "Keep the cards"])
        XCTAssertEqual(try Data(contentsOf: fixture.journal.fileURL), original)
        await fixture.journal.repairUnreadableResults(plan)
        XCTAssertFalse(fixture.journal.historyAvailable)
        XCTAssertNil(fixture.journal.repairPlan)
        try capture(screen, size: CGSize(width: 380, height: 320), name: "mac-history-archived",
                    expectedText: ["Original History archived", "reopen"])
        let rows = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: fixture.journal.fileURL))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.state, .interrupted)
        XCTAssertTrue(rows.first?.results.isEmpty == true)
    }

    func testCaptureUnreadableSavedEvidence() throws {
        try requireCaptureConfiguration()
        let url = URL(fileURLWithPath: "/fixture/Shuttle")
        let left = CompareFolderSlot.make(url: url, infoURL: url, fileCount: 3, totalSize: 1024, isFetching: false)
        let right = CompareFolderSlot.make(url: nil, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: false)
        let presentation = ComparePresentation.make(left: left, right: right,
            savedAvailability: .unreadable(message: SavedChecksumCheck.CheckError.unsupportedEvidence.localizedDescription),
            mode: .standard, isRunning: false, progress: nil, stats: nil, end: nil)
        for width in [580.0, 1000.0] {
            try capture(CompareScreen(presentation: presentation, checkAgainst: .constant(.anotherFolder),
                verificationMode: .constant(.standard), advancedExpanded: .constant(false),
                actions: CompareActions(pickLeft: {}, pickRight: {}, clearLeft: {}, clearRight: {}, compare: {}, cancel: {})).padding(),
                size: CGSize(width: width, height: 1000), name: "mac-unreadable-evidence-\(Int(width))")
        }
    }

    /// Seeded actual Check screen, not a transfer or an interactive picker test.
    func testCaptureClassicMHLCheck() throws {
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
            for width in [580.0, 1100.0] {
                try capture(CompareScreen(presentation: presentation, checkAgainst: .constant(.savedChecksums),
                    verificationMode: .constant(.standard), advancedExpanded: .constant(false),
                    actions: CompareActions(pickLeft: {}, pickRight: {}, clearLeft: {}, clearRight: {}, compare: {}, cancel: {})).padding(),
                    size: CGSize(width: width, height: 1150),
                    name: "mac-classic-mhl-\(differences ? "differences" : "intact")-\(Int(width))",
                    expectedText: [differences ? "found differences" : "matches recorded checksums",
                        "classic MHL", "authenticity were not verified", "Records used", "Check again"],
                    expectedFilenames: differences ? ["added.txt", "sidecar.xml", "clip-2.mov"] : ["added.txt"],
                    textOccurrences: ["classic-md5-sha1.mhl": 0, "hash mismatch": 0,
                        "changed, 1 missing": differences ? 1 : 0, "1 new file": 1])
            }
        }
    }

    func testCaptureReadableTransferProgress() throws {
        try requireCaptureConfiguration()
        let update = OperationProgress(overallProgress: 0.42, currentFile: "DCIM/A001_C025_1212B5.mov",
            filesProcessed: 12_345, totalFiles: 28_000, currentStage: .copying,
            speed: nil, elapsedTime: 540, averageSpeed: nil, peakSpeed: nil,
            bytesProcessed: nil, totalBytes: nil, perDestinationTotals: [14_000, 14_000],
            perDestinationCompleted: [6_200, 6_145])
        let presentation = TransferProgressPresentation.make(state: .inProgress, isRunning: true,
            progress: update, sourceName: "Camera A.002",
            destinations: ["North", "South"].map { URL(fileURLWithPath: "/fixture/\($0)/Backup") },
            destinationNames: ["Shuttle", "Shuttle"], speed: "128 MB/s",
            timeRemaining: "12 min 34 sec", elapsed: "9 min", issueCount: 0, device: .mac(isLaptop: false))
        for width in [380.0, 760.0] {
            try capture(ProgressScreen(presentation: presentation,
                actions: ProgressActions(pause: {}, resume: {}, cancel: {}),
                confirmingCancel: .constant(false)).padding().frame(maxHeight: .infinity, alignment: .top),
                size: CGSize(width: width, height: 620), name: "mac-progress-\(Int(width))",
                expectedText: ["Camera A.002", "Backup 1", "Backup 2", "128 MB/s", "12 min 34 sec",
                               update.totalFiles.formatted(), "Pause", "Cancel"])
        }
        let waiting = TransferProgressPresentation.make(state: .inProgress, isRunning: true,
            progress: update, waitingForProgress: true, sourceName: "Camera A.002",
            destinations: [], speed: "128 MB/s", timeRemaining: "12 min 34 sec",
            elapsed: "9 min", issueCount: 0, device: .mac(isLaptop: false))
        try capture(ProgressScreen(presentation: waiting,
            actions: ProgressActions(pause: {}, resume: {}, cancel: {}),
            confirmingCancel: .constant(false)).padding().frame(maxHeight: .infinity, alignment: .top),
            size: CGSize(width: 380, height: 620), name: "mac-progress-waiting",
            expectedText: ["No progress", "30 seconds", "Pause", "Cancel"],
            textOccurrences: ["Time left": 0, "128 MB/s": 0])
    }

    /// Actual shared progress content. The ASC MHL stage status must not be
    /// repeated as a pretend current filename beneath the explanation.
    /// Plant: remove phaseDetail's Text from ProgressScreen; OCR must fail.
    func testCaptureMHLProgressExplanation() throws {
        try requireCaptureConfiguration()
        let update = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 1_024,
            totalBytes: 4_096, filesProcessed: 1, totalFiles: 3, published: false))
        let presentation = TransferProgressPresentation.make(state: .inProgress,
            isRunning: true, progress: update, sourceName: "CameraCard",
            destinations: [URL(fileURLWithPath: "/fixture/Backup A"), URL(fileURLWithPath: "/fixture/Backup B")],
            destinationNames: ["Backup A", "Backup B"], speed: nil, timeRemaining: nil,
            elapsed: "2 min", issueCount: 0, device: .mac(isLaptop: false))
        for width in [580.0, 1_100.0] {
            try capture(ScrollView {
                ProgressScreen(presentation: presentation,
                    actions: ProgressActions(pause: {}, resume: {}, cancel: {}),
                    confirmingCancel: .constant(false)).padding()
            }, size: CGSize(width: width, height: 600), name: "mac-mhl-progress-\(Int(width))",
                expectedText: ["Creating ASC MHL for CameraCard", "Cancel", "Checking destination media", "saving handoff records",
                    "Keep source media intact", "Backup A", "Backup B", "elapsed"],
                textOccurrences: ["Checking destination media": 1, "Current file": 0])
        }
    }

    /// OCR is restricted to the actual source/destination boxes. The summary
    /// below repeats these names and must not hide truncation in the composer.
    /// Plant: lower the composer breakpoint to 600; CameraCard truncates.
    func testCaptureReadableSetupComposer() throws {
        try requireCaptureConfiguration()
        let source = URL(fileURLWithPath: "/Volumes/CameraCard")
        let backups = ["Backup A", "Backup B"].map { URL(fileURLWithPath: "/Volumes/\($0)/Offload") }
        let actions = SetupLocationsActions(pickSource: {}, clearSource: {}, addAnotherCard: { nil },
            chooseConnectedSource: { _ in }, chooseFolderOnSource: { _ in },
            chooseConnectedBackup: { _ in }, chooseFolderOnBackup: { _ in },
            editStagedCard: { _ in false }, cancelEdit: {}, moveStagedCard: { _, _ in },
            removeStagedCard: { _ in }, pickBackups: {}, removeBackup: { _ in })
        for width in [580.0, 680.0, 820.0, 1_100.0] {
            let bounds = ComposerCaptureBounds()
            let presentation = SetupLocationsPresentation.make(sourceURL: source,
                sourceFileCount: 12, sourceBytes: 4_096, isAnalysingSource: false,
                cameraName: "Camera", destinationURLs: backups,
                capacity: { _ in .init(availableBytes: 50_000_000_000, totalBytes: 100_000_000_000) },
                isOperationInProgress: false, nextStep: nil,
                layout: AdaptiveNavigationPolicy.presentation(for: width))
            try capture(ScrollView {
                SetupLocationsView(presentation: presentation, actions: actions,
                    verificationMode: .constant(.standard), connectedSources: [],
                    connectedDestinations: [], editingID: nil, stacksVertically: false,
                    advanced: AnyView(EmptyView())).padding()
            }
            .coordinateSpace(name: QueueFlightSpace.name)
            .onPreferenceChange(ComposerFrameKey.self, perform: bounds.update),
                size: CGSize(width: width, height: 800), name: "mac-readable-composer-\(Int(width))",
                expectedComposerText: ["CameraCard", "Backup A", "Backup B"], composerBounds: bounds)
        }
    }

    /// Full source names must remain readable inside the composer, not only
    /// in its repeated summary or accessibility label. Unicode stays unchanged.
    /// Plant: restore Text(source.title).lineLimit(1); OCR loses name tokens.
    func testCaptureAccessibleSourceNames() throws {
        try requireCaptureConfiguration()
        let actions = SetupLocationsActions(pickSource: {}, clearSource: {}, addAnotherCard: { nil },
            chooseConnectedSource: { _ in }, chooseFolderOnSource: { _ in },
            chooseConnectedBackup: { _ in }, chooseFolderOnBackup: { _ in },
            editStagedCard: { _ in false }, cancelEdit: {}, moveStagedCard: { _, _ in },
            removeStagedCard: { _ in }, pickBackups: {}, removeBackup: { _ in })
        let names = ["Camera Card Montréal 東京 Day 05 Finale 099",
                     "Camera Card Remote Location Night Interior Scene 42 Finale 099"]
        for (index, title) in names.enumerated() {
            for width in [580.0, 1_100.0] {
                for typeSize in [DynamicTypeSize.accessibility2] {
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
                    try capture(ScrollView {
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
                        name: "mac-accessible-source-\(index)-\(Int(width))-\(typeSize)",
                        expectedComposerText: index == 0
                            ? ["Camera", "Card", "Day", "05", "Finale", "099"]
                            : ["Camera", "Remote", "Location", "Night", "Interior", "Scene", "42", "Finale", "099"],
                        composerBounds: composer)
                    let frames = controls.frames
                    XCTAssertEqual(Set(frames.keys), [.choose, .remove, .subfolder])
                    for frame in frames.values {
                        // Mac retains native compact button sizes. The iOS
                        // counterpart requires a 44-point minimum touch target.
                        XCTAssertGreaterThan(frame.width, 0)
                        XCTAssertGreaterThan(frame.height, 0)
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

    func testCaptureTransferDetails() throws {
        try requireCaptureConfiguration()
        let prefs = ReportPrefs(notes: "Card 01 · backups to Alex.\nKeep the source until both drives are checked.", operatorName: "Alex Morgan")
        try capture(TransferDetailsSection(prefs: .constant(prefs), isExpanded: true).padding(),
                    size: CGSize(width: 580, height: 340), name: "mac-transfer-details")
    }

    func testCaptureRecoveryDetails() throws {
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
            destinationPath: fixture.secondBackup.appendingPathComponent("b.mov").path)]
        try capture(TransferRecoveryDetails(record: retry, history: [retry, previous])
            .padding().frame(maxWidth: .infinity, alignment: .leading),
            size: CGSize(width: 620, height: 430), name: "mac-recovery-details")

        // Same-named backup folders with contradictory saved results.
        let folders = [fixture.backup, fixture.secondBackup].map { $0.appendingPathComponent("Shoot") }
        retry.runDestinationURLs = folders
        retry.results = folders.enumerated().map { index, folder in
            ResultRow(path: "a.mov", status: ResultOutcome.verified.statusText, size: 1,
                checksum: index == 0 ? "abc" : "def", destination: "Shoot",
                destinationPath: folder.appendingPathComponent("a.mov").path)
        }
        for width in [430.0, 620.0] {
            try capture(TransferRecoveryDetails(record: retry, history: [retry, previous])
                .padding().frame(maxHeight: .infinity, alignment: .top),
                size: CGSize(width: width, height: 520), name: "mac-recovery-conflict-\(Int(width))",
                expectedText: ["Backup 1", "Backup 2", "Conflicting results", "unverified", "pending count"])
        }
    }

    private func settle() async {
        for _ in 0..<8 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    /// Presentation fixture only: retained legacy wording must not turn a
    /// known Quick attempt into verified recovery counts.
    func testCaptureQuickRecoverySummaries() throws {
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
        for width in [580.0, 1_100.0] {
            try capture(TransferRecoveryDetails(record: record, history: [record]).padding()
                .frame(maxHeight: .infinity, alignment: .top),
                size: CGSize(width: width, height: 360), name: "mac-quick-recovery-\(Int(width))",
                expectedText: ["0 reused", "0 copied", "1 copied, unverified"])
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

    private func capture<V: View>(_ view: V, size: CGSize, name: String,
                                 expectedText: [String] = [], expectedFilenames: [String] = [], textOccurrences: [String: Int] = [:],
                                 expectedComposerText: [String] = [], composerBounds: ComposerCaptureBounds? = nil) throws {
        // ContentView saves its measured frame in the app's standard defaults.
        // A capture must leave the user's original window preference intact.
        let previousWindowFrame = UserDefaults.standard.object(forKey: "BitMatch.windowFrame")
        defer {
            if let previousWindowFrame {
                UserDefaults.standard.set(previousWindowFrame, forKey: "BitMatch.windowFrame")
            } else {
                UserDefaults.standard.removeObject(forKey: "BitMatch.windowFrame")
            }
        }
        let hostingView = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark).transaction { $0.disablesAnimations = true })
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: true
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = .windowBackgroundColor
        window.contentView = hostingView
        hostingView.frame = CGRect(origin: .zero, size: size)
        defer {
            window.orderOut(nil)
            window.close()
        }
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        let bitmap = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds)
        guard let bitmap else { throw SnapshotError.couldNotCreateBitmap(name) }
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotError.couldNotEncodePNG(name)
        }
        if !expectedText.isEmpty || !expectedFilenames.isEmpty || !textOccurrences.isEmpty {
            let cgImage = try XCTUnwrap(bitmap.cgImage)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: cgImage).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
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
        try attachAndOptionallyWrite(data: data, name: name)
        if !expectedComposerText.isEmpty {
            let frame = try XCTUnwrap(composerBounds?.current(), "Composer geometry was not reported")
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThan(frame.height, 0)
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame), "Composer must fit in its capture")
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.regionOfInterest = CGRect(x: frame.minX / size.width,
                y: 1 - frame.maxY / size.height, width: frame.width / size.width, height: frame.height / size.height)
            try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
            for expected in expectedComposerText {
                XCTAssertTrue(text.contains(expected.lowercased()), "\(name) composer did not render \(expected). Recognized: \(text)")
            }
        }
    }

    private func attachAndOptionallyWrite(data: Data, name: String) throws {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        guard let directory = outputDirectoryURL() else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
    }

    private func outputDirectoryURL() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let path = environment["BITMATCH_WORKFLOW_SNAPSHOT_OUTPUT_DIR"]
            ?? environment["TEST_RUNNER_BITMATCH_WORKFLOW_SNAPSHOT_OUTPUT_DIR"]
        return path.map { URL(fileURLWithPath: $0, isDirectory: true) }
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

/// The Mac page around the queue, reduced to what issue #98 involves: the
/// outer scroll view, its padding, and the row-frame preference written back
/// into state as `ContentView` does. The running row starts expanded.
private struct Issue98QueuePage: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let expandedID: UUID
    @State private var rowFrames: [UUID: CGRect] = [:]

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    TransferQueueSection(
                        coordinator: coordinator,
                        initiallyExpandedIDs: [expandedID],
                        ejectSource: { _ in nil }
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 20)
            .coordinateSpace(name: QueueFlightSpace.name)
            .onPreferenceChange(QueueRowFramesKey.self) { rowFrames = $0 }
        }
    }
}

@MainActor
private final class SnapshotFixture {
    let root: URL
    let source: URL
    let backup: URL
    let secondBackup: URL
    let journal: LocalTransferJournal
    let store: UserDefaultsPhotographerJobStore
    let sharedCoordinator: SharedAppCoordinator
    let environment: MacAppEnvironment
    private let isolatedDefaults: UserDefaults
    private let isolatedSuiteName: String

    init(damagedResults: Bool = false,
         seed: (UserDefaultsPhotographerJobStore) throws -> Void = { _ in }) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-workflow-snapshots-\(UUID().uuidString)", isDirectory: true)
        source = root.appendingPathComponent("CameraCard", isDirectory: true)
        backup = root.appendingPathComponent("BackupDrive", isDirectory: true)
        secondBackup = root.appendingPathComponent("SecondBackup", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondBackup, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("DCIM", isDirectory: true), withIntermediateDirectories: true)
        try Data("seeded clip".utf8).write(to: source.appendingPathComponent("DCIM/clip.txt"), options: .atomic)

        isolatedSuiteName = "BitMatch.WorkflowSnapshots.\(UUID().uuidString)"
        isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: isolatedSuiteName))
        isolatedDefaults.removePersistentDomain(forName: isolatedSuiteName)
        isolatedDefaults.set(ProjectWorkflow.photography.rawValue, forKey: PhotographerJobViewModel.lastWorkflowKey)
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
        let viewModel = PhotographerJobViewModel(
            store: store,
            remoteBackupCoordinator: UnavailableRemoteProjectCoordinator(store: store),
            workflowDefaults: isolatedDefaults
        )
        sharedCoordinator = SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            transferJournal: journal,
            photographerJobViewModel: viewModel,
            defaults: isolatedDefaults
        )
        environment = MacAppEnvironment.makeForTesting(coordinator: sharedCoordinator)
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
        sharedCoordinator.currentMode = .copyAndVerify
        sharedCoordinator.verificationMode = .standard
        sharedCoordinator.sourceURL = source
        sharedCoordinator.destinationURLs = [backup, secondBackup]
        sharedCoordinator.operationState = .notStarted
        sharedCoordinator.results = []
    }

    /// A copy in progress, for the shared progress screen (UI plan 4.9).
    /// It sets the running flags without starting the engine.
    func seedRunning() throws {
        sharedCoordinator.currentMode = .copyAndVerify
        sharedCoordinator.verificationMode = .standard
        sharedCoordinator.sourceURL = source
        sharedCoordinator.destinationURLs = [backup, secondBackup]
        sharedCoordinator.results = []
        let id = try sharedCoordinator.enqueue(source: source, destinations: [backup, secondBackup], verificationMode: .standard)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        let destinationFile = backup.appendingPathComponent("DCIM/clip.txt")
        try FileManager.default.createDirectory(at: destinationFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sourceBytes = try Data(contentsOf: source.appendingPathComponent("DCIM/clip.txt"))
        try Data(sourceBytes.prefix(9)).write(to: destinationFile)
        sharedCoordinator.isOperationInProgress = true
        sharedCoordinator.operationState = .inProgress
        sharedCoordinator.progress = OperationProgress(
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

    func seedActiveQueue(rowCount: Int) throws {
        seedSetup()
        for index in 1..<rowCount {
            let card = root.appendingPathComponent("Roll \(index) – Camera A")
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
            try Data("clip".utf8).write(to: card.appendingPathComponent("clip.mov"))
            let id = try sharedCoordinator.enqueue(source: card, destinations: [backup, secondBackup],
                verificationMode: .standard)
            if index.isMultiple(of: 2) {
                try journal.markRunning(id: id)
                try journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 4)
                let results = [backup, secondBackup].map { destination in
                    ResultRow(path: "clip.mov", status: ResultOutcome.verified.statusText,
                        size: 4, checksum: "synthetic-digest", destination: destination.lastPathComponent,
                        destinationPath: destination.appendingPathComponent(card.lastPathComponent)
                            .appendingPathComponent("clip.mov").path)
                }
                try journal.finish(id: id, results: results, summary: "Copied and verified", hadIssues: false, liveCheck: LiveCardCheck { _, _ in true })
            }
        }
        try seedRunning()
        let rows = sharedCoordinator.queuePresentation.rows
        XCTAssertEqual(rows.count, rowCount)
        XCTAssertEqual(rows.filter(\.isRunning).count, 1)
    }

    func endRunning() {
        sharedCoordinator.isOperationInProgress = false
        sharedCoordinator.progress = nil
        sharedCoordinator.operationState = .notStarted
    }

    func seedComparisonDifferences() {
        sharedCoordinator.currentMode = .compareFolders
        sharedCoordinator.verificationMode = .standard
        sharedCoordinator.leftURL = source
        sharedCoordinator.rightURL = backup
        sharedCoordinator.lastCompareStats = CompareStats(
            onlyInLeftCount: 1,
            onlyInRightCount: 1,
            commonCount: 2,
            mismatchedCount: 1,
            onlyInLeftPaths: ["DCIM/missing.txt"],
            onlyInRightPaths: ["DCIM/generated-index.json"],
            mismatchedPaths: ["DCIM/clip.txt"]
        )
        sharedCoordinator.operationState = .notStarted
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
        let id = try sharedCoordinator.enqueue(source: source, destinations: destinations,
            verificationMode: .standard, cameraSettings: settings)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        try journal.finish(id: id, results: rows,
            summary: "Selected files verified; 1 AppleDouble file intentionally excluded. Keep the source",
            hadIssues: true, expectedExclusionQueueQualification: .ordinaryTransfer,
            sourceFingerprint: "synthetic-source-fingerprint")
        sharedCoordinator.reviewQueuedTransfer(id)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(TransferOutcomePresentation.hasVerifiedSelectedFiles(record))
        return id
    }

    func seedCompletion() throws {
        sharedCoordinator.currentMode = .copyAndVerify
        sharedCoordinator.sourceURL = source
        sharedCoordinator.destinationURLs = [backup, secondBackup]
        sharedCoordinator.verificationMode = .standard
        sharedCoordinator.progress = OperationProgress(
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
        sharedCoordinator.results = rows
        let id = try sharedCoordinator.enqueue(source: source, destinations: [backup, secondBackup], verificationMode: .standard)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1], selectedSourceBytes: 11)
        try journal.finish(id: id, results: rows, summary: "Copied and verified 1 file to 2 destinations", hadIssues: false, liveCheck: LiveCardCheck { _, _ in true })
        sharedCoordinator.reviewQueuedTransfer(id)
    }

    func assertRunningRoute(file: StaticString = #filePath, line: UInt = #line) throws {
        let rows = sharedCoordinator.queuePresentation.rows
        XCTAssertEqual(rows.count, 1, file: file, line: line)
        let row = try XCTUnwrap(rows.first, file: file, line: line)
        XCTAssertTrue(row.isRunning, file: file, line: line)
        XCTAssertEqual(row.safetyState, .copying(progress: 42), file: file, line: line)
        XCTAssertNil(row.outcome, file: file, line: line)
        XCTAssertFalse(sharedCoordinator.showsOutcomeSummary, file: file, line: line)
        XCTAssertEqual(TransferProgressPresentation.make(coordinator: sharedCoordinator).phase, .copying, file: file, line: line)
        XCTAssertEqual(QueueAccessoryPresentation.make(queue: sharedCoordinator.queuePresentation).tone, .progress, file: file, line: line)
    }

    func assertCompletionRoute(file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !journal.pendingChecks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(journal.pendingChecks.isEmpty, file: file, line: line)
        let record = try XCTUnwrap(sharedCoordinator.outcomeRecord, file: file, line: line)
        XCTAssertEqual(record.plannedFileCounts, [1, 1], file: file, line: line)
        XCTAssertEqual(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record), true, file: file, line: line)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .safeToErase, file: file, line: line)
        XCTAssertTrue(sharedCoordinator.showsOutcomeSummary, file: file, line: line)
        XCTAssertEqual(sharedCoordinator.queuePresentation.rows.first?.outcome?.safetyState, .safeToErase, file: file, line: line)
    }

    func restoreGlobalPreferences() {
        isolatedDefaults.removePersistentDomain(forName: isolatedSuiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

private enum SnapshotError: LocalizedError {
    case couldNotCreateBitmap(String)
    case couldNotEncodePNG(String)

    var errorDescription: String? {
        switch self {
        case .couldNotCreateBitmap(let name): return "Could not create bitmap for \(name)"
        case .couldNotEncodePNG(let name): return "Could not encode PNG for \(name)"
        }
    }
}

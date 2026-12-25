// ComparePresentationTests.swift
// UI plan step 4.1: the Compare readiness and outcome rules shared by Mac,
// iPad and iPhone. Each test names the one-line production change ("Plant")
// that must turn it red.
import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

@MainActor
struct ComparePresentationTests {

    private static let base = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("bitmatch-compare-presentation", isDirectory: true)
    private static let card = base.appendingPathComponent("card", isDirectory: true)
    private static let backup = base.appendingPathComponent("backup", isDirectory: true)

    private static func loaded(_ url: URL) -> CompareFolderSlot {
        CompareFolderSlot.make(url: url, infoURL: url, fileCount: 3, totalSize: 30, isFetching: false)
    }

    private static let emptySlot = CompareFolderSlot.make(
        url: nil, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: false
    )

    private static let cleanStats = CompareStats(
        onlyInLeftCount: 0, onlyInRightCount: 0, commonCount: 3, mismatchedCount: 0
    )

    private func matched(_ folders: CoordinatorFolders) async throws -> SharedAppCoordinator {
        try Data("card".utf8).write(to: folders.primary.appendingPathComponent("A.ARW"))
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.currentMode = .compareFolders
        coordinator.leftURL = folders.source
        coordinator.rightURL = folders.primary
        coordinator.verificationMode = .standard
        await coordinator.compareFolders()
        let presentation = ComparePresentation.make(coordinator: coordinator)
        try #require(presentation.phase == .finished(.match))
        let checkedAt = try #require(presentation.checkedAt)
        #expect(presentation.checkedLine(now: checkedAt)?.hasPrefix("Checked at ") == true)
        #expect(presentation.checkedLine(now: checkedAt.addingTimeInterval(3 * 86_400))?.hasPrefix("Checked at ") == false)
        return coordinator
    }

    /// Another card with the same name takes the checked card's place, or the
    /// card is simply gone. Coming back to the app looks for that too.
    /// Plant: in `refreshSourceAvailability` or `appCameToFront`, drop
    /// `recheckCheckedFolders()`, or let `isStillThere` only look for the path.
    @Test(arguments: [true, false], [true, false])
    func aMatchGoesAwayWithTheCheckedCard(swapped: Bool, onReturn: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = try await matched(folders)
        func look() { if onReturn { coordinator.appCameToFront() } else { coordinator.refreshSourceAvailability() } }

        // Some other drive came or went.
        look()
        try await Task.sleep(for: .milliseconds(300))
        #expect(coordinator.lastCompareEnd == .completed)

        try FileManager.default.moveItem(at: folders.source, to: folders.root.appendingPathComponent("removed"))
        if swapped {
            try FileManager.default.createDirectory(at: folders.source, withIntermediateDirectories: true)
            try Data("other".utf8).write(to: folders.source.appendingPathComponent("A.ARW"))
        }
        look()
        #expect(await waitUntil(timeout: .seconds(5)) { coordinator.lastCompareEnd == nil })
        #expect(ComparePresentation.make(coordinator: coordinator).verdict == nil)
        #expect(coordinator.lastCompareStats == nil)
        #expect(coordinator.leftURL == folders.source)
    }

    /// The card is swapped or pulled after its last file was read, while the
    /// drive is too busy to answer. Plant: identify the folders only after the
    /// comparison, or drop `requireStillThere`.
    @Test(arguments: [true, false])
    func aCardThatLeavesAtTheEndOfACheckGetsNoResult(swapped: Bool) async throws {
        let folders = try CoordinatorFolders()
        let gate = DriveWorkerGate()
        defer { gate.release(); folders.cleanup() }
        try Data("card".utf8).write(to: folders.primary.appendingPathComponent("A.ARW"))
        let worker = DriveAccessWorker(maxConcurrent: 2, maxQueued: 8, useBlockingThreads: true)
        let source = folders.source
        let checksum = HookedChecksum {
            Task { try await worker.perform(mountKey: DriveAccessWorker.mountKey(for: source), jobKey: "hold") { gate.wait() } }
            _ = await waitUntil(timeout: .seconds(5)) { gate.didEnter }
        }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations(), checksum: checksum),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults, driveAccessWorker: worker)
        coordinator.currentMode = .compareFolders
        coordinator.leftURL = source
        coordinator.rightURL = folders.primary
        coordinator.verificationMode = .standard
        let check = Task { await coordinator.compareFolders() }
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter && worker.queuedCount == 1 })
        try FileManager.default.moveItem(at: source, to: folders.root.appendingPathComponent("removed"))
        if swapped {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("other".utf8).write(to: source.appendingPathComponent("A.ARW"))
        }
        gate.release()
        await check.value
        #expect(coordinator.lastCompareEnd == .failed(
            "“\(source.lastPathComponent)” was removed or replaced during the check. Check again."))
        #expect(coordinator.lastCompareStats == nil)
        #expect(coordinator.lastCheckedAt == nil)
        #expect(!coordinator.isOperationInProgress)
    }

    /// Plant: in `executeOperation`, drop `dropCheckResult(writingTo:)`.
    @Test(arguments: [true, false])
    func aTransferIntoACheckedFolderDropsItsResult(sameBackup: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = try await matched(folders)
        coordinator.switchMode(to: .copyAndVerify)
        coordinator.sourceURL = folders.source
        coordinator.destinationURLs = [sameBackup ? folders.primary : folders.secondary]
        try #require(await waitUntil(timeout: .seconds(10)) {
            coordinator.transferReadiness.isReady && !coordinator.isAnalysingSource
        })
        await coordinator.startOperation()
        try #require(!coordinator.transferJournal.records.isEmpty)
        #expect((coordinator.lastCompareEnd == nil) == sameBackup)
    }

    @Test func noFilesOrOnlyLinksCannotCompleteAsAVerifiedMatch() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.currentMode = .compareFolders
        coordinator.leftURL = folders.primary
        coordinator.rightURL = folders.secondary
        coordinator.verificationMode = .paranoid
        await coordinator.compareFolders()
        guard case .completed(let empty) = coordinator.operationState else {
            Issue.record("Empty comparison did not complete")
            return
        }
        #expect(!empty.success)
        #expect(empty.message == "Nothing to compare")
        #expect(coordinator.lastCompareStats?.comparedNothing == true)
        #expect(ComparePresentation.make(coordinator: coordinator).verdict?.tone == .notVerified)

        try FileManager.default.createSymbolicLink(
            at: folders.secondary.appendingPathComponent("alias"), withDestinationURL: folders.source)
        await coordinator.compareFolders()
        guard case .completed(let links) = coordinator.operationState else {
            Issue.record("Link comparison did not complete")
            return
        }
        #expect(!links.success)
        #expect(links.message.contains("1 item that could not be compared"))
        #expect(coordinator.lastCompareStats?.notComparedPaths == ["alias"])
        #expect(ComparePresentation.make(coordinator: coordinator).verdict?.title == "Some entries couldn’t be compared")
    }

    @Test func savedChecksumFailureNamesTheSelectedKindOfCheck() {
        let screen = ComparePresentation.make(
            left: Self.loaded(Self.card), right: Self.emptySlot,
            choice: .savedChecksums, savedAvailability: .found(fileCount: 1),
            mode: .standard, isRunning: false, progress: nil, stats: nil, end: .failed(""))
        #expect(screen.verdict?.detail == "BitMatch couldn’t check the saved checksums.")
    }

    @Test func differencesNameBothDrivesEvenWhenTheRollAndFolderNamesMatch() {
        let check = ComparePresentation.make(
            left: Self.loaded(Self.card.appendingPathComponent("Roll A/DCIM", isDirectory: true)),
            right: Self.loaded(Self.backup.appendingPathComponent("Roll A/DCIM", isDirectory: true)),
            mode: .standard, isRunning: false, progress: nil, stats: nil, end: nil
        )
        #expect(check.leftName == "card/…/DCIM")
        #expect(check.rightName == "backup/…/DCIM")
    }

    @Test func savedChecksumsAreTheDefaultOnlyWhenFound() {
        #expect(CheckAgainstChoice.defaultChoice(for: .found(fileCount: 4)) == .savedChecksums)
        #expect(CheckAgainstChoice.defaultChoice(for: .checking) == .anotherFolder)
        #expect(CheckAgainstChoice.defaultChoice(for: .notFound) == .anotherFolder)
        #expect(CompareReadiness.resolve(
            left: Self.loaded(Self.card),
            right: Self.emptySlot,
            choice: .savedChecksums,
            savedAvailability: .found(fileCount: 4),
            isRunning: false
        ) == .ready)
    }

    @Test func savedChecksumVerdictNamesTheFolderCountAndAge() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let copied = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let checked = calendar.date(from: DateComponents(year: 2026, month: 1, day: 2))!
        let record = SavedChecksumCheck.Record(
            url: URL(fileURLWithPath: "/SHUTTLE A/Reports/BitMatch_Report_test.json"),
            date: copied,
            kind: .bitMatchReport
        )
        let result = SavedChecksumCheck.Result(
            root: URL(fileURLWithPath: "/SHUTTLE A"),
            matchingPaths: ["one.mov"],
            changedPaths: [],
            missingPaths: [],
            newPaths: [],
            records: [record]
        )

        let verdict = CompareVerdictPresentation.makeSaved(result, now: checked, calendar: calendar)
        #expect(verdict.title == "SHUTTLE A still matches: 1 file intact, 1 day after copying")
        #expect(verdict.tone == .verified)
    }

    /// A result left on screen for days was still checked on the first day.
    /// Plant: in `ComparePresentation.verdict`, leave out `now`.
    @Test func anOldSavedChecksumResultKeepsItsAge() {
        let copied = Date(timeIntervalSince1970: 1_700_000_000)
        let checked = copied.addingTimeInterval(24 * 60 * 60)
        let record = SavedChecksumCheck.Record(
            url: Self.card.appendingPathComponent("Reports/BitMatch_Report_test.json"),
            date: copied, kind: .bitMatchReport)
        let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["one.mov"],
            changedPaths: [], missingPaths: [], newPaths: [], records: [record])
        let presentation = ComparePresentation.make(
            left: .make(url: Self.card, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: false),
            right: .make(url: nil, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: false),
            choice: .savedChecksums, savedAvailability: .found(fileCount: 1), mode: .standard, isRunning: false,
            progress: nil, stats: nil, savedResult: result, savedCheckedAt: checked, end: .completed)

        #expect(presentation.verdict?.title == "card still matches: 1 file intact, 1 day after copying")
    }

    @Test func incompleteReportCannotProduceAnIntactVerdict() {
        let record = SavedChecksumCheck.Record(url: Self.card, date: Date(), kind: .bitMatchReport,
                                               incompleteReport: true)
        let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["matched.mov"],
            changedPaths: [], missingPaths: [], newPaths: [], records: [record])
        let verdict = CompareVerdictPresentation.makeSaved(result)
        #expect(verdict.tone == .notVerified)
        #expect(verdict.title.contains("Incomplete report"))
        #expect(verdict.detail.contains("Keep the source"))
    }

    /// Plant: remove `unreadRecords` from `SavedChecksumCheck.Result.isIntact`
    /// and from `makeSaved`.
    @Test func anUnreadRecordCannotProduceAnIntactVerdict() {
        let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["a.mov"], changedPaths: [], missingPaths: [],
            newPaths: [], records: [], unreadRecords: [Self.card.appendingPathComponent("B001/card.mhl")])
        #expect(!result.isIntact)
        let verdict = CompareVerdictPresentation.makeSaved(result)
        #expect(verdict.tone == .notVerified)
        #expect(verdict.title == "1 file matched, some not checked")
        #expect(verdict.detail.contains("Couldn’t use “B001/card.mhl”."))
    }

    /// Plant: leave `unreadablePaths` out of `CompareStats.isClean`.
    @Test func anUnreadableFileIsNeverAFolderMatch() {
        let stats = CompareStats(onlyInLeftCount: 0, onlyInRightCount: 0, commonCount: 1, mismatchedCount: 0,
                                 matchingPaths: ["a.mov"], unreadablePaths: ["b.mov"])
        let outcome = CompareOutcome.completed(stats: stats, mode: .standard)
        #expect(outcome == .differ)
        let verdict = CompareVerdictPresentation.make(outcome, leftName: "RAID", rightName: "CARD", mode: .standard, stats: stats)
        #expect(verdict.title == "Some entries couldn’t be compared")
        #expect(verdict.detail == "1 couldn’t be read.")
    }

    /// A resource fork is not a link or a special file.
    /// Plant: count it as a "link or special file".
    @Test func aResourceForkThatWasNotComparedIsNotCalledALink() {
        let stats = CompareStats(onlyInLeftCount: 0, onlyInRightCount: 0, commonCount: 1, mismatchedCount: 0,
                                 notComparedPaths: ["clip.mov (resource fork)"], matchingPaths: ["clip.mov"])
        let outcome = CompareOutcome.completed(stats: stats, mode: .standard)
        #expect(outcome == .differ)
        let verdict = CompareVerdictPresentation.make(outcome, leftName: "RAID", rightName: "CARD", mode: .standard, stats: stats)
        #expect(verdict.title == "Some entries couldn’t be compared")
        #expect(verdict.detail == "1 item that could not be compared.")
        #expect(ComparePresentation.notComparedTitle.contains("resource forks"))
    }

    /// Plant: in `makeSaved` or `isIntact`, leave out `unreadablePaths`.
    @Test func anUnreadableFileIsNamedAndNeverGreen() throws {
        for records in [[URL](), [Self.card.appendingPathComponent("B001/card.mhl")]] {
            let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["a.mov"], changedPaths: [], missingPaths: [],
                newPaths: [], records: [], unreadRecords: records, unreadablePaths: ["b.mov"])
            #expect(!result.isIntact)
            let verdict = CompareVerdictPresentation.makeSaved(result)
            #expect(verdict.tone == .differ)
            #expect(verdict.title == "Some files couldn’t be read")
            #expect(verdict.detail.hasPrefix("1 couldn’t be read."))
            #expect(ComparePresentation.keepOriginals(for: result) != nil)
            let csv = try CompareReportDocument(saved: result, checkedAt: nil, asCSV: true).data
            #expect(String(decoding: csv, as: UTF8.self).contains("not-readable,b.mov,"))
            let json = try CompareReportDocument(saved: result, checkedAt: nil, asCSV: false).data
            let report = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(report["notReadable"] as? [String] == ["b.mov"])
        }
    }

    /// Plant: let classic results use the copy-age title, or omit their
    /// content-only scope. A manifest timestamp is not a recorded copy time.
    @Test(arguments: [0, 1, 2])
    func classicChecksumMatchNamesRecordedFilesWithoutInventingACopyDate(extraFileCount: Int) {
        let manifest = Self.card.appendingPathComponent("classic-md5-sha1.mhl")
        let result = SavedChecksumCheck.Result(root: Self.card,
            matchingPaths: ["Camera A/clip.mov", "sidecar.xml"], changedPaths: [], missingPaths: [],
            newPaths: (0..<extraFileCount).map { "extra-\($0).txt" },
            records: [.init(url: manifest, date: Date(timeIntervalSince1970: 0), kind: .classicMHL)])

        let verdict = CompareVerdictPresentation.makeSaved(result, now: Date(timeIntervalSince1970: 1_700_000_000))

        #expect(verdict.title == "card matches recorded checksums: 2 files")
        #expect(verdict.tone == .verified)
        #expect(!verdict.detail.contains("classic-md5-sha1.mhl"))
        #expect(verdict.detail.contains("File contents checked against classic MHL; copy history and authenticity were not verified."))
        #expect(!verdict.title.contains("copied"))
        #expect(!verdict.title.contains("after copying"))
        #expect(!verdict.detail.contains("inventory chains checked"))
        #expect(!verdict.detail.contains("safe to erase"))
        if extraFileCount > 0 {
            let word = extraFileCount == 1 ? "file is" : "files are"
            #expect(verdict.detail.contains("\(extraFileCount) new \(word) not in the record."))
        } else {
            #expect(!verdict.detail.contains("not in the record"))
        }
    }

    /// Plant: classify classic results as intact despite changed/missing
    /// media, or omit the same content/history limits from a difference.
    @Test func classicChecksumDifferencesKeepTheirContentOnlyScope() {
        let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["intact.mov"],
            changedPaths: ["changed.mov"], missingPaths: ["missing.mov"], newPaths: ["extra.mov"],
            records: [.init(url: Self.card.appendingPathComponent("classic.mhl"),
                date: Date(timeIntervalSince1970: 0), kind: .classicMHL)])

        let verdict = CompareVerdictPresentation.makeSaved(result)

        #expect(verdict.title == "Saved checksum check found differences")
        #expect(verdict.tone == .differ)
        #expect(verdict.detail.contains("1 file changed, 1 missing"))
        #expect(verdict.detail.contains("1 new file not in the record"))
        #expect(verdict.detail.contains("File contents checked against classic MHL; copy history and authenticity were not verified."))
        #expect(!verdict.detail.contains("after copying"))
        #expect(!verdict.detail.contains("inventory chains checked"))
    }

    /// Discovery currently selects one evidence family. A future mixed
    /// result must still not infer a copy date or full-history verification.
    /// Plant: apply classic's title/scope only when every record is classic.
    @Test(arguments: [false, true])
    func mixedClassicAndASCResultsKeepTheirSeparateScopes(validatedASCChain: Bool) {
        let history = Self.card.appendingPathComponent("ascmhl")
        let result = SavedChecksumCheck.Result(root: Self.card,
            matchingPaths: ["classic.mov", "asc.mov"], changedPaths: [], missingPaths: [], newPaths: [],
            records: [.init(url: Self.card.appendingPathComponent("classic.mhl"),
                           date: Date(timeIntervalSince1970: 0), kind: .classicMHL),
                      .init(url: history.appendingPathComponent("0001.mhl"),
                           date: Date(timeIntervalSince1970: 86_400), kind: .ascMHL)],
            validatedHistoryDirectories: validatedASCChain ? [history] : [])

        let verdict = CompareVerdictPresentation.makeSaved(result, now: Date(timeIntervalSince1970: 1_700_000_000))

        #expect(verdict.title == "card matches recorded checksums: 2 files")
        #expect(verdict.tone == .verified)
        #expect(!verdict.detail.contains("classic.mhl"))
        #expect(!verdict.detail.contains("0001.mhl"))
        #expect(verdict.detail.contains("File contents checked against classic MHL; copy history and authenticity were not verified."))
        #expect(!verdict.title.contains("after copying"))
        #expect(!verdict.detail.contains("full history verified"))
        if validatedASCChain {
            #expect(verdict.detail.contains("MHL inventory chains checked"))
            #expect(verdict.detail.contains("directory structure and authenticity were not verified"))
        } else {
            #expect(verdict.detail.contains("MHL history and directory structure were not verified"))
            #expect(!verdict.detail.contains("inventory chains checked"))
        }
    }

    /// Plant: replace the singular/plural file word with "files" in makeSaved.
    /// A changed file may have a size mismatch, so do not label every change
    /// as a hash mismatch; the engine retains the exact changed paths.
    @Test(arguments: [1, 2])
    func savedChecksumDifferenceCountsAreConciseAndAccurate(count: Int) {
        let paths = (0..<count).map { "clip-\($0).mov" }
        let record = SavedChecksumCheck.Record(url: Self.card.appendingPathComponent("report.json"),
            date: Date(), kind: .bitMatchReport)
        let result = SavedChecksumCheck.Result(root: Self.card,
            matchingPaths: [], changedPaths: paths, missingPaths: paths, newPaths: paths, records: [record])

        let verdict = CompareVerdictPresentation.makeSaved(result)

        let fileWord = count == 1 ? "file" : "files"
        #expect(verdict.detail == "\(count) \(fileWord) changed, \(count) missing, \(count) new \(fileWord) not in the record.")
        #expect(verdict.tone == .differ)
        #expect(!verdict.detail.contains("hash mismatch"))
        #expect(result.records == [record])
    }

    /// Plant: prepend the record filenames to makeSaved's detail again.
    /// The screen exposes the complete record list once, in its disclosure.
    @Test func savedChecksumRecordNamesStayInEvidenceInsteadOfRepeatingInTheVerdict() {
        let records = ["first-report.json", "second-report.json"].map {
            SavedChecksumCheck.Record(url: Self.card.appendingPathComponent($0),
                date: Date(), kind: .bitMatchReport)
        }
        let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["clip.mov"],
            changedPaths: [], missingPaths: [], newPaths: [], records: records)

        let verdict = CompareVerdictPresentation.makeSaved(result)

        #expect(verdict.detail.isEmpty)
        #expect(verdict.title.contains("1 file intact"))
        #expect(verdict.tone == .verified)
        #expect(result.records == records)
    }

    @Test func classicMHLIsAutomaticAndResetsWithTheFolder() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        try Data("abc".utf8).write(to: folders.primary.appendingPathComponent("clip.mov"))
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="1.1">
          <creatorinfo>
            <username>fixture</username><hostname>fixture</hostname><tool>test</tool>
            <startdate>2026-10-21T17:13:39-04:00</startdate>
            <finishdate>2026-10-21T17:13:40-04:00</finishdate>
          </creatorinfo>
          <hash>
            <file>clip.mov</file><size>3</size>
            <lastmodificationdate>2026-10-21T17:13:39-04:00</lastmodificationdate>
            <xxhash64be>44bc2cf5ad770999</xxhash64be>
            <hashdate>2026-10-21T17:13:40-04:00</hashdate>
          </hash>
        </hashlist>
        """
        try Data(xml.utf8).write(to: folders.primary.appendingPathComponent("roll.mhl"))
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.currentMode = .compareFolders
        func settle() async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while coordinator.savedChecksumAvailability == .checking && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(coordinator.savedChecksumAvailability != .checking)
        }
        coordinator.leftURL = folders.primary
        try await settle()
        #expect(coordinator.checksumSource == .automatic)
        try #require(coordinator.savedChecksumAvailability.hasRecords)
        try #require(coordinator.checkAgainst == .savedChecksums)
        await coordinator.compareFolders()
        #expect(coordinator.lastSavedChecksumResult?.matchingPaths == ["clip.mov"])
        #expect(coordinator.lastSavedChecksumResult?.records.map(\.kind) == [.classicMHL])
        #expect(coordinator.transferJournal.records.isEmpty)
        #expect(coordinator.currentOperation?.liveEvidence == nil)
        try Data("abd".utf8).write(to: folders.primary.appendingPathComponent("clip.mov"))
        await coordinator.compareFolders()
        #expect(coordinator.lastSavedChecksumResult?.changedPaths == ["clip.mov"])
        #expect(coordinator.lastSavedChecksumResult?.isIntact == false)
        #expect(coordinator.transferJournal.records.isEmpty)
        #expect(coordinator.currentOperation?.liveEvidence == nil)
        coordinator.leftURL = nil
        try await settle()
        #expect(!coordinator.savedChecksumAvailability.hasRecords)
        #expect(coordinator.checksumSource == .automatic)
        #expect(coordinator.lastSavedChecksumResult == nil)
    }

    @Test func explicitlySelectedListResetsWithFolderAndDescribesItsScope() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let media = folders.primary.appendingPathComponent("clip.mov")
        let list = folders.primary.appendingPathComponent("crew.md5")
        try Data("abc".utf8).write(to: media)
        try Data("900150983cd24fb0d6963f7d28e17f72 *clip.mov\n".utf8).write(to: list)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.currentMode = .compareFolders
        func waitForDiscovery() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while coordinator.savedChecksumAvailability == .checking && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        coordinator.leftURL = folders.primary
        try await waitForDiscovery()
        #expect(coordinator.savedChecksumAvailability == .notFound)
        coordinator.selectChecksumList(list, for: folders.primary)
        try await waitForDiscovery()
        try #require(coordinator.checkAgainst == .savedChecksums)
        await coordinator.compareFolders()
        let result = try #require(coordinator.lastSavedChecksumResult)
        #expect(result.matchingPaths == ["clip.mov"])
        let verdict = CompareVerdictPresentation.makeSaved(result)
        #expect(verdict.title == "1 listed file matched")
        #expect(verdict.detail.contains("Only listed files"))
        coordinator.leftURL = nil
        coordinator.selectChecksumList(list, for: folders.primary)
        #expect(coordinator.selectedChecksumList == nil)
        #expect(coordinator.lastSavedChecksumResult == nil)
    }

    /// A folder checked at ten and exported at four was checked at ten. The
    /// screen is rebuilt in between, so the time has to come with the result.
    /// Plant: in `ComparePresentation.make(coordinator:)`, pass
    /// `savedCheckedAt: Date()`.
    @Test func aSavedChecksumReportKeepsTheTimeTheCheckFinished() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let list = folders.primary.appendingPathComponent("crew.md5")
        try Data("abc".utf8).write(to: folders.primary.appendingPathComponent("clip.mov"))
        try Data("900150983cd24fb0d6963f7d28e17f72 *clip.mov\n".utf8).write(to: list)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.currentMode = .compareFolders
        func waitForDiscovery() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while coordinator.savedChecksumAvailability == .checking && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        coordinator.leftURL = folders.primary
        try await waitForDiscovery()
        coordinator.selectChecksumList(list, for: folders.primary)
        try await waitForDiscovery()
        try #require(coordinator.checkAgainst == .savedChecksums)
        #expect(ComparePresentation.make(coordinator: coordinator).savedCheckedAt == nil)

        let started = Date()
        await coordinator.compareFolders()
        let ended = Date()
        let checkedAt = try #require(ComparePresentation.make(coordinator: coordinator).savedCheckedAt)
        #expect(checkedAt >= started)
        #expect(checkedAt <= ended)

        // Off to Copy and back: the same result, with the same time.
        coordinator.switchMode(to: .copyAndVerify)
        coordinator.switchMode(to: .compareFolders)
        let later = ComparePresentation.make(coordinator: coordinator)
        #expect(later.savedCheckedAt == checkedAt)
        guard case .savedFinished(let result) = later.phase else {
            Issue.record("The finished check should still be on screen")
            return
        }
        let data = try CompareReportDocument(saved: result, checkedAt: later.savedCheckedAt, asCSV: false).data
        let report = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let written = try #require(report["checkedAt"] as? String)
        let date = try #require(ISO8601DateFormatter().date(from: written))
        // The report writes whole seconds.
        #expect(abs(date.timeIntervalSince(checkedAt)) < 1)

        // A time nobody knows is left out, not replaced with the export time.
        let undated = try CompareReportDocument(saved: result, checkedAt: nil, asCSV: false).data
        #expect(!String(decoding: undated, as: UTF8.self).contains("checkedAt"))

        coordinator.leftURL = nil
        #expect(ComparePresentation.make(coordinator: coordinator).savedCheckedAt == nil)
    }

    /// Re-selecting the very same URL must start fresh discovery. Otherwise
    /// the recovery instruction just repeats the old error indefinitely.
    @Test func choosingTheSameFolderRefreshesChangedChecksums() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let reports = folders.primary.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let file = folders.primary.appendingPathComponent("clip.mov")
        try Data("abc".utf8).write(to: file)
        let report = reports.appendingPathComponent("BitMatch_Report_refresh.json")
        func writeReport(_ digest: String) throws {
            let body: [String: Any] = [
                "timestamp": "2026-01-15T00:00:00Z", "mode": "copy-and-verify",
                "verification": ["algorithm": "SHA-256"],
                "results": [["target": file.path, "status": ResultOutcome.verified.statusText, "checksum": digest]]
            ]
            try JSONSerialization.data(withJSONObject: body).write(to: report, options: .atomic)
        }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.currentMode = .compareFolders
        func choose() async throws {
            coordinator.leftURL = folders.primary
            #expect(coordinator.savedChecksumAvailability == .checking)
            #expect(coordinator.lastCompareEnd == nil)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while coordinator.savedChecksumAvailability == .checking, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(coordinator.checkAgainst == .savedChecksums)
        }
        try writeReport(String(repeating: "f", count: 64))
        try await choose()
        try writeReport("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        await coordinator.compareFolders()
        #expect(coordinator.lastCompareEnd == .failed(SavedChecksumCheck.CheckError.changedDuringCheck.localizedDescription))
        #expect(coordinator.lastSavedChecksumResult == nil)
        try await choose()
        await coordinator.compareFolders()
        #expect(coordinator.lastCompareEnd == .completed)
        #expect(coordinator.lastSavedChecksumResult?.matchingPaths == ["clip.mov"])
        #expect(try Data(contentsOf: file) == Data("abc".utf8))
    }

    /// Plant: report failed discovery as .notFound in SharedAppCoordinator.
    @Test func unreadableSavedEvidenceIsExplainedInCheck() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let reports = folders.primary.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        try Data("{truncated".utf8).write(to: reports.appendingPathComponent("BitMatch_Report_bad.json"))
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.leftURL = folders.primary
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while coordinator.savedChecksumAvailability == .checking, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .unreadable(let message) = coordinator.savedChecksumAvailability else {
            Issue.record("Unreadable evidence must not be reported as absent or ready")
            return
        }
        #expect(message == SavedChecksumCheck.CheckError.unreadableEvidence.localizedDescription)
        #expect(coordinator.checkAgainst == .anotherFolder)
        #expect(!CompareReadiness.resolve(left: Self.loaded(Self.card), right: Self.emptySlot,
            choice: .savedChecksums, savedAvailability: coordinator.savedChecksumAvailability, isRunning: false).canStart)
    }

    /// Plant: remove the file-content scope from makeSaved's ASC verdict.
    @Test func ascResultDoesNotClaimChainOrDirectoryVerification() {
        let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["a.mov"], changedPaths: [],
            missingPaths: [], newPaths: [], records: [.init(url: Self.card.appendingPathComponent("ascmhl/one.mhl"),
                date: Date(), kind: .ascMHL)])
        let verdict = CompareVerdictPresentation.makeSaved(result)
        #expect(verdict.tone == .verified)
        #expect(verdict.detail.contains("File contents checked; MHL history and directory structure were not verified."))
    }

    /// Plant: compare ASC history URLs directly, so their directory flag
    /// incorrectly changes the scope of an already validated chain.
    @Test(arguments: [false, true])
    func validatedASCChainDoesNotClaimDirectoryOrAuthenticityVerification(isDirectory: Bool) {
        let history = Self.card.appendingPathComponent("ascmhl", isDirectory: isDirectory)
        let result = SavedChecksumCheck.Result(root: Self.card, matchingPaths: ["a.mov"], changedPaths: [],
            missingPaths: [], newPaths: [], records: [.init(url: history.appendingPathComponent("one.mhl"),
                date: Date(), kind: .ascMHL)], validatedHistoryDirectories: [history])
        let verdict = CompareVerdictPresentation.makeSaved(result)
        #expect(verdict.tone == .verified)
        #expect(verdict.detail.contains("File contents and supported MHL inventory chains checked"))
        #expect(verdict.detail.contains("directory structure and authenticity were not verified"))
        #expect(!verdict.detail.contains("other history chains"))
    }

    @Test func zeroByteFolderUsesEmptyWording() {
        let slot = CompareFolderSlot.make(
            url: Self.card, infoURL: Self.card, fileCount: 1, totalSize: 0, isFetching: false
        )
        #expect(slot.sizeText == "Empty")
        #expect(slot.sizeText?.contains("Zero KB") == false)
    }

    @Test func folderLabelsExplainRolesAndSafety() {
        #expect(ComparePresentation.title == "Check")
        #expect(ComparePresentation.folderToCheckLabel == "Folder or drive to check")
        #expect(ComparePresentation.anotherFolderLabel == "Compare with")
        #expect(ComparePresentation.nonDestructiveMessage == "Check does not change your files.")
        #expect(ComparePresentation.noSavedChecksumsMessage == "No saved checksums found here. Compare with another folder or choose a checksum list.")
    }

    // MARK: Readiness

    /// Plant: in `CompareReadiness.resolve`, delete the line
    /// `if let block = CompareBlock.check(...) { return .blocked(block) }`.
    @Test
    func sameFolderIsBlocked() {
        let readiness = CompareReadiness.resolve(left: Self.loaded(Self.card), right: Self.loaded(Self.card), isRunning: false)
        #expect(readiness == .blocked(.sameFolder))
        #expect(!readiness.canStart)
        #expect(readiness.message != nil)
    }

    /// Plant: same as `sameFolderIsBlocked`.
    @Test
    func nestedFolderIsBlocked() {
        let child = Self.card.appendingPathComponent("DCIM", isDirectory: true)

        let rightInside = CompareReadiness.resolve(left: Self.loaded(Self.card), right: Self.loaded(child), isRunning: false)
        #expect(rightInside == .blocked(.rightInsideLeft))
        #expect(!rightInside.canStart)

        let leftInside = CompareReadiness.resolve(left: Self.loaded(child), right: Self.loaded(Self.card), isRunning: false)
        #expect(leftInside == .blocked(.leftInsideRight))
        #expect(!leftInside.canStart)
    }

    /// A shared name prefix is not nesting: "card" and "card-backup" are
    /// separate folders and must stay comparable.
    /// Plant: in `SafetyValidator.folderOverlap`, replace
    /// `pathIsWithin(secondPath, root: firstPath)` with `secondPath.hasPrefix(firstPath)`.
    @Test
    func siblingWithSharedPrefixIsNotBlocked() {
        let sibling = Self.base.appendingPathComponent("card-backup", isDirectory: true)
        let readiness = CompareReadiness.resolve(left: Self.loaded(Self.card), right: Self.loaded(sibling), isRunning: false)
        #expect(readiness == .ready)
    }

    /// The same folder reached through a symlink is still the same folder.
    /// Plant: in `SafetyValidator.folderOverlap`, replace `canonicalPath(first)`
    /// with `first.standardizedFileURL.path`.
    @Test
    func sameFolderThroughSymlinkIsBlocked() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("bitmatch_compare_link_\(UUID().uuidString)")
        let real = root.appendingPathComponent("card")
        let link = root.appendingPathComponent("card-link")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(at: link, withDestinationURL: real)

        let readiness = CompareReadiness.resolve(left: Self.loaded(link), right: Self.loaded(real), isRunning: false)
        #expect(readiness == .blocked(.sameFolder))
    }

    /// Plant: in `CompareReadiness.resolve`, delete
    /// `if left.isLoading || right.isLoading { return .loading }`.
    @Test
    func loadingBlocksCompare() {
        let loading = CompareFolderSlot.make(url: Self.backup, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: true)
        #expect(loading.isLoading)

        let readiness = CompareReadiness.resolve(left: Self.loaded(Self.card), right: loading, isRunning: false)
        #expect(readiness == .loading)
        #expect(!readiness.canStart)
    }

    @Test
    func pickedButUnscannedFolderKeepsCompareDisabledOnMac() {
        let coordinator = SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            defaults: .isolatedWorkflowDefaults()
        )
        coordinator.leftURL = Self.card
        coordinator.rightURL = Self.backup

        let presentation = ComparePresentation.make(coordinator: coordinator)

        #expect(presentation.left.isLoading)
        #expect(presentation.right.isLoading)
        #expect(!presentation.readiness.canStart)

        ComparePresentation.startIfReady(coordinator)
        #expect(coordinator.currentMode == .copyAndVerify)
        #expect(!coordinator.isOperationInProgress)
    }

    /// Details from the previously chosen folder must not count as loaded.
    /// Plant: in `CompareFolderSlot.make`, replace the `infoIsCurrent`
    /// expression with `true`.
    @Test
    func staleFolderInfoCountsAsLoading() {
        let slot = CompareFolderSlot.make(url: Self.backup, infoURL: Self.card, fileCount: 3, totalSize: 30, isFetching: true)
        #expect(slot.isLoading)
        #expect(slot.fileCount == nil)
        #expect(CompareReadiness.resolve(left: Self.loaded(Self.card), right: slot, isRunning: false) == .loading)
    }

    /// Unreadable details (common for iOS picks before scope is opened) must
    /// not block forever: Compare reads the folder itself and reports failures.
    /// Plant: in `CompareFolderSlot.make`, change `isLoading: isFetching && !hasInfo`
    /// to `isLoading: !hasInfo`.
    @Test
    func unreadableDetailsDoNotBlock() {
        let slot = CompareFolderSlot.make(url: Self.backup, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: false)
        #expect(!slot.isLoading)
        #expect(slot.detailsUnavailable)
        #expect(CompareReadiness.resolve(left: Self.loaded(Self.card), right: slot, isRunning: false) == .ready)
    }

    /// Plant: in `CompareReadiness.resolve`, delete `if isRunning { return .running }`.
    @Test
    func runningBlocksCompare() {
        let readiness = CompareReadiness.resolve(left: Self.loaded(Self.card), right: Self.loaded(Self.backup), isRunning: true)
        #expect(readiness == .running)
        #expect(!readiness.canStart)

        let presentation = ComparePresentation.make(
            left: Self.loaded(Self.card), right: Self.loaded(Self.backup), mode: .standard,
            isRunning: true, progress: nil, stats: nil, end: nil
        )
        #expect(!presentation.allowsEditing)
        #expect(presentation.isRunning)
    }

    /// Plant: in `CompareReadiness.resolve`, change `return .needsRight` to `return .ready`.
    @Test
    func missingFolderBlocksCompare() {
        #expect(CompareReadiness.resolve(left: Self.emptySlot, right: Self.emptySlot, isRunning: false) == .needsLeft)
        let needsRight = CompareReadiness.resolve(left: Self.loaded(Self.card), right: Self.emptySlot, isRunning: false)
        #expect(needsRight == .needsRight)
        #expect(!needsRight.canStart)
        #expect(CompareReadiness.resolve(left: Self.loaded(Self.card), right: Self.loaded(Self.backup), isRunning: false).canStart)
    }

    // MARK: Outcome

    /// A cancelled compare with stale clean stats is not a match.
    /// Plant: at the top of `CompareOutcome.resolve`, add
    /// `if let stats, stats.isClean { return .match }`.
    @Test
    func cancelledOutcomeIsNotMatch() {
        let presentation = ComparePresentation.make(
            left: Self.loaded(Self.card), right: Self.loaded(Self.backup), mode: .standard,
            isRunning: false, progress: nil, stats: Self.cleanStats, end: .cancelled
        )
        #expect(presentation.phase == .finished(.cancelled))
        #expect(presentation.verdict?.tone == .cancelled)
        #expect(presentation.verdict?.title == "Check cancelled")
    }

    /// Plant: same as `cancelledOutcomeIsNotMatch`.
    @Test
    func failedOutcomeIsNotMatch() {
        let outcome = CompareOutcome.resolve(stats: Self.cleanStats, end: .failed("Disk ejected"), mode: .standard)
        #expect(outcome == .failed("Disk ejected"))
        let verdict = CompareVerdictPresentation.make(outcome!, leftName: "card", rightName: "backup", mode: .standard, stats: Self.cleanStats)
        #expect(verdict.tone == .failed)
        #expect(verdict.detail == "Disk ejected")
    }

    /// THESIS decision: a clean Quick compare says "Sizes match, not
    /// verified" in amber, never a green "Folders match".
    /// Plant: in `CompareOutcome.resolve`, replace
    /// `CompareCheckPlan.make(for: mode).verifiesContents ? .match : .sizesMatchNotVerified` with `.match`.
    @Test
    func quickCleanCompareIsSizesMatchNotVerified() throws {
        let presentation = ComparePresentation.make(
            left: Self.loaded(Self.card), right: Self.loaded(Self.backup), mode: .quick,
            isRunning: false, progress: nil, stats: Self.cleanStats, end: .completed
        )
        #expect(presentation.phase == .finished(.sizesMatchNotVerified))
        let verdict = try #require(presentation.verdict)
        #expect(verdict.title == "Sizes match, not verified")
        #expect(verdict.tone == .notVerified)
    }

    /// Green only when contents were read.
    /// Plant: in `CompareCheckPlan.verifiesContents`, return `byteByByte` only.
    @Test
    func contentModesReportVerifiedMatch() {
        for mode in [VerificationMode.standard, .thorough, .paranoid] {
            let outcome = CompareOutcome.resolve(stats: Self.cleanStats, end: .completed, mode: mode)
            #expect(outcome == .match, "\(mode.rawValue) reads contents, so a clean compare is a verified match")
            let verdict = CompareVerdictPresentation.make(.match, leftName: "card", rightName: "backup", mode: mode, stats: Self.cleanStats)
            #expect(verdict.tone == .verified)
        }
    }

    /// Plant: in `CompareOutcome.resolve`, change `if !stats.isClean { return .differ }`
    /// to `if stats.mismatchedCount > 0 { return .differ }`.
    @Test
    func missingFilesAreADifference() {
        let stats = CompareStats(onlyInLeftCount: 1, onlyInRightCount: 0, commonCount: 2, mismatchedCount: 0,
                                 onlyInLeftPaths: ["DCIM/A002.MOV"])
        let outcome = CompareOutcome.resolve(stats: stats, end: .completed, mode: .paranoid)
        #expect(outcome == .differ)
        let verdict = CompareVerdictPresentation.make(.differ, leftName: "card", rightName: "backup", mode: .paranoid, stats: stats)
        #expect(verdict.tone == .differ)
        #expect(verdict.detail.contains("1 only in card"))
    }

    /// Plant: in `CompareVerdictPresentation.make`, ignore `hidden`.
    @Test
    func hiddenFilesOnlyOneFolderHasAreNamedWithTheMatch() {
        let stats = CompareStats(onlyInLeftCount: 0, onlyInRightCount: 0, commonCount: 2, mismatchedCount: 0,
                                 hiddenOnlyInRightPaths: ["._A.MOV", "._B.MOV"])
        #expect(CompareOutcome.resolve(stats: stats, end: .completed, mode: .standard) == .match)
        let match = CompareVerdictPresentation.make(.match, leftName: "backup", rightName: "card", mode: .standard, stats: stats)
        #expect(match.title == "All shared files match")
        #expect(match.detail.hasPrefix("Only in card: 2 hidden Mac files or checksum records. Checked with"))
        let quick = CompareVerdictPresentation.make(.sizesMatchNotVerified, leftName: "backup", rightName: "card", mode: .quick, stats: stats)
        #expect(quick.detail.hasPrefix("All shared files have the same size. Only in card: 2 hidden"))
        let changed = CompareStats(onlyInLeftCount: 0, onlyInRightCount: 0, commonCount: 2, mismatchedCount: 0,
                                   hiddenDifferPaths: ["._A.MOV"])
        let differ = CompareVerdictPresentation.make(.match, leftName: "backup", rightName: "card", mode: .standard, stats: changed)
        #expect(differ.title == "All other files match")
        #expect(differ.detail.hasPrefix("1 hidden Mac file differs. Checked with"))
        let plain = CompareVerdictPresentation.make(.match, leftName: "backup", rightName: "card", mode: .standard, stats: Self.cleanStats)
        #expect(plain.title == "Folders match")
    }

    /// Plant: in `CompareVerdictPresentation.make`, skip `recordsOnlyNote`, or
    /// in `recordsOnlyNote` drop any one of its conditions.
    @Test
    func onlyAnotherToolsRecordIsNamedAndNeitherRedNorGreen() {
        func verdict(left: [String] = [], right: [String] = [], changed: Int = 0, links: [String] = [],
                     common: Int = 2, mode: VerificationMode = .standard) -> CompareVerdictPresentation {
            let stats = CompareStats(onlyInLeftCount: left.count, onlyInRightCount: right.count, commonCount: common,
                                     mismatchedCount: changed, onlyInLeftPaths: left, onlyInRightPaths: right, notComparedPaths: links)
            let outcome = CompareOutcome.completed(stats: stats, mode: mode)
            #expect(outcome == .differ)
            return .make(outcome, leftName: "card", rightName: "backup", mode: mode, stats: stats)
        }
        let one = verdict(right: ["A001.mhl"])
        #expect(one.tone == .notVerified)
        #expect(one.title == "All other files match")
        #expect(one.detail == "Only in backup: 1 checksum record.")
        let two = verdict(left: ["ascmhl/0001_card.mhl", "ascmhl/ascmhl_chain.xml"])
        #expect(two.tone == .notVerified)
        #expect(two.detail == "Only in card: 2 checksum records.")
        #expect(verdict(right: ["A001.mhl"], mode: .quick).title == "Sizes match, not verified")
        for red in [verdict(right: ["A001.mhl", "clip.mov"]), verdict(right: ["Clip/A001.mhl"]), verdict(right: ["ascmhl/clip.mov"]),
                    verdict(right: ["._A001.mhl"]), verdict(left: ["A001.mhl"], right: ["B001.mhl"]),
                    verdict(right: ["A001.mhl"], changed: 1), verdict(right: ["A001.mhl"], links: ["link"]),
                    verdict(right: ["A001.mhl"], common: 0)] {
            #expect(red.tone == .differ)
            #expect(red.title == "Folders differ")
        }
    }

    /// With no finished compare for this selection, the screen is in setup.
    /// Plant: in `ComparePresentation.make`, replace `phase = .setup` with
    /// `phase = .finished(.match)`.
    @Test
    func noCompareYetIsSetup() {
        let presentation = ComparePresentation.make(
            left: Self.loaded(Self.card), right: Self.loaded(Self.backup), mode: .standard,
            isRunning: false, progress: nil, stats: nil, end: nil
        )
        #expect(presentation.phase == .setup)
        #expect(presentation.verdict == nil)
    }

    // MARK: Paranoid

    /// THESIS decision: Paranoid Compare is byte-by-byte plus SHA-256,
    /// whatever `VerificationMode.paranoid.checksumTypes` lists.
    /// Plant: in `CompareCheckPlan.make`, change the `.paranoid` case to
    /// `Self(byteByByte: true, checksums: [])`.
    @Test
    func paranoidPlanIsByteByBytePlusSHA256() {
        let plan = CompareCheckPlan.make(for: .paranoid)
        #expect(plan.byteByByte)
        #expect(plan.checksums == [.sha256])
        #expect(plan.summary == "Byte-by-byte and SHA-256")
    }

    /// Plant: in `CompareCheckPlan.make`, change `.quick` to
    /// `Self(byteByByte: false, checksums: [.sha256])`.
    @Test
    func quickPlanReadsNoContents() {
        let plan = CompareCheckPlan.make(for: .quick)
        #expect(!plan.verifiesContents)
        #expect(plan.summary.contains("not verified"))
    }

    // MARK: Next step (Copy screen pattern)

    private static func screen(
        left: CompareFolderSlot,
        right: CompareFolderSlot,
        stats: CompareStats? = nil,
        end: CompareRunEnd? = nil
    ) -> ComparePresentation {
        ComparePresentation.make(
            left: left, right: right, mode: .standard,
            isRunning: false, progress: nil, stats: stats, end: end
        )
    }

    /// Nothing chosen: the Left box is highlighted and the button says so.
    /// Plant: in `ComparePresentation.nextStep`, change
    /// `case .needsLeft: .chooseLeft` to `case .needsLeft: .chooseRight`.
    @Test
    func emptyScreenHighlightsLeftFirst() {
        let presentation = Self.screen(left: Self.emptySlot, right: Self.emptySlot)
        #expect(presentation.nextStep == .chooseLeft)
        #expect(presentation.actionTitle == "Choose a folder or drive")
        #expect(!presentation.readiness.canStart)
    }

    /// Left comes first even when only the right folder is chosen.
    /// Plant: in `CompareReadiness.resolve`, change the left guard's
    /// `return .needsLeft` to `return right.url == nil ? .needsLeft : .needsRight`.
    @Test
    func rightChosenFirstStillHighlightsLeft() {
        let presentation = Self.screen(left: Self.emptySlot, right: Self.loaded(Self.backup))
        #expect(presentation.nextStep == .chooseLeft)
        #expect(presentation.actionTitle == "Choose a folder or drive")
    }

    /// Left chosen: the highlight moves to Right.
    /// Plant: in `ComparePresentation.nextStep`, change
    /// `case .needsRight: .chooseRight` to `case .needsRight: nil`.
    @Test
    func leftChosenHighlightsRight() {
        let presentation = Self.screen(left: Self.loaded(Self.card), right: Self.emptySlot)
        #expect(presentation.nextStep == .chooseRight)
        #expect(presentation.actionTitle == "Choose another folder")
        #expect(!presentation.readiness.canStart)
    }

    /// Both chosen: nothing is highlighted, and the button names the compare,
    /// or "Compare again" once one has finished.
    /// Plant: in `ComparePresentation.actionTitle`, change the `.ready` case
    /// to `case .ready: "Compare folders"`.
    @Test
    func readyHasNoNextStepAndNamesTheCompare() {
        let ready = Self.screen(left: Self.loaded(Self.card), right: Self.loaded(Self.backup))
        #expect(ready.nextStep == nil)
        #expect(ready.actionTitle == "Compare folders")

        let finished = Self.screen(
            left: Self.loaded(Self.card), right: Self.loaded(Self.backup),
            stats: Self.cleanStats, end: .completed
        )
        #expect(finished.nextStep == nil)
        #expect(finished.actionTitle == "Compare again")
    }

    /// Same or nested folders are a real problem: no box highlight, and the
    /// reason keeps its own line.
    /// Plant: in `ComparePresentation.blockMessage`, change
    /// `return block.message` to `return nil`.
    @Test
    func blockedCompareKeepsItsReasonLine() {
        let presentation = Self.screen(left: Self.loaded(Self.card), right: Self.loaded(Self.card))
        #expect(presentation.nextStep == nil)
        #expect(presentation.blockMessage == CompareBlock.sameFolder.message)
        #expect(presentation.actionTitle == "Choose two separate folders")
    }

    /// A missing folder or a folder still loading is not a problem, so no
    /// line appears under the button (the old hint line is gone).
    /// Plant: replace the body of `ComparePresentation.blockMessage` with
    /// `readiness.message`.
    @Test
    func stepsNotTakenShowNoReasonLine() {
        let loading = CompareFolderSlot.make(
            url: Self.backup, infoURL: nil, fileCount: nil, totalSize: nil, isFetching: true
        )
        #expect(Self.screen(left: Self.emptySlot, right: Self.emptySlot).blockMessage == nil)
        #expect(Self.screen(left: Self.loaded(Self.card), right: Self.emptySlot).blockMessage == nil)
        #expect(Self.screen(left: Self.loaded(Self.card), right: loading).blockMessage == nil)
        #expect(Self.screen(left: Self.loaded(Self.card), right: Self.loaded(Self.backup)).blockMessage == nil)
    }

    // MARK: Mode switching

    /// Decision C-2. Plant: in `ModeSwitchPolicy.isLocked`, return
    /// `isOperationInProgress` only.
    @Test
    func modeSwitchLockedWhileAnythingRuns() {
        #expect(ModeSwitchPolicy.isLocked(isOperationInProgress: true, queueIsRunning: false))
        #expect(ModeSwitchPolicy.isLocked(isOperationInProgress: false, queueIsRunning: true))
        #expect(!ModeSwitchPolicy.isLocked(isOperationInProgress: false, queueIsRunning: false))
    }
}

/// Calls `beforeReading` ahead of each real verification.
private struct HookedChecksum: ChecksumService {
    let beforeReading: @Sendable () async -> Void

    func generateChecksum(for fileURL: URL, type: ChecksumAlgorithm, progressCallback: ProgressCallback?) async throws -> String {
        try await ChecksumEngine.shared.generateChecksum(for: fileURL, type: type, progressCallback: progressCallback)
    }

    func verifyFileIntegrity(sourceURL: URL, destinationURL: URL, type: ChecksumAlgorithm,
                             progressCallback: ProgressCallback?) async throws -> VerificationResult {
        await beforeReading()
        return try await ChecksumEngine.shared.verifyFileIntegrity(
            sourceURL: sourceURL, destinationURL: destinationURL, type: type, progressCallback: progressCallback)
    }

    func performByteComparison(sourceURL: URL, destinationURL: URL, progressCallback: ProgressCallback?) async throws -> Bool {
        try await ChecksumEngine.shared.performByteComparison(
            sourceURL: sourceURL, destinationURL: destinationURL, progressCallback: progressCallback)
    }
}

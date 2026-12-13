import Foundation
import XCTest
@testable import BitMatchEngine

final class PreparedJournalResourceTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let source: URL
        let destination: URL
        let journal: TransferJournal

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("prepared-journal-resource-\(UUID())", isDirectory: true)
            source = root.appendingPathComponent("reader/NO NAME", isDirectory: true)
            destination = root.appendingPathComponent("Backup", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            journal = TransferJournal(fileURL: root.appendingPathComponent("journal.json"))
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    func testRepeatedBackupCannotEnterOrReplaceAWaitingTransfer() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let destination = try LocalTransferResource(url: fixture.destination)
        let source = try LocalTransferResource(url: fixture.source)
        XCTAssertThrowsError(try fixture.journal.enqueue(sourceURL: fixture.source,
            destinationURLs: [fixture.destination, fixture.destination], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init()))
        XCTAssertThrowsError(try fixture.journal.enqueue(source: source, destinations: [destination, destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init()))
        XCTAssertTrue(fixture.journal.records.isEmpty)
        let id = try fixture.journal.enqueue(source: source, destinations: [destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        XCTAssertThrowsError(try fixture.journal.replaceQueued(id: id, source: source,
            destinations: [destination, destination], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init(), generateASCMHL: false))
        let access = try fixture.journal.prepareToRun(id: id)
        defer { access.release() }
        XCTAssertEqual(access.destinationURLs.count, 1)
    }

    func testInvalidLegacyBackupListBlocksOnlyTheAffectedQueueEntry() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = try fixture.journal.enqueue(sourceURL: fixture.source, destinationURLs: [fixture.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        let good = try XCTUnwrap(fixture.journal.records.first)
        let otherID = try fixture.journal.enqueue(sourceURL: fixture.source, destinationURLs: [fixture.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        var bad = try XCTUnwrap(fixture.journal.records.first { $0.id == otherID })
        for (index, destinations) in [[], good.destinations + good.destinations].enumerated() {
            bad.destinations = destinations
            let file = fixture.root.appendingPathComponent("legacy-\(index).json")
            let data = try JSONEncoder().encode([bad, good])
            try data.write(to: file)
            let journal = TransferJournal(fileURL: file)
            XCTAssertTrue(journal.historyAvailable)
            XCTAssertThrowsError(try journal.prepareToRun(id: otherID))
            XCTAssertThrowsError(try journal.prepareToRun(id: otherID, expectedResources: [bad.source] + bad.destinations))
            let access = try journal.prepareToRun(id: id)
            access.release()
            XCTAssertEqual(try Data(contentsOf: file), data)
        }
    }

    func testDistinctSavedURLsCannotResolveToOneBackupDuringEdit() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = try fixture.journal.enqueue(sourceURL: fixture.source, destinationURLs: [fixture.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        var record = try XCTUnwrap(fixture.journal.records.first)
        let destination = try XCTUnwrap(record.destinations.first)
        // A second saved path, with a bookmark that resolves to the same folder.
        let encoded = try JSONEncoder().encode(destination)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["url"] = fixture.root.appendingPathComponent("old-name").absoluteString
        let renamed = try JSONDecoder().decode(LocalTransferResource.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNotEqual(destination.url, renamed.url)
        record.destinations.append(renamed)
        let file = fixture.root.appendingPathComponent("remount.json")
        try JSONEncoder().encode([record]).write(to: file)
        let journal = TransferJournal(fileURL: file)
        XCTAssertThrowsError(try journal.prepareToRun(id: id)) { error in
            XCTAssertEqual(error as? FileOperationError, .unsafeOperation("Destination folders must be unique"))
        }
    }

    func testPreparedEnqueuePersistsSuppliedBookmarksAndOriginalIdentities() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = try LocalTransferResource(url: fixture.source)
        let destination = try LocalTransferResource(url: fixture.destination)

        let id = try fixture.journal.enqueue(
            source: source,
            destinations: [destination],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs()
        )

        let saved = try XCTUnwrap(fixture.journal.records.first { $0.id == id })
        XCTAssertEqual(saved.source.bookmark, source.bookmark)
        XCTAssertEqual(saved.source.volumeID, source.volumeID)
        XCTAssertEqual(saved.source.resourceID, source.resourceID)
        XCTAssertEqual(saved.source.creationDate, source.creationDate)
        XCTAssertEqual(saved.destinations.map(\.bookmark), [destination.bookmark])
        XCTAssertEqual(saved.destinations.map(\.volumeID), [destination.volumeID])
        XCTAssertEqual(saved.destinations.map(\.resourceID), [destination.resourceID])
        XCTAssertEqual(saved.destinations.map(\.creationDate), [destination.creationDate])
    }

    func testPreparedQueuedReplacementRejectsSamePathIdentityChangesWithoutChangingRecord() throws {
        for replaceSource in [true, false] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let source = try LocalTransferResource(url: fixture.source)
            let destination = try LocalTransferResource(url: fixture.destination)
            let id = try fixture.journal.enqueue(
                source: source,
                destinations: [destination],
                verificationMode: .standard,
                cameraSettings: CameraLabelSettings(),
                reportSettings: ReportPrefs()
            )
            let before = try XCTUnwrap(fixture.journal.records.first { $0.id == id })
            let originalPath = replaceSource ? fixture.source : fixture.destination
            try FileManager.default.moveItem(
                at: originalPath,
                to: fixture.root.appendingPathComponent("original-selected-folder", isDirectory: true)
            )
            try FileManager.default.createDirectory(at: originalPath, withIntermediateDirectories: true)

            XCTAssertThrowsError(try fixture.journal.replaceQueued(
                id: id,
                source: source,
                destinations: [destination],
                verificationMode: .thorough,
                cameraSettings: CameraLabelSettings(),
                reportSettings: ReportPrefs(),
                generateASCMHL: false
            ), replaceSource ? "A replacement source at the same path must be rejected" :
                "A replacement destination at the same path must be rejected")

            let after = try XCTUnwrap(fixture.journal.records.first { $0.id == id })
            XCTAssertEqual(try canonical(after), try canonical(before))
        }
    }

    func testPreparedReadOperationsRejectAChangedJournalResourceSnapshot() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = try LocalTransferResource(url: fixture.source)
        let destination = try LocalTransferResource(url: fixture.destination)
        let id = try fixture.journal.enqueue(
            source: source,
            destinations: [destination],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs()
        )
        let replacementSource = fixture.root.appendingPathComponent("reader-b/NO NAME", isDirectory: true)
        let replacementDestination = fixture.root.appendingPathComponent("Backup Two", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementSource, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacementDestination, withIntermediateDirectories: true)
        try fixture.journal.replaceQueued(
            id: id,
            sourceURL: replacementSource,
            destinationURLs: [replacementDestination],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(),
            generateASCMHL: true
        )
        let expectedResources = [source, destination]

        XCTAssertThrowsError(try fixture.journal.prepareToRun(id: id, expectedResources: expectedResources)) { error in
            guard let journalError = error as? LocalTransferJournalError,
                  case .invalidState = journalError else {
                return XCTFail("Expected a changed resource snapshot to be rejected before resolution, got \(error)")
            }
        }
        XCTAssertThrowsError(try fixture.journal.prepareSourceForEjection(id: id, expectedResources: expectedResources)) { error in
            guard let journalError = error as? LocalTransferJournalError,
                  case .invalidState = journalError else {
                return XCTFail("Expected a changed resource snapshot to be rejected before resolution, got \(error)")
            }
        }
        XCTAssertThrowsError(try fixture.journal.staleResourceIndexes(id: id, expectedResources: expectedResources)) { error in
            guard let journalError = error as? LocalTransferJournalError,
                  case .invalidState = journalError else {
                return XCTFail("Expected a changed resource snapshot to be rejected before resolution, got \(error)")
            }
        }
        XCTAssertEqual(fixture.journal.records.first?.source.url, replacementSource)
        XCTAssertEqual(fixture.journal.records.first?.destinations.map(\.url), [replacementDestination])
    }

    func testDelayedReconnectCannotUndoStartOrSucceedAfterRemoval() throws {
        for start in [true, false] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let journal = fixture.journal
            let id = try journal.enqueue(sourceURL: fixture.source, destinationURLs: [fixture.destination],
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
            let snapshot = try XCTUnwrap(journal.records.first)
            if start { try journal.markRunning(id: id) }
            else { try journal.removeQueued(id: id) }

            let file = fixture.root.appendingPathComponent("journal.json")
            let before = try Data(contentsOf: file)
            XCTAssertThrowsError(try journal.reauthorize(snapshot: snapshot, resourceIndex: 1,
                                                        newURL: fixture.destination)) { error in
                guard case .invalidState = error as? LocalTransferJournalError else {
                    return XCTFail("Expected a stale transfer, got \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: file), before)
            if start {
                XCTAssertEqual(journal.records.first?.state, .running)
                XCTAssertNotNil(journal.records.first?.startedAt)
            } else {
                XCTAssertTrue(journal.records.isEmpty)
            }
        }
    }

    func testReconnectOfOriginalSourceRejectsChangedBackupButPreservesSettingsEdits() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let journal = fixture.journal
        let id = try journal.enqueue(sourceURL: fixture.source, destinationURLs: [fixture.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        let original = try XCTUnwrap(journal.records.first)
        // An edit that kept the exact bookmarks should survive the delayed reconnect.
        try journal.replaceQueued(id: id, source: original.source, destinations: original.destinations,
            verificationMode: .thorough, cameraSettings: .init(), reportSettings: .init(), generateASCMHL: true)
        let edited = try XCTUnwrap(journal.records.first)
        try journal.reauthorize(snapshot: original, resourceIndex: 0, newURL: fixture.source)
        let refreshed = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(refreshed.verificationMode, .thorough)
        XCTAssertTrue(refreshed.generateASCMHL)
        XCTAssertEqual(refreshed.revision, (edited.revision ?? 0) + 1)

        let other = fixture.root.appendingPathComponent("Other/Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try journal.replaceQueued(id: id, source: refreshed.source, destinations: [LocalTransferResource(url: other)],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(), generateASCMHL: false)
        let replacement = try XCTUnwrap(journal.records.first)
        XCTAssertThrowsError(try journal.reauthorize(snapshot: refreshed, resourceIndex: 0, newURL: fixture.source))
        XCTAssertEqual(try canonical(XCTUnwrap(journal.records.first)), try canonical(replacement))
    }

    func testBothBackupsMustReconnectBeforeRetryCanUseTheNewBookmarks() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let second = fixture.root.appendingPathComponent("Second/Backup", isDirectory: true)
        let other = fixture.root.appendingPathComponent("Other/Backup", isDirectory: true)
        for folder in [second, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let id = try fixture.journal.enqueue(sourceURL: fixture.source,
            destinationURLs: [fixture.destination, second], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        var record = try XCTUnwrap(fixture.journal.records.first)
        record.state = .interrupted
        // The saved identities are correct, but the bookmarks now resolve elsewhere.
        let wrong = try LocalTransferResource(url: other)
        record.destinations = try record.destinations.map { folder in
            let data = try JSONEncoder().encode(folder)
            var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            saved["bookmark"] = wrong.bookmark.base64EncodedString()
            return try JSONDecoder().decode(LocalTransferResource.self, from: JSONSerialization.data(withJSONObject: saved))
        }
        let file = fixture.root.appendingPathComponent("interrupted.json")
        try JSONEncoder().encode([record]).write(to: file)
        let journal = TransferJournal(fileURL: file)
        XCTAssertEqual(try journal.staleResourceIndexes(id: id), [1, 2])
        XCTAssertThrowsError(try journal.reauthorize(id: id, resourceIndex: 2, newURL: other))
        try journal.reauthorize(id: id, resourceIndex: 1, newURL: fixture.destination)
        let partial = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(try journal.staleResourceIndexes(id: id), [2])
        XCTAssertThrowsError(try journal.requeue(id: id))

        try journal.reauthorize(snapshot: partial, resourceIndex: 2, newURL: second)
        let ready = try XCTUnwrap(journal.records.first)
        let current = [ready.source] + ready.destinations
        XCTAssertEqual(try journal.staleResourceIndexes(id: id, expectedResources: current), [])
        XCTAssertThrowsError(try journal.requeue(id: id, expectedResources: [partial.source] + partial.destinations))
        XCTAssertThrowsError(try journal.requeue(id: id, expectedResources: current,
                                                 expectedRevision: (ready.revision ?? 0) &+ 1))
        XCTAssertEqual(journal.records.count, 1)
        let retry = try journal.requeue(id: id, expectedResources: current, expectedRevision: ready.revision ?? 0)
        XCTAssertEqual(journal.records.map(\.id), [retry, id])
        XCTAssertEqual(journal.records.first?.retryOf, id)
        XCTAssertEqual(journal.records.first?.destinations.map(\.bookmark), ready.destinations.map(\.bookmark))
        XCTAssertEqual(journal.records.last?.state, .interrupted)
    }

    private func canonical(_ record: LocalTransferRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(record)
    }
}

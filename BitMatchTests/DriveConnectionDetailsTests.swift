import XCTest
import BitMatchEngine
@testable import BitMatch

@MainActor
final class DriveConnectionDetailsTests: XCTestCase {
    private final class Provider: DriveConnectionInfoProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var requested: [URL] = []
        var calls: [URL] { lock.withLock { requested } }
        let blocked: URL?
        let started = XCTestExpectation(description: "Lookup entered")
        let release = DispatchSemaphore(value: 0)

        init(blocked: URL? = nil) { self.blocked = blocked }

        func connectionInfo(for url: URL) -> DriveConnectionInfo? {
            lock.withLock { requested.append(url) }
            if url == blocked {
                started.fulfill()
                // A test failure cannot leave the test process blocked.
                guard release.wait(timeout: .now() + 10) == .success else { return nil }
            }
            return url.lastPathComponent == "Unknown" ? nil : .usb2HighSpeed
        }
    }

    func testOnlySelectedKnownConnectionsAppearInSelectionOrder() async {
        let provider = Provider()
        let model = DriveConnectionDetailsModel(provider: provider)
        let first = URL(fileURLWithPath: "/Volumes/Backup A/Card")
        let unknown = URL(fileURLWithPath: "/Volumes/Unknown")
        let second = URL(fileURLWithPath: "/Volumes/Backup B")
        await model.refresh(destinations: [first, unknown, second])
        XCTAssertEqual(provider.calls, [first, unknown, second])
        XCTAssertEqual(model.rows.map(\.url), [first, second])
        XCTAssertEqual(model.rows.map(\.title), ["Backup A", "Backup B"])
        XCTAssertTrue(model.rows.allSatisfy { $0.connection == .usb2HighSpeed })
        XCTAssertEqual(model.rows.first?.connectionLabel, "USB 2 connection (480 Mb/s)")
    }

    func testAReaderLimitOrSharedHubCannotBecomeTheDrivesOwnSpeed() async {
        struct Links: DriveConnectionInfoProviding {
            let input: DriveConnectionInfo?
            func connectionInfo(for url: URL) -> DriveConnectionInfo? {
                url.lastPathComponent == "Card" ? input : .usbLink(rate: 10_000_000_000, devices: [1, 2])
            }
        }
        let card = URL(fileURLWithPath: "/Volumes/Card")
        let backup = URL(fileURLWithPath: "/Volumes/Shuttle")
        let fast: UInt64 = 10_000_000_000
        let cases: [(DriveConnectionInfo?, UInt64?)] = [
            (.usb2HighSpeed, nil),
            (.usbLink(rate: fast, devices: [2, 3]), nil),
            (.usbLink(rate: fast, devices: [4, 5]), fast),
            (.sd(mode: "SDR104"), fast),
            (nil, fast)
        ]
        for (input, expected) in cases {
            let model = DriveConnectionDetailsModel(provider: Links(input: input))
            await model.refresh(destinations: [card, backup])
            XCTAssertEqual(model.singleBackupRate(source: card, destinations: [backup]), expected)
            XCTAssertNil(model.singleBackupRate(source: card, destinations: [backup, backup]))
            XCTAssertNil(model.singleBackupRate(source: card, destinations: []))
        }
    }

    func testSupersededLookupCannotPublishOverNewSelection() async {
        let old = URL(fileURLWithPath: "/Volumes/Old")
        let new = URL(fileURLWithPath: "/Volumes/New")
        let provider = Provider(blocked: old)
        let model = DriveConnectionDetailsModel(provider: provider)
        let oldTask = Task { await model.refresh(destinations: [old]) }
        defer { provider.release.signal(); oldTask.cancel(); model.clear() }
        await fulfillment(of: [provider.started], timeout: 5)
        await model.refresh(destinations: [new])
        XCTAssertEqual(model.rows.map(\.url), [new])
        provider.release.signal()
        await oldTask.value
        XCTAssertEqual(model.rows.map(\.url), [new])
        XCTAssertEqual(provider.calls, [old, new])
    }

    func testClearDropsPendingResultAndStopsLaterSelectedLookups() async {
        let old = URL(fileURLWithPath: "/Volumes/Old")
        let later = URL(fileURLWithPath: "/Volumes/Later")
        let provider = Provider(blocked: old)
        let model = DriveConnectionDetailsModel(provider: provider)
        let task = Task { await model.refresh(destinations: [old, later]) }
        defer { provider.release.signal(); task.cancel(); model.clear() }
        await fulfillment(of: [provider.started], timeout: 5)
        model.clear()
        provider.release.signal()
        await task.value
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(provider.calls, [old])
    }

    func testParentTaskCancellationDropsPendingResultAndStopsLaterLookups() async {
        let old = URL(fileURLWithPath: "/Volumes/Old")
        let later = URL(fileURLWithPath: "/Volumes/Later")
        let provider = Provider(blocked: old)
        let model = DriveConnectionDetailsModel(provider: provider)
        let task = Task { await model.refresh(destinations: [old, later]) }
        defer { provider.release.signal(); task.cancel(); model.clear() }
        await fulfillment(of: [provider.started], timeout: 5)
        task.cancel()
        provider.release.signal()
        await task.value
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(provider.calls, [old])
    }

    func testEmptySelectionClearsKnownHintWithoutAnotherLookup() async {
        let provider = Provider()
        let model = DriveConnectionDetailsModel(provider: provider)
        let destination = URL(fileURLWithPath: "/Volumes/Backup")
        await model.refresh(destinations: [destination])
        XCTAssertEqual(model.rows.count, 1)
        await model.refresh(destinations: [])
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(provider.calls, [destination])
    }

    func testChangedMountAtSamePathDoesNotInheritPriorConnection() async throws {
        let provider = Provider()
        let model = DriveConnectionDetailsModel(provider: provider)
        let url = FileManager.default.temporaryDirectory
        let actual = try XCTUnwrap(url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        await model.refresh(destinations: [url], expectedVolumes: [url: actual])
        XCTAssertEqual(model.rows.count, 1)
        await model.refresh(destinations: [url], expectedVolumes: [url: UUID().uuidString])
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(provider.calls, [url])
    }
}

@MainActor
final class DriveConnectionSelectionTests: XCTestCase {
    func testSelectionUsesMountAndVolumeIdentityNotMatchingNames() {
        func volume(_ name: String, id: String?) -> ConnectedDrivesPresentation.Volume {
            .init(name: "Untitled", url: URL(fileURLWithPath: "/Volumes/" + name, isDirectory: true),
                  totalBytes: nil, freeBytes: nil, isRemovable: true, isInternal: false, volumeID: id)
        }
        let card = volume("Untitled", id: UUID().uuidString)
        let backup = volume("Untitled 1", id: UUID().uuidString)
        let unknown = volume("Other", id: nil)
        let urls = [backup.url.appendingPathComponent("Shoot"), backup.url, unknown.url]
        let selected = DriveConnectionDetailsSection.Selection.make(volumes: [card, backup, unknown],
            source: card.url.appendingPathComponent("DCIM"), backups: urls)
        XCTAssertTrue(selected.map(\.role) == ["Source", "Backup 1"])
        XCTAssertTrue(selected.map(\.mount) == [card.url, backup.url])
        XCTAssertTrue(DriveConnectionDetailsSection.Selection.make(volumes: [card], source: nil, backups: urls).isEmpty)
        let replacement = volume("Untitled 1", id: UUID().uuidString)
        XCTAssertTrue(selected != DriveConnectionDetailsSection.Selection.make(volumes: [card, replacement],
            source: card.url, backups: urls))
    }
}

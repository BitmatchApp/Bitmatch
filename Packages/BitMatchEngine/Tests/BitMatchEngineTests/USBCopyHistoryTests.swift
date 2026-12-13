import Foundation
import Synchronization
import XCTest
@testable import BitMatchEngine

/// Real journal and local bookmark handling. The rows, speeds and link
/// readings are synthetic, so this never needs a USB device or large payload.
final class USBCopyHistoryTests: XCTestCase {
    private let usb2: UInt64 = 480_000_000
    private let usb5: UInt64 = 5_000_000_000
    private let usb10: UInt64 = 10_000_000_000

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source: URL
        let backup: URL
        let volume: UUID
        let journal: TransferJournal

        init() throws {
            source = root.appendingPathComponent("Card")
            backup = root.appendingPathComponent("Backup")
            for url in [source, backup] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let id = try XCTUnwrap(backup.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
            volume = try XCTUnwrap(UUID(uuidString: id))
            journal = TransferJournal(fileURL: root.appendingPathComponent("history.json"))
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func finish(link: UInt64?, mbps: Int64, seconds: Int64 = 10, files: Int = 1,
                    reused: Bool = false, recopy: Bool = false, issues: Bool = false,
                    multi: Bool = false, byteError: Int64 = 0,
                    writes: [BackupWriteMeasurement]? = nil) throws -> LocalTransferRecord {
            var backups = [backup]
            let count = multi ? 2 : max(1, writes?.count ?? 1)
            for index in 1..<count {
                let other = root.appendingPathComponent("Other\(index)")
                try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
                backups.append(other)
            }
            let id = try journal.enqueue(sourceURL: source, destinationURLs: backups, verificationMode: .standard,
                cameraSettings: .init(), reportSettings: .init(makeReport: false), generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: Array(repeating: files, count: backups.count))
            let size = mbps * 1_000_000 * seconds / Int64(files)
            var rows: [ResultRow] = []
            for destination in backups {
                for n in 0..<files {
                    rows.append(ResultRow(path: source.appendingPathComponent("\(n).mov").path,
                        status: ResultOutcome.verified.statusText, size: size, checksum: "fixture",
                        destination: destination.lastPathComponent,
                        destinationPath: destination.appendingPathComponent("\(n).mov").path,
                        wasReused: reused, recopyOutcome: recopy ? "recovered" : nil))
                }
            }
            try journal.finish(id: id, results: rows, summary: "Fixture", hadIssues: issues,
                performanceTelemetry: .init(copyDurationSeconds: Double(seconds), verifyDurationSeconds: 250,
                    copyBytes: Int64(rows.count) * size + byteError), copyUSBLinkRate: link, backupWrites: writes)
            return try XCTUnwrap(journal.records.first { $0.id == id })
        }
    }

    func testConcurrentWritesAndFlushesCountOnceAndExcludeIdleGaps() throws {
        let time = Mutex<TimeInterval>(0)
        let fast = BackupWriteClock { time.withLock { $0 } }
        let slow = BackupWriteClock { time.withLock { $0 } }
        slow.measure(bytes: 600_000_000) {
            fast.measure(bytes: 300_000_000) {
                time.withLock { $0 = 1 }
                fast.measure(bytes: 300_000_000) {
                    XCTAssertNil(fast.measurement)
                    time.withLock { $0 = 2 }
                }
            }
            time.withLock { $0 = 12 }
        }
        time.withLock { $0 = 60 }
        fast.measure(bytes: 0) { time.withLock { $0 = 61 } }
        XCTAssertEqual(fast.measurement?.seconds, 3)
        XCTAssertEqual(fast.measurement?.measuredRate, 200_000_000)
        XCTAssertEqual(slow.measurement?.measuredRate, 50_000_000)
        XCTAssertThrowsError(try fast.measure(bytes: 0) { throw CocoaError(.fileWriteUnknown) })
        XCTAssertNil(fast.measurement)
    }

    func testThreeDifferentDrivesKeepTheirOwnRatesAfterReload() throws {
        let f = try Fixture(); defer { f.remove() }
        let measurements = [
            BackupWriteMeasurement(bytes: 2_100_000_000, seconds: 3, usbLinkRate: usb10),
            BackupWriteMeasurement(bytes: 2_100_000_000, seconds: 60, usbLinkRate: usb2),
            BackupWriteMeasurement(bytes: 2_100_000_000, seconds: 14, usbLinkRate: usb5, sharedUSBPath: true)
        ]
        let run = try f.finish(link: nil, mbps: 210, writes: measurements)
        XCTAssertEqual(run.backupWrites, measurements)
        XCTAssertNil(run.copyUSBLinkRate)
        // Three temporary folders share a physical volume. No triple vote.
        XCTAssertNil(USBCopyHistory(records: [run]).reading(volume: f.volume, link: usb10, mode: .standard, workload: nil))
        // Simulate distinct volumes only in the local test decoder.
        let ids = [f.volume, UUID(), UUID()]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(run)) as? [String: Any])
        var destinations = try XCTUnwrap(json["destinations"] as? [[String: Any]])
        for i in destinations.indices { destinations[i]["volumeID"] = ids[i].uuidString }
        json["destinations"] = destinations
        let multi = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: json))
        let solo = try f.finish(link: usb10, mbps: 123)
        let history = USBCopyHistory(records: [solo, multi])
        for i in ids.indices {
            let reading = try XCTUnwrap(history.reading(volume: ids[i], link: try XCTUnwrap(measurements[i].usbLinkRate),
                mode: .standard, workload: .large, preferred: .activeWrites))
            XCTAssertEqual(reading.current?.bytesPerSecond, [700_000_000, 35_000_000, 150_000_000][i])
            XCTAssertEqual(reading.current?.count, 1)
            XCTAssertEqual(reading.basis, i == 2 ? .sharedWrites : .activeWrites)
        }
        let single = try XCTUnwrap(history.reading(volume: f.volume, link: usb10, mode: .standard, workload: .large))
        XCTAssertEqual(single.current?.bytesPerSecond, 123_000_000)
        XCTAssertEqual(single.basis, .singleCopy)
        let slower = try XCTUnwrap(history.reading(volume: f.volume, link: usb2, mode: .standard,
            workload: .large, preferred: .activeWrites))
        XCTAssertNil(slower.current)
        XCTAssertEqual(slower.faster?.bytesPerSecond, 700_000_000)
        XCTAssertNil(try f.finish(link: nil, mbps: 210, reused: true, writes: measurements).backupWrites)
        XCTAssertNil(try f.finish(link: nil, mbps: 210, issues: true, writes: measurements).backupWrites)
        XCTAssertNil(try f.finish(link: nil, mbps: 209, writes: measurements).backupWrites)
        let invalid = [BackupWriteMeasurement(bytes: 2_100_000_000, seconds: .nan)] + measurements.dropFirst()
        XCTAssertNil(try f.finish(link: nil, mbps: 210, writes: Array(invalid)).backupWrites)
    }

    func testLinkSpecificHistoryPersistsAndOnlyRecommendsMeasuredBenefits() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.finish(link: usb2, mbps: 38)
        try f.finish(link: usb5, mbps: 403)
        try f.finish(link: usb10, mbps: 742)
        let data = try Data(contentsOf: f.root.appendingPathComponent("history.json"))
        let records = try JSONDecoder().decode([LocalTransferRecord].self, from: data)
        let history = USBCopyHistory(records: records)
        let slow = try XCTUnwrap(history.reading(volume: f.volume, link: usb2, mode: .standard, workload: .large))
        XCTAssertEqual(slow.current?.bytesPerSecond, 38_000_000)
        XCTAssertEqual(slow.faster?.linkBitsPerSecond, usb10)
        XCTAssertEqual(slow.faster?.bytesPerSecond, 742_000_000)
        let mid = history.reading(volume: f.volume, link: usb5, mode: .standard, workload: nil)
        XCTAssertEqual(mid?.current?.bytesPerSecond, 403_000_000)
        XCTAssertEqual(mid?.faster?.linkBitsPerSecond, usb10)
        let fast = history.reading(volume: f.volume, link: usb10, mode: .standard, workload: .large)
        XCTAssertEqual(fast?.current?.count, 1)
        XCTAssertNil(fast?.faster)
        XCTAssertNil(history.reading(volume: UUID(), link: usb2, mode: .standard, workload: .large))
        XCTAssertNil(history.reading(volume: f.volume, link: usb2, mode: .paranoid, workload: .large))
        XCTAssertNil(history.reading(volume: f.volume, link: 0, mode: .standard, workload: nil))
    }

    func testNoUSB2GuessAndNoAdviceIfFasterLinkDidNotBeatTheCurrentCeiling() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.finish(link: usb10, mbps: 220)
        let history = USBCopyHistory(records: f.journal.records)
        let slow = history.reading(volume: f.volume, link: usb2, mode: .standard, workload: nil)
        XCTAssertNil(slow?.current)
        XCTAssertEqual(slow?.faster?.bytesPerSecond, 220_000_000)
        XCTAssertNil(history.reading(volume: f.volume, link: usb5, mode: .standard, workload: nil))
    }

    func testOnlyTenRecentComparableCopiesWithMoreWeightOnNewest() throws {
        let f = try Fixture(); defer { f.remove() }
        var records: [LocalTransferRecord] = []
        for index in 0...10 {
            var record = try f.finish(link: usb10, mbps: index == 0 ? 990 : index == 10 ? 300 : 100)
            record.endedAt = Date(timeIntervalSinceNow: Double(index - 100))
            records.append(record)
        }
        records.append(try f.finish(link: usb10, mbps: 10, files: 200))
        records.append(try f.finish(link: usb10, mbps: 140, files: 140))
        let history = USBCopyHistory(records: records)
        let avg = try XCTUnwrap(history.reading(volume: f.volume, link: usb10, mode: .standard,
                                                workload: .large)?.current)
        XCTAssertEqual(avg.count, 10)
        let weight = (1 - pow(0.85, 10.0)) / 0.15
        XCTAssertEqual(avg.bytesPerSecond, 100_000_000 + 200_000_000 / weight, accuracy: 0.1)
        XCTAssertEqual(history.reading(volume: f.volume, link: usb10, mode: .standard, workload: .small)?
            .current?.bytesPerSecond, 10_000_000)
        XCTAssertEqual(history.reading(volume: f.volume, link: usb10, mode: .standard, workload: nil)?.workload, .medium)
        XCTAssertNil(history.reading(volume: f.volume, link: usb10, mode: .standard, workload: nil,
                                     now: Date(timeIntervalSinceNow: 181 * 86_400)))
    }

    func testBadOrMissingAdvisoriesCannotAffectHistoryOrCreateAReading() throws {
        let f = try Fixture(); defer { f.remove() }
        let clean = try f.finish(link: nil, mbps: 38)
        XCTAssertEqual(clean.state, .completed)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(clean)) as? [String: Any])
        XCTAssertNil(object["copyUSBLinkRate"])
        object["copyUSBLinkRate"] = "not a USB rate"
        let decoded = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.copyUSBLinkRate)
        XCTAssertEqual(decoded.state, .completed)
        try f.finish(link: usb2, mbps: 38, reused: true)
        try f.finish(link: usb2, mbps: 38, recopy: true)
        try f.finish(link: usb2, mbps: 38, issues: true)
        try f.finish(link: usb2, mbps: 38, multi: true)
        try f.finish(link: usb2, mbps: 38, byteError: 1)
        try f.finish(link: 481_000_000, mbps: 38)
        XCTAssertTrue(f.journal.records.allSatisfy { $0.copyUSBLinkRate == nil })
        try f.finish(link: usb2, mbps: 900)
        try f.finish(link: usb2, mbps: 38, seconds: 1)
        try f.finish(link: usb2, mbps: 2)
        let history = USBCopyHistory(records: f.journal.records)
        XCTAssertNil(history.reading(volume: f.volume, link: usb2, mode: .standard, workload: nil))
    }
}

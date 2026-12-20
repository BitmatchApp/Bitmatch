#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import CryptoKit
import Foundation
import XCTest
@testable import BitMatchEngine

final class InterruptedCopyTrialTests: XCTestCase {
    private let clip = Data(repeating: 27, count: 1_048_596) + Data(repeating: 101, count: 67_011)
    private let offset = 1_048_583

    private func makeTrial(donor: Bool = true) throws -> InterruptedCopyTrial {
        let trial = try InterruptedCopyTrial.interrupt(clip: clip, after: offset, stageDonor: donor)
        let directory = trial.workspace
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return trial
    }

    func testRestartAndBothRecoveryPlansMatchOriginalAcrossUnalignedBoundary() throws {
        for mode in InterruptedCopyTrial.Mode.allCases {
            let trial = try makeTrial()
            let ticket = try JSONEncoder().encode(trial)
            XCTAssertFalse(String(decoding: ticket, as: UTF8.self).contains("workspace"))
            let restored = try JSONDecoder().decode(InterruptedCopyTrial.self, from: ticket)
            let result = try restored.recover(mode)
            XCTAssertEqual(result.digest, Data(SHA256.hash(data: clip)))
            XCTAssertEqual(result.sourcePayloadBytes + result.donorPayloadBytes + result.prefixBytes, Int64(clip.count))
            XCTAssertEqual(result.prefixBytes, mode == .restart ? 0 : Int64(offset))
            XCTAssertEqual(result.donorPayloadBytes, mode == .relaySuffix ? Int64(clip.count - offset) : 0)
            XCTAssertEqual(try Data(contentsOf: trial.workspace.appendingPathComponent("card")), clip)
            XCTAssertEqual(try Data(contentsOf: trial.workspace.appendingPathComponent("primary")), clip)
            XCTAssertEqual(try Data(contentsOf: trial.workspace.appendingPathComponent("partial")), clip.prefix(offset))
            XCTAssertEqual(try Data(contentsOf: trial.workspace.appendingPathComponent("recovered")), clip)
            XCTAssertThrowsError(try trial.recover(mode), "Never reuse an output, even an identical one")
        }
    }

    func testNoTrustByNameOrLengthAndNoUnauthorisedDonor() throws {
        let noPrimary = try makeTrial(donor: false)
        try clip.write(to: noPrimary.workspace.appendingPathComponent("primary"), options: .withoutOverwriting)
        XCTAssertThrowsError(try noPrimary.recover(.relaySuffix))
        for name in ["partial", "card", "primary", "checkpoint.json"] {
            let trial = try makeTrial()
            let item = trial.workspace.appendingPathComponent(name)
            let original = try Data(contentsOf: item)
            var changed = original
            changed[changed.endIndex - 1] ^= 0xff
            try changed.write(to: item)
            XCTAssertThrowsError(try trial.recover(.relaySuffix), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: trial.workspace.appendingPathComponent("recovered").path))
            XCTAssertEqual(try Data(contentsOf: item), changed)
            try original.write(to: item, options: .atomic)
            if name != "checkpoint.json" {
                XCTAssertThrowsError(try trial.recover(.relaySuffix), "Same bytes at a new identity")
            }
        }
    }

    func testChangedDuringReadbackAndExistingNamesAreNeverAccepted() throws {
        for leaf in ["recovered", "partial", "primary", "card", "checkpoint.json"] {
            let trial = try makeTrial()
            var didInject = false
            XCTAssertThrowsError(try trial.recover(.relaySuffix, beforeReadback: {
                let url = trial.workspace.appendingPathComponent(leaf)
                let writer = try FileHandle(forWritingTo: url)
                try writer.write(contentsOf: Data([0xFA]))
                try writer.close()
                didInject = true
            }))
            XCTAssertTrue(didInject)
        }
        let trial = try makeTrial()
        let occupied = trial.workspace.appendingPathComponent("recovered")
        let keep = Data("another crew's clip".utf8)
        try keep.write(to: occupied, options: .withoutOverwriting)
        XCTAssertThrowsError(try trial.recover(.reusePrefix))
        XCTAssertEqual(try Data(contentsOf: occupied), keep)
    }

    func testChangedCardTailCannotPassOnTheStrengthOfAValidDonorAndOutput() throws {
        let staged = try makeTrial()
        let ticket = try JSONEncoder().encode(staged)
        let trial = try JSONDecoder().decode(InterruptedCopyTrial.self, from: ticket)
        let card = trial.workspace.appendingPathComponent("card")
        let attempt = UUID()
        let output = trial.workspace.appendingPathComponent("recovered-" + attempt.uuidString)
        var reachedReadback = false

        // The donor can produce every right byte even when the original has
        // since changed outside the saved prefix. The card must still be read.
        XCTAssertThrowsError(try trial.recover(.relaySuffix, freshAttempt: attempt, afterPrefix: {
            let handle = try FileHandle(forWritingTo: card)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(self.clip.count - 1))
            try handle.write(contentsOf: Data([0xFA]))
            try handle.synchronize()
        }, beforeReadback: {
            reachedReadback = true
        }))
        XCTAssertTrue(reachedReadback)
        XCTAssertEqual(try Data(contentsOf: output), clip)
        XCTAssertEqual(try Data(contentsOf: card).prefix(offset), clip.prefix(offset))
        XCTAssertNotEqual(try Data(contentsOf: card), clip)
        XCTAssertEqual(try Data(contentsOf: trial.workspace.appendingPathComponent("partial")), clip.prefix(offset))
        XCTAssertThrowsError(try trial.recover(.relaySuffix, freshAttempt: UUID()))
    }

    func testSymlinksAndExtraHardLinksAreRejected() throws {
        for leaf in ["recovered", "partial", "card", "checkpoint.json", "primary"] {
            let trial = try makeTrial()
            let url = trial.workspace.appendingPathComponent(leaf)
            let other = trial.workspace.appendingPathComponent("other")
            let keep = Data("untouchable".utf8)
            try keep.write(to: other, options: .withoutOverwriting)
            if leaf != "recovered" { try FileManager.default.removeItem(at: url) }
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
            XCTAssertThrowsError(try trial.recover(.relaySuffix))
            XCTAssertEqual(try Data(contentsOf: other), keep)
        }
        let linked = try makeTrial()
        try FileManager.default.linkItem(at: linked.workspace.appendingPathComponent("partial"),
                                         to: linked.workspace.appendingPathComponent("alias"))
        XCTAssertThrowsError(try linked.recover(.reusePrefix))
    }

    func testCancelAfterPrefixThenRecoverIntoAFreshAttempt() async throws {
        let trial = try makeTrial()
        let work = Task {
            try trial.recover(.relaySuffix, afterPrefix: {
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            _ = try await work.value
            XCTFail("Cancellation was ignored")
        } catch is CancellationError {}
        let interrupted = trial.workspace.appendingPathComponent("recovered")
        XCTAssertEqual(try Data(contentsOf: interrupted), clip.prefix(offset))
        XCTAssertThrowsError(try trial.recover(.reusePrefix))
        let fresh = UUID()
        let result = try trial.recover(.reusePrefix, freshAttempt: fresh)
        XCTAssertEqual(result.digest, Data(SHA256.hash(data: clip)))
        let target = trial.workspace.appendingPathComponent("recovered-" + fresh.uuidString)
        XCTAssertEqual(try Data(contentsOf: target), clip)
        XCTAssertEqual(try Data(contentsOf: interrupted), clip.prefix(offset))
        XCTAssertEqual(try Data(contentsOf: trial.workspace.appendingPathComponent("partial")), clip.prefix(offset))
    }

    func testCancellationAndInvalidOffsets() async throws {
        for n in [-1, 0, clip.count, clip.count + 1] {
            XCTAssertThrowsError(try InterruptedCopyTrial.interrupt(clip: clip, after: n))
        }
        let trial = try makeTrial()
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try trial.recover(.relaySuffix)
        }
        do {
            _ = try await work.value
            XCTFail("Cancelled recovery returned a measurement")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: trial.workspace.appendingPathComponent("recovered").path))
        XCTAssertEqual(try Data(contentsOf: trial.workspace.appendingPathComponent("partial")), clip.prefix(offset))
    }
}
#endif

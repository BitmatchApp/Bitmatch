#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation
import Testing
@testable import BitMatchEngine

struct SourceMediaReviewTests {
    private let attempt = UUID()

    private func file(_ path: String, bytes: Int64 = 0, inode: UInt64 = 42, timestamp: Int64 = 1) -> FileEntry {
        var entry = FileEntry(url: FileManager.default.temporaryDirectory.appendingPathComponent(path),
                              relativePath: path, size: bytes)
        entry.identity = VerifiedFileIdentity(device: 1, inode: inode, size: bytes, modificationSeconds: timestamp,
                                             modificationNanoseconds: 0, changeSeconds: 1, changeNanoseconds: 2)
        return entry
    }

    private func review(_ files: [FileEntry], id: UUID? = nil) throws -> SourceMediaReview {
        try SourceMediaReview(attempt: id ?? attempt, source: .init(files: files, unsupported: []))
    }

    /// Plant: record the examples instead of counting the whole source.
    @Test func oneBoundedSummarySurvivesReorderingAndRelaunch() throws {
        let clips = (1...8).map { file("A/0\($0).MXF", inode: UInt64($0)) }
        let files = clips + [file("B.wav", bytes: 1), file("._A.MOV"), file("B.xml"), file("X.unknown")]
        let first = try review(files)
        #expect(first.checkpoint.inspectedCount == 9)
        #expect(first.checkpoint.emptyCount == 8)
        let concern = try #require(first.concern)
        #expect(concern.contains("8 empty recordings"))
        #expect(concern.contains("01.MXF"))
        #expect(!concern.contains("06.MXF"))
        #expect(concern.contains("and 3 more"))
        #expect(!concern.contains("A/"))
        #expect(first.checkpoint.examples == Array(clips.prefix(5).map(\.relativePath)))
        let data = try JSONEncoder().encode(first.checkpoint)
        #expect(!String(decoding: data, as: UTF8.self).contains(FileManager.default.temporaryDirectory.path))
        let saved = try JSONDecoder().decode(SourceMediaReview.Checkpoint.self, from: data)
        let comparison = try review(Array(files.reversed())).compare(to: saved)
        #expect(comparison.state == .repeatedObservation)
        #expect(comparison.observedEmptyRecording)
        #expect(try review(files, id: UUID()).compare(to: saved).state == .cannotCompare)
        #expect(try review(files, id: UUID()).compare(to: saved).initial == nil)
        #expect(first.compare(to: nil).state == .cannotCompare)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["version"] = 100
        let differentVersion = try JSONDecoder().decode(SourceMediaReview.Checkpoint.self,
                                                         from: JSONSerialization.data(withJSONObject: fields))
        #expect(first.compare(to: differentVersion).state == .cannotCompare)
    }

    /// Plant: a new clean-looking scan replaces an earlier empty recording.
    @Test func incompleteOrChangedInputsNeverClearEarlierConcerns() throws {
        let empty = file("A.MOV")
        let original = try review([empty])
        var missing = empty
        missing.identity = nil
        var inconsistent = empty
        inconsistent.identity = file("A.MOV", bytes: 12).identity
        let link = CardSource.UnsupportedEntry(url: empty.url, relativePath: "link", kind: .symbolicLink)
        let unsupported = try SourceMediaReview(attempt: attempt, source: .init(files: [empty], unsupported: [link]))
        #expect(unsupported.checkpoint.emptyCount == 1)
        let incomplete = try [review([]), review([missing]), review([inconsistent]), review([file("A.MOV", inode: 0)]),
                              review([file("../bad.MOV")]), SourceMediaReview(attempt: attempt, source: nil), unsupported]
        for scan in incomplete {
            #expect(scan.checkpoint.incomplete)
            #expect(scan.compare(to: scan.checkpoint).state == .cannotCompare)
            #expect(scan.compare(to: original.checkpoint).observedEmptyRecording)
        }
        #expect(try review([missing, inconsistent]).checkpoint.emptyCount == 0)
        let nonempty = try review([file("A.MOV", bytes: 20)])
        #expect(nonempty.compare(to: original.checkpoint).state == .cannotCompare)
        #expect(nonempty.compare(to: original.checkpoint).observedEmptyRecording)
        #expect(original.compare(to: nonempty.checkpoint).observedEmptyRecording)
    }

    /// Plant: a restart forgets a finding that was absent from the very first scan.
    @Test func anIntermediateConcernSurvivesAChainOfRechecks() throws {
        let first = try review([file("A.MOV", bytes: 12)])
        let second = try review([file("A.MOV")]).compare(to: first.checkpoint)
        #expect(second.observedEmptyRecording)
        let data = try JSONEncoder().encode(second.checkpointForNextCheck)
        var checkpoint = try JSONDecoder().decode(SourceMediaReview.Checkpoint.self, from: data)
        for scan in [try review([]), first, first] {
            let next = scan.compare(to: checkpoint)
            #expect(next.state == .cannotCompare)
            #expect(next.observedEmptyRecording)
            checkpoint = next.checkpointForNextCheck
            #expect(checkpoint.emptyCount == 1)
            #expect(checkpoint.examples == ["A.MOV"])
        }
        let other = try review([file("A.MOV", bytes: 12)], id: UUID()).compare(to: checkpoint)
        #expect(!other.observedEmptyRecording)
        #expect(other.checkpointForNextCheck.emptyCount == 0)
    }

    @Test func differentFindingsAccumulateWithoutInflatingRepeatCounts() throws {
        var previous = try review([file("A.MOV")]).checkpoint
        #expect(!previous.countsAreLowerBounds)
        for label in ["B.wav", "A.MOV", "C.MXF", "D.MOV", "E.wav", "F.MOV", "F.MOV"] {
            let current = try review([file(label)])
            let summary = current.compare(to: previous).checkpointForNextCheck
            #expect(summary.incomplete && summary.countsAreLowerBounds)
            #expect(current.checkpoint.emptyCount == 1)
            previous = try JSONDecoder().decode(SourceMediaReview.Checkpoint.self, from: JSONEncoder().encode(summary))
        }
        #expect(previous.emptyCount == 6)
        #expect(previous.examples == ["A.MOV", "B.wav", "C.MXF", "D.MOV", "E.wav"])
    }

    @Test func malformedCheckpointsCannotBeCompared() throws {
        let valid = try review([file("A.MOV")]).checkpoint
        let data = try JSONEncoder().encode(valid)
        let original = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let edits: [(String, Any)] = [
            ("emptyCount", -1), ("emptyCount", 2), ("inspectedCount", -1),
            ("fingerprint", "AA=="), ("countsAreLowerBounds", true), ("examples", ["../outside.MOV"]),
            ("examples", [String](repeating: "A.MOV", count: 6))
        ]
        for (key, value) in edits {
            var changed = original
            changed[key] = value
            let encoded = try JSONSerialization.data(withJSONObject: changed)
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(SourceMediaReview.Checkpoint.self, from: encoded)
            }
        }
    }

    /// Plant: ignore raw filename bytes, support files or a changed file identity.
    @Test func theWholeObservationMustMatch() throws {
        let original = file("Café.MOV", bytes: 9)
        let sidecar = file("A.xml", bytes: 20)
        let saved = try review([original, sidecar]).checkpoint
        let changed = [[original], [file("Cafe\u{301}.MOV", bytes: 9), sidecar],
                       [file("Café.MOV", bytes: 9, inode: 50), sidecar],
                       [original, file("A.xml", bytes: 20, timestamp: 2)]]
        for files in changed { #expect(try review(files).compare(to: saved).state == .cannotCompare) }
        let ambiguous = try review([file("A.MOV", bytes: 9), file("a.mov"), file("a.mov")])
        #expect(ambiguous.checkpoint.incomplete)
        #expect(ambiguous.checkpoint.emptyCount == 1)
        let repeated = try review([original, original, file("Reel\\Clip.MOV")]).checkpoint
        #expect(repeated.incomplete)
        #expect(repeated.inspectedCount == 2)
        #expect(repeated.examples == ["Reel\\Clip.MOV"])
        let restored = try JSONDecoder().decode(SourceMediaReview.Checkpoint.self, from: JSONEncoder().encode(repeated))
        #expect(restored.incomplete && restored.emptyCount == 1)
        let scattered = try review([file("A.MOV"), file("B.MOV"), file("A.MOV")]).checkpoint
        let roundTrip = try JSONDecoder().decode(SourceMediaReview.Checkpoint.self, from: JSONEncoder().encode(scattered))
        #expect(roundTrip.incomplete && roundTrip.emptyCount == 2)
        #expect(roundTrip.examples == ["A.MOV", "B.MOV"])
        #expect(try review([file("A.xmp"), file("._clip.wav")]).checkpoint.inspectedCount == 0)
    }

    @Test func cancelledReviewCannotProduceACheckpoint() async throws {
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try review([file("clip.MOV")])
        }
        await #expect(throws: CancellationError.self) { _ = try await worker.value }
    }
}
#endif

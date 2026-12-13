import Testing
import Foundation
@testable import BitMatchEngine

struct ProductionSoundTests {
    @Test func combiningMarksCannotHideCSVDelimiters() {
        let csv = EvidenceWriter.csvRow(["A,\u{301}B", "C\"\u{301}D", "=1+1", "line\r\nbreak"])
        #expect(csv == "\"A,\u{301}B\",\"C\"\"\u{301}D\",'=1+1,\"line\r\nbreak\"\n")
    }

    private func le(_ n: UInt64, _ size: Int = 4) -> Data {
        Data((0..<size).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) })
    }

    private func chunk(_ id: String, _ data: Data) -> Data {
        Data(id.utf8) + le(UInt64(data.count)) + data + Data(repeating: 0, count: data.count % 2)
    }

    private func wav(_ xml: String, large: Bool = false) -> Data {
        let fmt = le(1, 2) + le(2, 2) + le(48000) + le(288000) + le(6, 2) + le(24, 2)
        let bext = Data(repeating: 0, count: 338) + le(172_800_000, 8) + Data(repeating: 0, count: 256)
        var payload = chunk("fmt ", fmt)
        payload += chunk("JUNK", Data([1]))
        payload += chunk("bext", bext)
        payload += large ? Data("data".utf8) + le(0xffffffff) + Data(repeating: 0, count: 6) : chunk("data", Data(repeating: 0, count: 6))
        payload += chunk("iXML", Data(xml.utf8))
        if large {
            let ds = le(UInt64(payload.count + 40), 8) + le(6, 8) + le(1, 8) + le(0)
            return Data("RF64".utf8) + le(0xffffffff) + Data("WAVE".utf8) + chunk("ds64", ds) + payload
        }
        return Data("RIFF".utf8) + le(UInt64(payload.count + 4)) + Data("WAVE".utf8) + payload
    }

    @Test(arguments: [false, true])
    func reportUsesOnlyRecordedCopyAndNoGuessedFields(large: Bool) throws {
        let xml = """
        <BWFXML><PROJECT>My Film</PROJECT><SCENE>5A</SCENE><TAKE>002</TAKE><TAPE>S004</TAPE>
        <SPEED><TIMECODE_RATE>24/1</TIMECODE_RATE><TIMECODE_FLAG>NDF</TIMECODE_FLAG></SPEED>
        <TRACK_LIST><TRACK><NAME>Boom</NAME></TRACK><TRACK><NAME>Lav</NAME></TRACK></TRACK_LIST>
        <NOTE>=Test, "line"</NOTE></BWFXML>
        """
        let fixture = try RecordedFixture(data: wav(xml, large: large))
        defer { fixture.clean() }
        let csv = String(decoding: try ProductionSoundReport.csv(record: fixture.record), as: UTF8.self)
        #expect(csv.contains("Sound/clip.wav,SHA-256 checked,Backup 1,My Film,S004,5A,002,,Boom | Lav,2,48000,24,172800000,24/1,NDF,01:00:00:00"))
        #expect(csv.contains("\"'=Test, \"\"line\"\"\""))
        #expect(csv.split(separator: "\n").count == 2)
    }

    @Test func menuRequiresRecordedSoundAndVerifiedEvidence() throws {
        let sound = try RecordedFixture(name: "mix.WAV")
        defer { sound.clean() }
        let quick = try RecordedFixture(mode: .quick)
        defer { quick.clean() }
        let video = try RecordedFixture(name: "shot.mov")
        defer { video.clean() }
        #expect(ProductionSoundReport.canOfferReport(sound.record))
        #expect(!ProductionSoundReport.canOfferReport(quick.record))
        #expect(!ProductionSoundReport.canOfferReport(video.record))
        var failed = sound.record
        failed.results.removeFirst()
        #expect(!ProductionSoundReport.canOfferReport(failed))
    }

    @Test func noFrameRateNoTimecode() throws {
        let fixture = try RecordedFixture(data: wav("<BWFXML><TAPE>R2</TAPE></BWFXML>"))
        defer { fixture.clean() }
        let csv = String(decoding: try ProductionSoundReport.csv(record: fixture.record), as: UTF8.self)
        #expect(csv.contains("timecode unavailable"))
        #expect(csv.contains("172800000,,,,"))
        #expect(!csv.contains("01:00"))
        try Data("bad".utf8).write(to: fixture.donorFile)
        let changed = String(decoding: try ProductionSoundReport.csv(record: fixture.record), as: UTF8.self)
        #expect(changed.contains("unavailable or checksum changed"))
        #expect(!changed.contains("R2"))
    }

    @Test func dropFrameRolloverAndUnknownFlag() {
        var info = ProductionSoundMetadata()
        info.sampleRate = 48000
        info.samples = 2_882_880
        info.fields = ["TIMECODE_RATE": "30000/1001", "TIMECODE_FLAG": "DF"]
        #expect(info.timecode == "00:01:00;02")
        info.samples = 28_799_971
        #expect(info.timecode == "00:10:00;00")
        info.fields["TIMESTAMP_SAMPLE_RATE"] = "48048"
        #expect(info.timecode == nil)
        info.fields["TIMESTAMP_SAMPLE_RATE"] = nil
        info.fields["TIMECODE_FLAG"] = nil
        #expect(info.timecode == nil)
    }

    @Test func extremeSampleRateDoesNotOverflowTimecodeArithmetic() {
        var info = ProductionSoundMetadata()
        info.sampleRate = Int(UInt32.max)
        info.samples = UInt64(info.sampleRate) * 86_399
        info.fields = ["TIMECODE_RATE": "60000/1001", "TIMECODE_FLAG": "DF"]
        #expect(info.timecode == nil)
    }

    @Test func anotherVerifiedCopyCanSupplyTheReport() throws {
        let fixture = try RecordedFixture(data: wav("<BWFXML><TAPE>ROLL2</TAPE></BWFXML>"))
        defer { fixture.clean() }
        let path = fixture.target.url.appendingPathComponent("Sound/clip.wav")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.donorFile, to: path)
        try FileManager.default.removeItem(at: fixture.donorFile)
        let original = fixture.record
        var record = LocalTransferRecord(id: original.id, createdAt: original.createdAt, source: original.source,
            destinations: [original.destinations[0], fixture.target], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        record.state = .completed
        let row = original.results[0]
        record.results = [row, ResultRow(path: row.path, status: row.status, size: row.size, checksum: row.checksum,
                                         destination: "Backup 2", destinationPath: path.path)]
        let csv = String(decoding: try ProductionSoundReport.csv(record: record), as: UTF8.self)
        #expect(csv.contains("Backup 2,,ROLL2"))
        #expect(csv.split(separator: "\n").count == 2)
    }

    @Test func onlyTheFinalAlignmentByteMayBeAbsent() throws {
        var xml = "<BWFXML><SCENE>9C</SCENE></BWFXML>"
        if xml.utf8.count.isMultiple(of: 2) { xml += " " }
        var bytes = wav(xml)
        bytes.removeLast()
        bytes.replaceSubrange(4..<8, with: le(UInt64(bytes.count - 8)))
        let fixture = try RecordedFixture(data: bytes)
        defer { fixture.clean() }
        let csv = String(decoding: try ProductionSoundReport.csv(record: fixture.record), as: UTF8.self)
        #expect(csv.contains(",9C,"))
        let truncated = try RecordedFixture(data: Data(bytes.dropLast()))
        defer { truncated.clean() }
        let invalid = String(decoding: try ProductionSoundReport.csv(record: truncated.record), as: UTF8.self)
        #expect(invalid.contains("unreadable WAVE metadata"))
    }

    @Test func conflictingTimeReferencesKeepTheSlateAndOmitBothTimes() throws {
        let xml = """
        <BWFXML><TAPE>S07</TAPE><SCENE>28</SCENE><TAKE>3</TAKE><SPEED>
        <TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_HI>0</TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_HI>
        <TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO>125</TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO>
        <TIMECODE_RATE>24/1</TIMECODE_RATE><TIMECODE_FLAG>NDF</TIMECODE_FLAG></SPEED></BWFXML>
        """
        let fixture = try RecordedFixture(data: wav(xml))
        defer { fixture.clean() }
        let csv = String(decoding: try ProductionSoundReport.csv(record: fixture.record), as: UTF8.self)
        #expect(csv.contains("conflicting timestamps"))
        #expect(csv.contains(",S07,28,3,"))
        #expect(csv.contains(",48000,24,,24/1,NDF,,"))
    }

    @Test func malformedMetadataCannotChangeVerification() throws {
        for invalid in [Data("RIFF".utf8), wav("<BWFXML><TAKE>1"), wav("<!DOCTYPE X><BWFXML/>"),
                        wav(String(repeating: "x", count: 1_048_577)), wav("<BWFXML><SCENE>1</SCENE><SCENE>2</SCENE></BWFXML>")] {
            let fixture = try RecordedFixture(data: invalid)
            defer { fixture.clean() }
            let csv = String(decoding: try ProductionSoundReport.csv(record: fixture.record), as: UTF8.self)
            #expect(csv.contains("unreadable WAVE metadata"))
            try BackupRecoveryPlan(record: fixture.record, index: 0).check()
        }
    }
}

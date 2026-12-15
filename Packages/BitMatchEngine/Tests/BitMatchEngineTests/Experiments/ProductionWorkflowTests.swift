#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation
import Testing
@testable import BitMatchEngine

struct ProductionWorkflowTests {
    typealias Preview = ProductionFolderPreview
    typealias Inspection = SourceMediaInspection

    @Test func onlyTheLayoutTravelsBetweenProjects() throws {
        let preview = try Preview(production: "ACME", day: 2, department: .camera("A_CAM"),
                                  roll: "A017", layout: .unitFirst)
        #expect(preview.relativePath == "ACME/CAMERA/A_CAM/DAY_02/A017")
        let data = try JSONEncoder().encode(preview.layout)
        #expect(String(decoding: data, as: UTF8.self) == #""production.v1.unit-first""#)
        let imported = try JSONDecoder().decode(Preview.Layout.self, from: data)
        let sound = try Preview(production: "OTHER", day: 14, department: .sound, roll: "003", layout: imported)
        #expect(sound.relativePath == "OTHER/SOUND/DAY_14/003")
        for invalid in [#""production.v2.unit-first""#, #"{"name":"production.v1.unit-first","root":"/"}"#] {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(Preview.Layout.self, from: Data(invalid.utf8))
            }
        }
    }

    /// Plant: inspect just the first selected backup.
    @Test func collisionOnLastBackupIdentifiesTheConflictingRow() throws {
        let preview = try Preview(production: "Cafe\u{301}", day: 1, department: .sound, roll: "S003")
        let other = ["CAFÉ", "DAY_01", "SOUND", "S002"]
        let first = Preview.Destination(id: UUID(), plannedRoots: [other])
        let second = Preview.Destination(id: UUID(), plannedRoots: [other, ["CAFÉ", "DAY_01", "sound", "s003"]])
        #expect(throws: Preview.ReviewError.collision(destination: second.id, existingIndex: 1)) {
            _ = try preview.reviewedProjectComponents(for: [first, second])
        }
        #expect(throws: Preview.ReviewError.missingDestinations) {
            _ = try preview.reviewedProjectComponents(for: [])
        }
        #expect(throws: Preview.ReviewError.duplicateDestination(first.id)) {
            _ = try preview.reviewedProjectComponents(for: [first, first])
        }
        #expect(throws: Preview.ReviewError.invalidPlan(second.id)) {
            _ = try preview.reviewedProjectComponents(for: [first, .init(id: second.id, plannedRoots: [[".."]])])
        }
        let approved = try preview.reviewedProjectComponents(for: [first, .init(id: second.id, plannedRoots: [])])
        let settings = CameraLabelSettings(destinationPathComponents: approved)
        let resolved = SafetyValidator.destinationRootComponents(source: FileManager.default.temporaryDirectory,
                                                                 settings: settings)
        #expect(resolved.map { Array($0.utf8) } == approved.map { Array($0.utf8) })
    }

    /// Plant: adopt a canonically equivalent path with different bytes.
    @Test func retryRequiresTheReviewedSpellingAndLayout() throws {
        let original = try Preview(production: "Cafe\u{301}", day: 1, department: .sound, roll: "S003")
        let equivalent = try Preview(production: "Café", day: 1, department: .sound, roll: "S003")
        let different = try Preview(production: "Cafe\u{301}", day: 1, department: .sound, roll: "S003", layout: .unitFirst)
        let roots = [Preview.Destination(id: UUID(), plannedRoots: [])]
        let frozen = try original.reviewedProjectComponents(for: roots)
        #expect(try original.reviewedProjectComponents(for: roots, retrying: frozen) == frozen)
        #expect(equivalent.components == frozen)
        for changed in [different, equivalent] {
            #expect(throws: Preview.ReviewError.changedRetryPath) {
                _ = try changed.reviewedProjectComponents(for: roots, retrying: frozen)
            }
        }
    }

    /// Plant: treat only identical folder roots as conflicts.
    @Test func rollLabelsAreOperatorInput() throws {
        let camera = try Preview(production: "ACME", day: 3, department: .camera("A_CAM"), roll: "A017")
        let again = try Preview(production: "ACME", day: 3, department: .camera("A_CAM"), roll: "A017")
        #expect(camera.relativePath == "ACME/DAY_03/CAMERA/A_CAM/A017")
        #expect(camera.relativePath.utf8.elementsEqual(again.relativePath.utf8))
        let sound = try Preview(production: "ACME", day: 3, department: .sound, roll: "S003")
        #expect(sound.relativePath == "ACME/DAY_03/SOUND/S003")
        let padded = try Preview(production: "ACME", day: 3, department: .sound, roll: "017")
        let short = try Preview(production: "ACME", day: 3, department: .sound, roll: "17")
        #expect(try padded.firstConflict(in: [short.components, sound.components, camera.components]) == nil)
        #expect(try camera.firstConflict(in: [sound.components, camera.components]) == 1)
        #expect(try camera.firstConflict(in: [camera.components + ["X"]]) == 0)
        #expect(try camera.firstConflict(in: [Array(camera.components.dropLast())]) == 0)
        #expect(try camera.firstConflict(in: [["acme", "DAY_03", "camera", "a_cam", "a017"]]) == 0)
        #expect(throws: Preview.InvalidField.existingPlan) { _ = try camera.firstConflict(in: [[]]) }
    }

    @Test func unicodeChecksDoNotRewriteAnOperatorLabel() throws {
        let label = "Cafe\u{301}"
        let preview = try Preview(production: label, day: 101, department: .sound, roll: "003")
        #expect(preview.components[0].utf8.elementsEqual(label.utf8))
        #expect(try preview.firstConflict(in: [["CAFÉ", "DAY_101", "SOUND", "003"]]) == 0)
        #expect(throws: Preview.InvalidField.day) {
            _ = try Preview(production: "ACME", day: 0, department: .sound, roll: "003")
        }
        #expect(throws: Preview.InvalidField.camera) {
            _ = try Preview(production: "ACME", day: 1, department: .camera(""), roll: "003")
        }
        #expect(throws: Preview.InvalidField.production) {
            _ = try Preview(production: "../ACME", day: 1, department: .sound, roll: "003")
        }
        _ = try Preview(production: String(repeating: "é", count: 100), day: 1, department: .sound, roll: "003")
    }

    @Test(arguments: ["", ".", "..", "A.", "A ", " A", "a/b", "a\\b", "A:B", "a%2Fb", "%252F", "a／b",
                      "a∕b", "A⧸B", "A⧹B", "A∶B", "A꞉B", "A╱B", "A╲B", "A\u{200B}", "A\u{feff}", "a\nb", "a\0",
                      "CON", "com1.mix", "LPT2", "Nul.wav", "_017", "A__017", "A017_", "A_.._017", "A_._017",
                      "con .txt", "A|B", "A*B", "A?B", String(repeating: "é", count: 101)])
    func invalidRollIsNeverSilentlyRepaired(_ roll: String) {
        #expect(throws: Preview.InvalidField.roll) {
            _ = try Preview(production: "ACME", day: 1, department: .sound, roll: roll)
        }
    }

    @Test(arguments: ["DCIM/A.MOV", "clip.a.mXf", "audio.WAV", "A001.R3D", "clip.braw", "001.NEF", "A.CR3", "S.BWF"])
    func measuredEmptyRecordingsRaiseAConcern(_ path: String) {
        #expect(Inspection.inspect(relativePath: path, kind: .regularFile, size: .logicalBytes(0)) == .emptyMedia)
        #expect(Inspection.inspect(relativePath: path, kind: .regularFile, size: .logicalBytes(1)) == .nonemptyMedia)
        #expect(Inspection.inspect(relativePath: path, kind: .regularFile, size: .logicalBytes(-1)) == .unknown)
        #expect(Inspection.inspect(relativePath: path, kind: .regularFile, size: .unavailable) == .unknown)
        #expect(Inspection.inspect(relativePath: path, kind: .regularFile, size: .placeholder) == .unknown)
    }

    @Test func onlyRegularMediaFilesQualify() {
        for path in ["A.MOV.tmp", ".MOV", "media/new.unknown", "DCIM/noextension"] {
            #expect(Inspection.inspect(relativePath: path, kind: .regularFile, size: .logicalBytes(0)) == .unknown)
        }
        for path in ["DCIM/._A.MOV", "A.xmp", "take.txt", "A.xml", "A.MOV.MHL"] {
            #expect(Inspection.inspect(relativePath: path, kind: .regularFile, size: .logicalBytes(0)) == .outsideRule)
        }
        #expect(Inspection.inspect(relativePath: "A.mov", kind: .directory, size: .logicalBytes(0)) == .outsideRule)
        #expect(Inspection.inspect(relativePath: "A.mov", kind: .unsupported(.symbolicLink),
                                   size: .logicalBytes(0)) == .outsideRule)
    }

    #if canImport(Darwin)
    /// Exercise actual directory entries in disposable storage. The provider
    /// placeholder, empty sidecar and directory must never become empty clips.
    @Test func emptyClipFromSyntheticCardWalk() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("bitmatch-empty-clip-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("roll.MOV"), withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("A.MXF"))
        try Data().write(to: root.appendingPathComponent("A.XML"))
        try Data([1]).write(to: root.appendingPathComponent("B.MXF"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("Link.MXF").path, withDestinationPath: "A.MXF")
        let inventory = try CardSource.enumerateSource(base: root)
        #expect(inventory.unsupported.map(\.relativePath) == ["Link.MXF"])
        let flagged = inventory.files.filter {
            Inspection.inspect(relativePath: $0.relativePath, kind: .regularFile, size: .logicalBytes($0.size)) == .emptyMedia
        }
        #expect(flagged.map(\.relativePath) == ["A.MXF"])
        #expect(throws: CloudSourceFilesError.self) {
            _ = try CardSource.enumerateSource(base: root, isDataless: { $0.lastPathComponent == "A.MXF" })
        }
    }
    #endif
}
#endif

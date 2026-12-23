import Foundation
import Testing
@testable import BitMatchEngine

/// No HDE hardware here: the volume's facts are injected as CODEX documents them.
struct HDEVolumeTests {
    private func file(_ path: String, _ size: Int64) -> FileEntry {
        FileEntry(url: URL(fileURLWithPath: "/nowhere/" + path), relativePath: path, size: size)
    }

    private func matches(_ files: [FileEntry], _ type: String, _ path: String, attribute: Bool = false) -> Bool {
        HDEVolume.matches(files, mount: .init(type: type, path: path), announcesHDE: { _ in attribute })
    }

    // Plant: require the exact name, or require every clip to be empty.
    @Test func hdeVolumesAreRecognised() {
        let clip = file("A001/A001C001.mxf", 0), proRes = file("A001/A001C002.mov", 900)
        #expect(matches([clip], "x2xfuse", "/Volumes/A001_hde"))
        #expect(matches([clip, proRes], "CODEXFUSE", "/Volumes/A001_HDE 1"))
        // CODEX's own marking is enough whatever the mount calls itself.
        #expect(matches([clip], "nfs", "/Volumes/A001", attribute: true))
        // Any marked clip counts, not only the first empty one.
        #expect(HDEVolume.matches([clip, file("A001/A001C003.mxf", 0)], mount: nil,
                                  announcesHDE: { $0.lastPathComponent == "A001C003.mxf" }))
    }

    // Plant: tag the refusal as a card that could not be read.
    @Test func aRefusalIsNotACardFault() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hde-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("card"), backup = root.appendingPathComponent("backup")
        for folder in [card, backup] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let clip = card.appendingPathComponent("A001C001.mxf")
        try Data().write(to: clip)
        #expect(setxattr(clip.path, "codex.decodedSize", "9", 1, 0, 0) == 0)
        do {
            _ = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared).performFileOperation(
                sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            Issue.record("An HDE volume was copied")
        } catch {
            #expect((error as NSError).userInfo[ResultFailureReason.userInfoKey] == nil)
            #expect(error.localizedDescription.contains("CODEX HDE"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.path).isEmpty)
    }

    #if !(BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
    /// Without the features that say to keep the card, it can't be turned on.
    @Test func aBuildThatCannotSayKeepTheCardRefuses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hde-off-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("card"), backup = root.appendingPathComponent("backup")
        for folder in [card, backup] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let clip = card.appendingPathComponent("A001C001.mxf")
        try Data().write(to: clip)
        #expect(setxattr(clip.path, "codex.decodedSize", "9", 1, 0, 0) == 0)
        try Data("built".utf8).write(to: card.appendingPathComponent(".codexvfs"))
        var settings = CameraLabelSettings()
        settings.copiesHDE = .init(volumeRoot: card)
        await #expect(throws: HDEVolumeError.self) {
            _ = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared).performFileOperation(
                sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
        }
    }
    #endif

    // Plant: refuse on FUSE alone, on the name alone, or on one broken clip.
    @Test func ordinaryCardsAreNotRefused() {
        let good = file("A001C001.mxf", 900), empty = file("A001C002.mxf", 0)
        #expect(!matches([good], "x2xfuse", "/Volumes/A001"))
        #expect(!matches([good, empty], "x2xfuse", "/Volumes/A001"))
        #expect(!matches([good, empty], "exfat", "/Volumes/A001_hde"))
        #expect(!matches([empty], "udf", "/Volumes/A001"))
        // An ordinary FUSE volume whose only clip is broken.
        #expect(!matches([empty, file("A001C003.mov", 900)], "macfuse", "/Volumes/A001"))
        #expect(!matches([file("notes.txt", 0)], "macfuse", "/Volumes/A001"))
        #expect(!HDEVolume.matches([empty], mount: nil, announcesHDE: { _ in false }))
    }

    // Plant: forget to call the check from the card's file list.
    @Test func theCardListRefusesAnHDEVolume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hde-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("A001C001.mxf"))
        #expect(throws: HDEVolumeError.self) {
            _ = try CardSource.enumerateSource(base: root, mount: { _ in ("CODEXFUSE", "/Volumes/A001_hde") })
        }
        #expect(try CardSource.enumerateSource(base: root).files.count == 1)
        #expect(HDEVolume.mount(of: root)?.type == "apfs")
        let clip = root.appendingPathComponent("A001C001.mxf")
        #expect(!HDEVolume.announcesHDE(clip))
        #expect(setxattr(clip.path, "codex.decodedSize", "9", 1, 0, 0) == 0)
        #expect(HDEVolume.announcesHDE(clip))
        #expect(throws: HDEVolumeError.self) { _ = try CardSource.enumerateSource(base: root) }
    }
}

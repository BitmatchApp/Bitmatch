// ResultDestinationLabelTests.swift
// Promise 3: each file result names the backup it was written to. Found
// in a stress run: files in a backup folder outside /Volumes were labelled
// with a folder two levels above the file, and the outcome screen listed
// the source folder as a backup.
import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

struct ResultDestinationLabelTests {
    private let root = URL(fileURLWithPath: "/Users/someone/Desktop/Card Backups")

    /// Plant: in `TransferCompletion.destinationLabel`, return the old
    /// guess, `file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent`.
    @Test func fileDeepInAFolderBackupIsLabelledWithTheBackupFolder() {
        let file = root.appendingPathComponent("A001/CLIP/C0001.MXF")
        #expect(TransferCompletion.destinationLabel(for: file, roots: [root]) == "Card Backups")
    }

    @Test func driveBackupIsLabelledWithTheDrive() {
        let drive = URL(fileURLWithPath: "/Volumes/SSD 1/Jobs/Smith")
        let file = drive.appendingPathComponent("A001/C0001.MXF")
        #expect(TransferCompletion.destinationLabel(for: file, roots: [drive, root]) == "SSD 1")
    }

    @Test func liveResultRowShowsTheDriveInsteadOfTheDestinationFolder() {
        let row = ResultRow(
            path: "/Card/A001.mov", status: ResultOutcome.verified.statusText, size: 10,
            checksum: "abc", destination: "Smith", destinationPath: "/Volumes/SSD 1/Jobs/Smith/A001.mov"
        )

        #expect(ResultPresentation.destinationDriveName(for: row) == "SSD 1")
    }

    @Test func onlyTheRootVolumesDirectoryIdentifiesAMountedDrive() {
        let nested = ResultRow(
            path: "/Card/A001.mov", status: ResultOutcome.verified.statusText, size: 10,
            checksum: "abc", destination: "Backup",
            destinationPath: "/Users/mike/Volumes/Project/Backup/A001.mov"
        )

        #expect(DestinationVolumeLabel.mountedVolumeName(
            for: URL(fileURLWithPath: "/Volumes/SSD/Jobs/A001.mov")
        ) == "SSD")
        #expect(DestinationVolumeLabel.mountedVolumeName(
            for: URL(fileURLWithPath: "/Users/mike/Volumes/Project/Backup")
        ) == nil)
        #expect(ResultPresentation.destinationDriveName(for: nested) == "Backup")
    }

    @Test func ordinaryFoldersNamedVolumesDoNotRenameTheBackup() {
        let folder = URL(fileURLWithPath: "/Users/crew/Volumes/Project/Backup")
        #expect(DestinationIdentityPresentation.title(for: folder) == "Backup")
        #expect(TransferCompletion.destinationLabel(for: folder.appendingPathComponent("clip.mov"),
                                                    roots: [folder]) == "Backup")
    }

    @Test func leadingCombiningMarkKeepsFilesWithTheirActualBackup() {
        let roots = ["/private/var/jobs/A", "/var/jobs/B"].map { URL(fileURLWithPath: $0) }
        let rows = ["A", "B"].map { name in
            ResultRow(path: "/card/\u{0301}Audio/take.wav", status: ResultOutcome.verified.statusText,
                size: 12, checksum: "abc", destination: "Audio",
                destinationPath: "/var/jobs/\(name)/\u{0301}Audio/take.wav")
        }
        let summaries = DestinationResultSummary.make(rows: rows, destinations: roots)
        #expect(summaries.map { $0.rows.map(\.id) } == rows.map { [$0.id] })
        #expect(ResultPresentation.reportDestination(for: rows[1], destinations: roots.map(\.path)) == "Backup 2")
        let names = ["/var/jobs/A": "Primary", "/var/jobs/B": "Shuttle"]
        #expect(DestinationIdentityPresentation.resultDriveName(for: rows[1], destinationNames: names) == "Shuttle")
        #expect(ResultPresentation.destinationDriveName(for: rows[0], destinationRoots: roots,
                                                       destinationNames: ["Primary", "Shuttle"]) == "Primary")
        let output = URL(fileURLWithPath: "/var/jobs/A/\u{0301}Audio/take.wav")
        #expect(TransferCompletion.destinationLabel(for: output, roots: roots) == "A")
    }

    @Test func leadingCombiningMarkCannotHideAnAmbiguousBackupRoot() {
        let roots = ["/var/jobs/A", "/var/jobs/A/\u{0301}Audio", "/var/jobs/A2"].map { URL(fileURLWithPath: $0) }
        let row = ResultRow(path: "/card/take.wav", status: ResultOutcome.verified.statusText,
            size: 12, checksum: "abc", destination: "Audio",
            destinationPath: "/var/jobs/A/\u{0301}Audio/take.wav")
        let summaries = DestinationResultSummary.make(rows: [row], destinations: roots)
        #expect(summaries.count == 4)
        #expect(summaries.prefix(3).allSatisfy { $0.rows.isEmpty })
        #expect(summaries.last?.title == "Unassigned · Audio")
        #expect(ResultPresentation.reportDestination(for: row, destinations: roots.map(\.path)) == "Unassigned")
    }

    @Test func pdfKeepsExactMatchesButNeverGuessesBetweenDuplicateDestinations() {
        let row = ResultRow(path: "/card/take.wav", status: ResultOutcome.verified.statusText,
            size: 12, checksum: "abc", destination: "Audio", destinationPath: "/private/var/Audio/take.wav")
        let outputs = ["/var/Audio2", "/var/Audio/take.wav"]
        #expect(ResultPresentation.reportDestination(for: row, destinations: outputs) == "Backup 2")
        let duplicate = ["/var/Audio", "/private/var/Audio"]
        #expect(ResultPresentation.reportDestination(for: row, destinations: duplicate) == "Unassigned")
    }

    @Test func relativeSpellingSurvivesEquivalentBackupNamesAndRejectsSiblings() {
        let folder = "/jobs/Caf\u{00E9}"
        let child = "\u{0301}Audio/take.wav"
        let path = "/jobs/Cafe\u{0301}/" + child
        let relative = ResultPathMatch.relativePath(path, under: folder)
        #expect(relative?.utf8.elementsEqual(child.utf8) == true)
        #expect(ResultPathMatch.relativePath("/" + child, under: "/") == child)
        #expect(ResultPathMatch.relativePath(folder + "2/" + child, under: folder) == nil)
        #expect(ResultPathMatch.relativePath(folder, under: folder) == nil)
    }

    @Test func precomputedLabelsCoverInternalAndSecurityScopedLocations() {
        let internalFolder = URL(fileURLWithPath: "/Users/mike/Backups/Project", isDirectory: true)
        let securityScopedFolder = URL(fileURLWithPath: "/private/restricted/Client Backup", isDirectory: true)

        #expect(DestinationVolumeLabel.name(for: internalFolder, volumeName: "Macintosh HD") == "Macintosh HD")
        #expect(DestinationVolumeLabel.name(for: securityScopedFolder, volumeName: "Client RAID") == "Client RAID")
        #expect(DestinationVolumeLabel.name(for: securityScopedFolder) == "Client Backup")
    }

    @Test func liveResultUsesSelectedVolumeNameForTemporaryDestinationPath() {
        let root = URL(fileURLWithPath: "/private/var/folders/xx/T/bitmatch_dst", isDirectory: true)
        let row = ResultRow(
            path: "/Card/A001.mov", status: ResultOutcome.verified.statusText, size: 10,
            checksum: "abc", destination: "bitmatch_dst",
            destinationPath: "/var/folders/xx/T/bitmatch_dst/A001.mov"
        )

        #expect(ResultPresentation.destinationDriveName(
            for: row,
            destinationRoots: [root],
            destinationNames: ["Macintosh HD"]
        ) == "Macintosh HD")
    }

    /// `/var` is a symlink to `/private/var`; the same folder written both
    /// ways is still that backup.
    @Test func symlinkedSpellingStillMatchesItsBackup() {
        let written = URL(fileURLWithPath: "/var/folders/xx/T/dst/src/dir007/file0027.bin")
        let chosen = URL(fileURLWithPath: "/private/var/folders/xx/T/dst")
        #expect(TransferCompletion.destinationLabel(for: written, roots: [chosen]) == "dst")
    }

    /// Plant: in `DestinationResultSummary.make`, compare `row.destinationPath`
    /// to `root.path` as plain text again.
    @Test func outcomeGroupsSymlinkedPathsUnderTheirBackup() {
        let chosen = URL(fileURLWithPath: "/private/var/folders/xx/T/dst")
        let rows = (0..<3).map { i in
            ResultRow(path: "/src/f\(i)", status: "✅ Match", size: 1, checksum: "c",
                      destination: "src", destinationPath: "/var/folders/xx/T/dst/src/f\(i)")
        }
        let summaries = DestinationResultSummary.make(rows: rows, destinations: [chosen])
        #expect(summaries.count == 1)
        #expect(summaries.first?.rows.count == 3)
    }

    @Test func fileListUsesTheBackupDriveRatherThanTheChosenFolder() {
        let selected = URL(fileURLWithPath: "/Volumes/Samsung T7/Jobs/Smith", isDirectory: true)
        let row = ResultRow(
            path: "clip.mov",
            status: "✅ Verified",
            size: 10,
            checksum: "abc",
            destination: "Smith",
            destinationPath: "/Volumes/Samsung T7/Jobs/Smith/clip.mov"
        )

        #expect(DestinationIdentityPresentation.resultDriveName(for: row, destinations: [selected]) == "Samsung T7")
    }
}

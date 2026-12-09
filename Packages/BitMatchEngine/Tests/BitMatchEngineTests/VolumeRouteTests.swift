import Foundation
import Testing
@testable import BitMatchEngine

@Suite struct VolumeRouteTests {
    private let identifier = "4ABA3EE4-B74A-39CC-8136-12057503F4F4"

    @Test func anIdentifierNamedVolumeRootTakesTheVolumeName() {
        #expect(VolumeRoute.cardName(lastComponent: identifier, volumeName: "A001", atVolumeRoot: true) == "A001")
    }

    @Test func aNamedFolderKeepsItsOwnName() {
        #expect(VolumeRoute.cardName(lastComponent: "A001 1", volumeName: "A001", atVolumeRoot: true) == "A001 1")
        #expect(VolumeRoute.cardName(lastComponent: "DCIM", volumeName: "A001", atVolumeRoot: false) == "DCIM")
    }

    @Test func anIdentifierNamedFolderBelowTheRootKeepsItsName() {
        #expect(VolumeRoute.cardName(lastComponent: identifier, volumeName: "A001", atVolumeRoot: false) == identifier)
    }

    @Test func aMissingOrUnusableVolumeNameFallsBackToTheFolderName() {
        #expect(VolumeRoute.cardName(lastComponent: identifier, volumeName: nil, atVolumeRoot: true) == identifier)
        #expect(VolumeRoute.cardName(lastComponent: identifier, volumeName: "  ", atVolumeRoot: true) == identifier)
    }

    @Test func aVolumeNameCannotEscapeTheBackupFolder() {
        let name = VolumeRoute.cardName(lastComponent: identifier, volumeName: "../A/B", atVolumeRoot: true)
        #expect(!name.contains("/"))
        #expect(name != "..")
    }

    @Test func theRouteListsEveryFolderBelowTheVolumeRoot() {
        let root = ["/", "private", "var", "LiveFiles", identifier]
        let route = VolumeRoute.route(path: root + ["Tests", "Tests"], volumeRoot: root, volumeName: "WheeData")
        #expect(route == VolumeRoute.Route(volumeName: "WheeData", folders: ["Tests", "Tests"]))
        #expect(VolumeRoute.route(path: root, volumeRoot: root, volumeName: "WheeData")?.folders == [])
        #expect(VolumeRoute.route(path: ["/", "elsewhere"], volumeRoot: root, volumeName: "WheeData") == nil)
    }

    @Test func aRecordedNameIsUsedWhenTheVolumeCannotBeRead() {
        // No such volume exists here, so only the recorded name can answer.
        let gone = URL(fileURLWithPath: "/private/var/nowhere/\(UUID().uuidString)", isDirectory: true)
        defer { VolumeRoute.forget(gone) }
        #expect(VolumeRoute.cardName(for: gone) == gone.lastPathComponent)
        VolumeRoute.adopt("A001", for: gone)
        #expect(VolumeRoute.cardName(for: gone) == "A001")
        // A folder with a real name is never renamed by a record.
        let named = URL(fileURLWithPath: "/private/var/nowhere/A002", isDirectory: true)
        VolumeRoute.adopt("A001", for: named)
        #expect(VolumeRoute.cardName(for: named) == "A002")
    }

    /// A record carrying a card name files its retry under that name even
    /// when the name cache has been lost since the first attempt.
    @Test func aRecordsNameDecidesTheRetryFolderAfterTheCacheIsLost() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var json = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(LocalTransferResource(url: folder))) as? [String: Any])
        #expect(json["displayName"] == nil)
        json["displayName"] = "A001"
        let recorded = try JSONDecoder().decode(
            LocalTransferResource.self, from: JSONSerialization.data(withJSONObject: json))

        let access = try recorded.beginReadAccess()
        defer { access.release(); VolumeRoute.forget(access.url) }
        #expect(SafetyValidator.destinationRootComponents(
            source: access.url, settings: CameraLabelSettings()) == ["A001"])

        // Lose the cache; resolving the record for its next run restores it.
        VolumeRoute.forget(access.url)
        #expect(VolumeRoute.cardName(for: access.url) == folder.lastPathComponent)
        let again = try recorded.beginReadAccess()
        defer { again.release() }
        #expect(SafetyValidator.destinationRootComponents(
            source: again.url, settings: CameraLabelSettings()) == ["A001"])
    }

    @Test func aRealFolderOnThisMacKeepsItsOwnName() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("A001-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(VolumeRoute.cardName(for: folder) == folder.lastPathComponent)
        #expect(VolumeRoute.route(for: folder)?.folders.last == folder.lastPathComponent)
    }
}

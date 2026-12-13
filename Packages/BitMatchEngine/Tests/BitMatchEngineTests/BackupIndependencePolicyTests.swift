import Foundation
import Testing
@testable import BitMatchEngine

struct BackupIndependencePolicyTests {
    private struct FakeProvider: PhysicalDiskIdentityProviding {
        let identities: [String: String]

        func physicalDiskIdentity(for url: URL) -> String? {
            identities[url.path]
        }
    }

    @Test func nestedSelectionsAreBlockedEvenWithSeparateGeneratedRoots() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let card = base.appendingPathComponent("Card")
        let a = base.appendingPathComponent("A")
        let b = base.appendingPathComponent("AB")
        let child = a.appendingPathComponent("Second")
        let alias = base.appendingPathComponent("Alias")
        for folder in [card, child, b] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: child)
        for pair in [[a, child], [child, a], [a, alias]] {
            #expect(throws: FileOperationError.self) {
                try SafetyValidator.validateResolvedDestinationRoots(source: card, destinations: pair, settings: .init())
            }
        }
        try SafetyValidator.validateResolvedDestinationRoots(source: card, destinations: [a, b], settings: .init())
        #expect(try FileManager.default.contentsOfDirectory(atPath: child.path).isEmpty)
    }

    @Test func destinationsOnOnePhysicalDriveCountOnceAndWarnByName() {
        let first = URL(fileURLWithPath: "/Volumes/SHUTTLE A")
        let second = URL(fileURLWithPath: "/Volumes/SHUTTLE B")
        let result = BackupIndependencePolicy.assess(
            destinations: [first, second],
            names: ["SHUTTLE A", "SHUTTLE B"],
            provider: FakeProvider(identities: [first.path: "disk5", second.path: "disk5"])
        )

        #expect(result.independentCopyCount == 1)
        #expect(result.selectedDestinationCount == 2)
        #expect(result.resolvedIdentityGroupCount == 1)
        #expect(result.unresolvedDestinationCount == 0)
        #expect(result.physicalSeparationNote == nil)
        #expect(result.warnings == ["SHUTTLE A and SHUTTLE B appear to be on the same drive — they count as one backup"])
    }

    // Plant: use unqualified folder labels. An operator then sees
    // “Shoot and Shoot” and cannot identify which selection to change.
    @Test func matchingFolderNamesUseTheirActualBackupPositions() {
        let folders = ["/first/Shoot", "/second/Shoot", "/third/Shoot", "/fourth/Review"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let provider = FakeProvider(identities: [folders[0].path: "disk1", folders[1].path: "disk2",
                                                 folders[2].path: "disk1", folders[3].path: "disk2"])
        let result = BackupIndependencePolicy.assess(destinations: folders, provider: provider)
        #expect(result.selectedDestinationCount == 4)
        #expect(result.independentCopyCount == 2)
        #expect(result.warnings == [
            "Shoot (Backup 1) and Shoot (Backup 3) appear to be on the same drive — they count as one backup",
            "Shoot (Backup 2) and Review appear to be on the same drive — they count as one backup"
        ])
        let unresolved = BackupIndependencePolicy.assess(destinations: folders, provider: FakeProvider(identities: [:]))
        #expect(unresolved.warnings.isEmpty)
        #expect(unresolved.resolvedIdentityCopyCount == 0)
        #expect(unresolved.physicalSeparationNote != nil)
    }

    @Test func distinctOrUnknownPhysicalDrivesDoNotCollapse() {
        let first = URL(fileURLWithPath: "/Volumes/A")
        let second = URL(fileURLWithPath: "/Volumes/B")
        let third = URL(fileURLWithPath: "/Volumes/C")
        let result = BackupIndependencePolicy.assess(
            destinations: [first, second, third],
            names: ["A", "B", "C"],
            provider: FakeProvider(identities: [first.path: "disk4", second.path: "disk5"])
        )

        #expect(result.independentCopyCount == 3)
        #expect(result.selectedDestinationCount == 3)
        #expect(result.resolvedIdentityGroupCount == 2)
        #expect(result.unresolvedDestinationCount == 1)
        #expect(result.physicalSeparationNote == "Separate storage isn't confirmed.")
        #expect(result.warnings.isEmpty)
    }

    /// Safety gates use the resolved-group count: unresolved identity never
    /// satisfies a required copy count, however the policy count reads. A
    /// resolved group is not proof of a physically separate device.
    @Test func resolvedGroupCountExcludesUnresolvedDestinations() {
        let first = URL(fileURLWithPath: "/Volumes/A")
        let second = URL(fileURLWithPath: "/Volumes/B")
        let third = URL(fileURLWithPath: "/Volumes/C")
        let unknown = BackupIndependencePolicy.assess(
            destinations: [first, second], provider: FakeProvider(identities: [:]))
        #expect(unknown.resolvedIdentityCopyCount == 0)
        #expect(unknown.independentCopyCount == 2)
        let mixed = BackupIndependencePolicy.assess(
            destinations: [first, second, third],
            provider: FakeProvider(identities: [first.path: "disk4", second.path: "disk4"]))
        #expect(mixed.resolvedIdentityCopyCount == 1)
        #expect(mixed.independentCopyCount == 2)
    }

    @Test func unresolvedIdentityIsEvidenceGapNotProofOfSharedStorage() {
        let first = URL(fileURLWithPath: "/Volumes/A")
        let second = URL(fileURLWithPath: "/Volumes/B")
        let unknown = FakeProvider(identities: [:])

        let pair = BackupIndependencePolicy.assess(
            destinations: [first, second], provider: unknown
        )
        #expect(pair.independentCopyCount == 2) // Existing verdict policy is unchanged.
        #expect(pair.resolvedIdentityGroupCount == 0)
        #expect(pair.unresolvedDestinationCount == 2)
        #expect(pair.warnings.isEmpty)
        #expect(pair.physicalSeparationNote != nil)

        let single = BackupIndependencePolicy.assess(destinations: [first], provider: unknown)
        #expect(single.independentCopyCount == 1)
        #expect(single.unresolvedDestinationCount == 1)
        #expect(single.physicalSeparationNote == nil)

        let distinct = BackupIndependencePolicy.assess(
            destinations: [first, second],
            provider: FakeProvider(identities: [first.path: "disk4", second.path: "disk5"])
        )
        #expect(distinct.resolvedIdentityGroupCount == 2)
        #expect(distinct.unresolvedDestinationCount == 0)
        #expect(distinct.physicalSeparationNote == nil)
    }

    #if os(macOS)
    @Test func nestedImageHostAndUnavailableBackingAreConservative() {
        typealias Provider = SystemPhysicalDiskIdentityProvider
        let outer = URL(fileURLWithPath: "/host/outer.dmg")
        let inner = URL(fileURLWithPath: "/first/inner.dmg")
        let selected = URL(fileURLWithPath: "/second/folder")
        var mounts: [URL: Provider.Location] = [selected: .image(inner), inner: .image(outer), outer: .disk("disk0")]
        #expect(Provider.hostIdentity(startingAt: selected) { mounts[$0] } == "disk0")
        mounts[outer] = .image(inner)
        #expect(Provider.hostIdentity(startingAt: selected) { mounts[$0] } == nil)
        mounts[outer] = nil
        #expect(Provider.hostIdentity(startingAt: selected) { mounts[$0] } == nil)
        #expect(Provider.imageFile(Data("relative.dmg".utf8)) == nil)
        #expect(Provider.imageFile(Data("/tmp/\0hidden".utf8)) == nil)
        #expect(Provider.imageFile("/not-a-mounted-file-\(UUID())") == nil)
    }
    #endif

    @Test func wholeDiskNameStripsPartitionsButKeepsWholeAndUnknownNames() {
        #expect(SystemPhysicalDiskIdentityProvider.wholeDiskName("disk5s1") == "disk5")
        #expect(SystemPhysicalDiskIdentityProvider.wholeDiskName("disk12s2s1") == "disk12")
        #expect(SystemPhysicalDiskIdentityProvider.wholeDiskName("disk7") == "disk7")
        #expect(SystemPhysicalDiskIdentityProvider.wholeDiskName("network-share") == "network-share")
    }

    /// A mount or BSD name says nothing about the stores behind a network
    /// share, and missing locality is not evidence either.
    @Test(arguments: [false, nil] as [Bool?])
    func nonLocalOrUnknownLocalityNeverResolves(locality: Bool?) {
        let provider = SystemPhysicalDiskIdentityProvider(volumeIsLocal: { _ in locality })
        #expect(provider.physicalDiskIdentity(for: FileManager.default.temporaryDirectory) == nil)
    }

    @Test func localVolumeStillResolves() {
        let provider = SystemPhysicalDiskIdentityProvider(volumeIsLocal: { _ in true })
        #expect(provider.physicalDiskIdentity(for: FileManager.default.temporaryDirectory) != nil)
    }
}

import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
struct RemoteFolderBrowserTests {
    /// The mounted volume, as a test can swap it.
    private final class Mounted: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String? = "VOL-A"
        var id: String? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private let session = SessionID()

    private func withDrive(_ folders: [String] = ["DCIM/100", "Audio"],
                           _ body: @MainActor (URL, RemoteFolderRoot) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RemoteFolderBrowserTests-\(UUID().uuidString)", isDirectory: true)
        for folder in folders {
            try FileManager.default.createDirectory(at: url.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url, RemoteFolderRoot(kind: .drive, name: "A001", url: url, isCard: true, volumeID: "VOL-A"))
    }

    private func browser(_ roots: [RemoteFolderRoot], mounted: Mounted = Mounted()) -> RemoteFolderBrowser {
        let browser = RemoteFolderBrowser(identity: { _ in mounted.id })
        browser.setRoots(roots, needsDriveAccess: false)
        return browser
    }

    private func refusal(_ body: @MainActor () async throws -> Void) async -> String? {
        do { try await body(); return nil } catch { return (error as? RemoteFolderBrowser.Refusal)?.wording ?? "\(error)" }
    }

    @Test func opensADriveThenAFolderAndResolvesIt() async throws {
        try await withDrive { url, root in
            let browser = browser([root])
            let drives = try await browser.page(folderID: nil, cursor: nil, session: session)
            #expect(drives.entries.map(\.name) == ["A001"])
            #expect(drives.entries[0].isCard)
            let top = try await browser.page(folderID: drives.entries[0].id, cursor: nil, session: session)
            #expect(top.entries.map(\.name) == ["Audio", "DCIM"])
            #expect(top.isWholeDrive)
            let inside = try await browser.page(folderID: top.entries[1].id, cursor: nil, session: session)
            #expect(inside.entries.map(\.name) == ["100"])
            #expect(!inside.isWholeDrive)
            let chosen = try await browser.resolve(top.entries[1].id, session: session)
            #expect(chosen.path == url.appendingPathComponent("DCIM").path)
            let whole = try await browser.resolve(drives.entries[0].id, session: session)
            #expect(whole == url)
        }
    }

    /// Plant: resolve a path without a disk, or list roots through the worker.
    @Test func rootsNeedNoDiskAccess() async throws {
        let missing = RemoteFolderRoot(kind: .drive, name: "Gone", url: URL(fileURLWithPath: "/Volumes/Gone-\(UUID())"))
        let browser = browser([missing])
        browser.setRoots([missing], needsDriveAccess: true)
        let page = try await browser.page(folderID: nil, cursor: nil, session: session)
        #expect(page.entries.count == 1)
        #expect(page.needsDriveAccess)
        let id = page.entries[0].id
        #expect(await refusal { _ = try await browser.page(folderID: id, cursor: nil, session: session) } != nil)
    }

    /// Plant: compare whole roots, so that free space reloads the device's list.
    @Test func onlyAnotherListOfDrivesCountsAsAChange() {
        let drive = RemoteFolderRoot(kind: .drive, name: "A001", url: URL(fileURLWithPath: "/Volumes/A001"), volumeID: "VOL-A")
        let browser = browser([drive])
        var next = drive
        next.freeBytes = 5
        #expect(!browser.setRoots([next], needsDriveAccess: false))
        #expect(browser.setRoots([next], needsDriveAccess: true))
        #expect(browser.setRoots([next], needsDriveAccess: false))
        next.isCard = true
        #expect(browser.setRoots([next], needsDriveAccess: false))
        #expect(browser.setRoots([], needsDriveAccess: false))
        #expect(!browser.setRoots([], needsDriveAccess: false))
    }

    @Test func anIDBelongsToOneSessionAndEndsWithIt() async throws {
        try await withDrive { _, root in
            let browser = browser([root])
            let id = try await browser.page(folderID: nil, cursor: nil, session: session).entries[0].id
            _ = try await browser.page(folderID: id, cursor: nil, session: session)
            let other = SessionID()
            #expect(await refusal { _ = try await browser.page(folderID: id, cursor: nil, session: other) } == RemoteFolderBrowser.goneWording)
            #expect(await refusal { _ = try await browser.resolve(id, session: other) } == RemoteFolderBrowser.goneWording)
            browser.forget(session: session)
            #expect(await refusal { _ = try await browser.resolve(id, session: session) } == RemoteFolderBrowser.goneWording)
        }
    }

    /// Unplugging and reinserting the same card also ends its IDs.
    @Test func removingARootEndsItsIDsButFreeSpaceDoesNot() async throws {
        try await withDrive { _, root in
            let browser = browser([root])
            let id = try await browser.page(folderID: nil, cursor: nil, session: session).entries[0].id
            _ = try await browser.page(folderID: id, cursor: nil, session: session)
            var fuller = root
            fuller.freeBytes = 5
            browser.setRoots([fuller], needsDriveAccess: false)
            #expect(await refusal { _ = try await browser.resolve(id, session: session) } == nil)
            browser.setRoots([], needsDriveAccess: false)
            browser.setRoots([root], needsDriveAccess: false)
            #expect(await refusal { _ = try await browser.resolve(id, session: session) } == RemoteFolderBrowser.goneWording)
        }
    }

    /// Plant: drop the identity comparison in `resolve` or in `page`.
    @Test func aDriveReplacedAtTheSamePathIsRefused() async throws {
        try await withDrive { _, root in
            let mounted = Mounted()
            let browser = browser([root], mounted: mounted)
            let id = try await browser.page(folderID: nil, cursor: nil, session: session).entries[0].id
            let child = try await browser.page(folderID: id, cursor: nil, session: session).entries[0].id
            mounted.id = "VOL-B"
            for folder in [id, child] {
                #expect(await refusal { _ = try await browser.resolve(folder, session: session) } == RemoteFolderBrowser.replacedWording)
                #expect(await refusal { _ = try await browser.page(folderID: folder, cursor: nil, session: session) } == RemoteFolderBrowser.replacedWording)
            }
        }
    }

    /// The swap happens after the list was sent and before its row is opened.
    /// Plant: drop the `volumeID` comparison in `list`.
    @Test func aDriveSwappedBeforeItsFirstOpenIsRefused() async throws {
        try await withDrive { _, root in
            let mounted = Mounted()
            let browser = browser([root], mounted: mounted)
            let id = try await browser.page(folderID: nil, cursor: nil, session: session).entries[0].id
            mounted.id = "VOL-B"
            #expect(await refusal { _ = try await browser.page(folderID: id, cursor: nil, session: session) } == RemoteFolderBrowser.replacedWording)
        }
    }

    /// Plant: refuse a cursor whose folder is no longer the one being paged.
    @Test func pagingGoesOnAfterAVisitToASubfolder() async throws {
        try await withDrive((1...250).map { "Clip \($0)" }) { url, root in
            let browser = browser([root])
            let id = try await browser.page(folderID: nil, cursor: nil, session: session).entries[0].id
            let first = try await browser.page(folderID: id, cursor: nil, session: session)
            _ = try await browser.page(folderID: first.entries[3].id, cursor: nil, session: session)
            let rest = try await browser.page(folderID: id, cursor: first.nextCursor, session: session)
            #expect(rest.entries.map(\.name) == (201...250).map { "Clip \($0)" })
            #expect(rest.nextCursor == nil)
            // The last folder shown is gone, so there is no place to go on from.
            _ = try await browser.page(folderID: first.entries[3].id, cursor: nil, session: session)
            try FileManager.default.removeItem(at: url.appendingPathComponent("Clip 200"))
            #expect(await refusal { _ = try await browser.page(folderID: id, cursor: first.nextCursor, session: session) } == RemoteFolderBrowser.changedWording)
        }
    }

    @Test func aDeletedFolderAndASwappedInLinkAreRefused() async throws {
        try await withDrive { url, root in
            let browser = browser([root])
            let id = try await browser.page(folderID: nil, cursor: nil, session: session).entries[0].id
            let audio = try await browser.page(folderID: id, cursor: nil, session: session).entries[0].id
            let folder = url.appendingPathComponent("Audio")
            try FileManager.default.removeItem(at: folder)
            #expect(await refusal { _ = try await browser.resolve(audio, session: session) } == RemoteFolderBrowser.goneWording)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: URL(fileURLWithPath: "/private/etc"))
            #expect(await refusal { _ = try await browser.resolve(audio, session: session) } == RemoteFolderBrowser.goneWording)
            #expect(await refusal { _ = try await browser.page(folderID: audio, cursor: nil, session: session) } == RemoteFolderBrowser.goneWording)
        }
    }

    @Test func pagesALargeFolderWithoutRepeats() async throws {
        try await withDrive((1...450).map { "Clip \($0)" }) { _, root in
            let browser = browser([root])
            let id = try await browser.page(folderID: nil, cursor: nil, session: session).entries[0].id
            var names: [String] = [], counts: [Int] = [], cursor: String?
            repeat {
                let page = try await browser.page(folderID: id, cursor: cursor, session: session)
                #expect(try JSONEncoder().encode(page).count < RemoteWire.maximumFrame / 2)
                names += page.entries.map(\.name)
                counts.append(page.entries.count)
                cursor = page.nextCursor
            } while cursor != nil
            #expect(counts == [200, 200, 50])
            #expect(names == (1...450).map { "Clip \($0)" })
        }
    }

    /// Plant: remove the deadline, or share one slot between the drives.
    @Test func aStuckDriveTimesOutAndAnotherStillLists() async throws {
        try await withDrive { _, healthy in
            let release = DispatchSemaphore(value: 0)
            let stuck = RemoteFolderRoot(kind: .drive, name: "Stuck", url: URL(fileURLWithPath: "/Volumes/Stuck-\(UUID())"))
            let browser = RemoteFolderBrowser(deadline: .milliseconds(200), identity: { url in
                if url.path.hasPrefix("/Volumes/Stuck") { release.wait() }
                return "VOL-A"
            })
            defer { release.signal() }
            browser.setRoots([stuck, healthy], needsDriveAccess: false)
            let drives = try await browser.page(folderID: nil, cursor: nil, session: session).entries
            #expect(await refusal { _ = try await browser.page(folderID: drives[0].id, cursor: nil, session: session) } == RemoteFolderBrowser.slowWording)
            let page = try await browser.page(folderID: drives[1].id, cursor: nil, session: session)
            #expect(page.entries.map(\.name) == ["Audio", "DCIM"])
        }
    }
}

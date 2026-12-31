import BitMatchEngine
import SwiftUI
import Testing
import UIKit
@testable import BitMatch_iPad

@MainActor
@Suite(.serialized)
struct RemoteFolderListRefreshTests {
    /// Answers the list of drives, one reply for each release when `held`.
    @MainActor
    private final class Mac: RemoteCommandSender {
        weak var view: RemoteCoordinatorView?
        var reads = 0
        var held = false
        private var waiting: [RequestID] = []

        func send(_ body: RemoteCommandBody, request: RequestID) async throws {
            guard case .browseFolders(nil, _) = body else { return }
            reads += 1
            if held { waiting.append(request) } else { answer(request) }
        }

        func release() {
            held = false
            waiting.forEach(answer)
            waiting = []
        }

        private func answer(_ request: RequestID) {
            let page = RemoteFolderPage(entries: [], nextCursor: nil, fileCount: nil, isWholeDrive: false, needsDriveAccess: true)
            let revisions = ResourceRevisions(selection: 1, queue: 1, operation: 1, settings: 1, state: 1)
            view?.receive(.outcome(request: request, .done(RemoteCommandResult(
                request: request, revisions: revisions, payload: try? JSONEncoder().encode(page)))), at: Date())
        }
    }

    private func settles(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }

    /// Plant: remove `.onChange` for the folder list, or its second read
    /// when the list changes while the first read is still out.
    @Test func theOpenListOfDrivesReadsAgainWhenTheMacsListChanges() async throws {
        let host = HostID(), session = SessionID()
        func snapshot(state: Int, list: Int?) -> RemoteSnapshot {
            var snapshot = RemoteSnapshot(
                host: host, hostName: "Cart Mac", session: session, takenAt: .now,
                revisions: ResourceRevisions(selection: 1, queue: 1, operation: 1, settings: 1, state: state),
                mode: AppMode.copyAndVerify.rawValue, verificationMode: .standard, cards: [], backups: [],
                selectedCardID: nil, selectedBackupIDs: [], readinessWording: "", readinessStatus: "blocked",
                queue: [], outcome: nil, safetyClaim: nil, appleDoubleReview: nil,
                settings: RemoteSettings(generateASCMHL: true, copyWorkers: 0, verifyWorkers: 0, verifyWhileCopying: true,
                                         queueNewCardsAutomatically: false, autoEjectWhenSafe: false,
                                         reportSettingsJSON: Data("{}".utf8)))
            snapshot.controls = RemoteTransferControlsState(paused: false, runningQueue: false, pausedCard: nil,
                                                            message: nil, selectedSourceName: nil)
            snapshot.controls?.canBrowseFolders = true
            snapshot.controls?.folderListRevision = list
            return snapshot
        }
        let mac = Mac()
        let remote = RemoteCoordinatorView(sender: mac)
        mac.view = remote
        remote.receive(.snapshot(snapshot(state: 1, list: 0)), at: Date())

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RemoteFolderBrowserView(remote: remote, use: .backup))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try #require(try await settles { mac.reads == 1 })

        // Another update with the same list leaves the screen alone.
        remote.receive(.snapshot(snapshot(state: 2, list: 0)), at: Date())
        try await Task.sleep(for: .milliseconds(300))
        #expect(mac.reads == 1)

        mac.held = true
        remote.receive(.snapshot(snapshot(state: 3, list: 1)), at: Date())
        try #require(try await settles { mac.reads == 2 })
        // It changes again before that answer arrives.
        remote.receive(.snapshot(snapshot(state: 4, list: 2)), at: Date())
        try await Task.sleep(for: .milliseconds(300))
        #expect(mac.reads == 2)
        mac.release()
        #expect(try await settles { mac.reads == 3 })
    }

    /// Plant: compare the selection revision, which a connected drive moves too.
    @Test func aConnectedDriveIsNotAChangedChoiceButAnotherSourceIs() {
        func chosen(revision: Int, card: String? = nil, source: String? = nil, backups: [String] = ["b"]) -> RemoteChosenPlaces? {
            var snapshot = RemoteSnapshot(
                host: HostID(), hostName: "Cart Mac", session: SessionID(), takenAt: .now,
                revisions: ResourceRevisions(selection: revision, queue: 1, operation: 1, settings: 1, state: revision),
                mode: AppMode.copyAndVerify.rawValue, verificationMode: .standard, cards: [], backups: [],
                selectedCardID: card, selectedBackupIDs: backups, readinessWording: "", readinessStatus: "blocked",
                queue: [], outcome: nil, safetyClaim: nil, appleDoubleReview: nil,
                settings: RemoteSettings(generateASCMHL: true, copyWorkers: 0, verifyWorkers: 0, verifyWhileCopying: true,
                                         queueNewCardsAutomatically: false, autoEjectWhenSafe: false,
                                         reportSettingsJSON: Data("{}".utf8)))
            snapshot.controls = RemoteTransferControlsState(paused: false, runningQueue: false, pausedCard: nil,
                                                            message: nil, selectedSourceName: source)
            return RemoteChosenPlaces(snapshot)
        }
        let opened = chosen(revision: 1)
        #expect(opened != nil)
        #expect(chosen(revision: 9) == opened)
        #expect(chosen(revision: 9, card: "card") != opened)
        #expect(chosen(revision: 9, source: "Day 1") != opened)
        #expect(chosen(revision: 9, backups: ["b", "c"]) != opened)
    }
}

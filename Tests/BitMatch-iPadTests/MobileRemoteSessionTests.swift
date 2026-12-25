import BitMatchEngine
import Foundation
import Network
import Testing
@testable import BitMatch_iPad

@MainActor
struct MobileRemoteSessionTests {
    // Plant: remove the hasLocalWork guard. A waiting local recovery would
    // be hidden by a previously selected Remote at startup.
    @Test func launchRequiresAnExistingPairAndNoLocalWork() {
        var lookups = 0
        var policy = RemoteLaunchPolicy(wasUsingRemote: false, hasLocalWork: false) {
            lookups += 1
            return true
        }
        #expect(!policy.shouldOpen())
        policy.wasUsingRemote = true
        policy.hasLocalWork = true
        #expect(!policy.shouldOpen())
        #expect(lookups == 0)
        policy.hasLocalWork = false
        #expect(policy.shouldOpen())
        #expect(lookups == 1)
        policy.hasPair = { false }
        #expect(!policy.shouldOpen())
        policy.hasPair = { throw CocoaError(.fileReadNoPermission) }
        #expect(!policy.shouldOpen())
    }

    @MainActor
    private final class Fixture: RemoteScheduler {
        final class Deadline {
            let delay: TimeInterval
            let fire: @MainActor () -> Void
            var cancelled = false
            init(_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) {
                self.delay = delay
                self.fire = fire
            }
        }

        var deadlines: [Deadline] = []
        var sockets: [NWConnection] = []
        var endings: [@MainActor (String) -> Void] = []
        let code = RemoteNetworkKey().code

        func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> RemoteScheduledAction {
            let deadline = Deadline(delay, action)
            deadlines.append(deadline)
            return RemoteScheduledAction { deadline.cancelled = true }
        }

        func session() -> MobileRemoteSession {
            // Keep the transport silent and never touch the device's Keychain.
            let session = MobileRemoteSession(scheduler: self, loadPairs: { [] }, startSocket: { socket, _, end in
                self.sockets.append(socket)
                self.endings.append(end)
            })
            session.resume()
            return session
        }
    }

    @Test func installedControllerDeclaresDiscoveryAndInvitationPermissions() throws {
        let services = try #require(Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String])
        #expect(services.contains(RemoteNetworkKey.service))
        for key in ["NSLocalNetworkUsageDescription", "NSCameraUsageDescription"] {
            let reason = try #require(Bundle.main.object(forInfoDictionaryKey: key) as? String)
            #expect(!reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test func aBrokenRouteTriesTheAlternativeAndCanReturnToAutomaticDiscovery() {
        #expect(MobileRemoteRoute.wired.next(connected: true) == .wifi)
        #expect(MobileRemoteRoute.wifi.next(connected: true) == .wired)
        #expect(MobileRemoteRoute.wired.next(connected: false) == .automatic)
        #expect(MobileRemoteRoute.wifi.next(connected: false) == .automatic)
        #expect(MobileRemoteRoute.automatic.next(connected: false) == .wired)
    }

    @Test func unreachableAdvertisementFallsBackOnceWithoutAnOperatorOrASecondPairing() async throws {
        for immediateFailure in [false, true] {
            let pair = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "Cart")
            let f = Fixture()
            var routes: [MobileRemoteRoute] = []
            let session = MobileRemoteSession(scheduler: f, loadPairs: { [pair] }, prepareSocket: { route, key in
                routes.append(route)
                return (NWConnection(to: key.endpoint, using: key.parameters()), route)
            }, startSocket: { socket, _, end in
                f.sockets.append(socket)
                f.endings.append(end)
            })
            session.resume()
            for _ in 0..<100 where f.sockets.isEmpty { await Task.yield() }
            let deadline = try #require(f.deadlines.first)
            #expect(deadline.delay == 2)
            let end = try #require(f.endings.first)
            if immediateFailure { end("Unreachable") } else { deadline.fire() }
            for _ in 0..<100 where f.sockets.count < 2 { await Task.yield() }
            #expect(deadline.cancelled)
            #expect(routes == [.wired, .automatic])
            #expect(f.sockets.count == 2)
            #expect(f.deadlines.count == 1)
            // Both callbacks can already be on the main queue when reset runs.
            end("Old route ended")
            deadline.fire()
            #expect(session.message.isEmpty)
            #expect(session.saved == pair)
            session.suspend()
            deadline.fire()
            await Task.yield()
            #expect(routes == [.wired, .automatic])
        }
    }

    @Test func backgroundingCancelsRouteDiscoveryBeforeOpeningASavedPair() async throws {
        let pair = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "Cart")
        var attempts = 0
        let session = MobileRemoteSession(loadPairs: { [pair] }, startSocket: { _, _, _ in attempts += 1 })
        session.resume()
        session.suspend()
        try await Task.sleep(for: .milliseconds(500))
        #expect(attempts == 0)
        #expect(session.view.connection == .disconnected)
    }

    @Test func unansweredPairingExpiresAndAllowsAFreshInvitation() throws {
        let f = Fixture()
        let session = f.session()
        session.pair(code: f.code, name: "Cart")
        let deadline = try #require(f.deadlines.first)
        #expect(deadline.delay == 120)
        #expect(session.pairing)
        deadline.fire()
        #expect(!session.pairing)
        #expect(session.saved == nil)
        #expect(session.message == "Pairing timed out. Get a new code on the Mac and try again.")
        f.endings[0]("Old socket ended")
        #expect(session.message.contains("timed out"))
        session.pair(code: RemoteNetworkKey().code, name: "Cart")
        #expect(f.sockets.count == 2)
        #expect(session.pairing)
        session.suspend()
    }

    @Test func cancelAndDuplicateScansCannotReplaceANewerAttempt() throws {
        let f = Fixture()
        let session = f.session()
        session.pair(code: f.code, name: "Cart")
        session.pair(code: f.code, name: "Cart")
        #expect(f.sockets.count == 1)
        let old = try #require(f.deadlines.first)
        session.cancelPairing()
        #expect(old.cancelled)
        #expect(!session.pairing)
        session.pair(code: RemoteNetworkKey().code, name: "Other")
        let current = session.message
        // Simulate both callbacks already being queued before cancellation.
        old.fire()
        f.endings[0]("Old socket ended")
        #expect(session.message == current)
        #expect(session.pairing)
        f.endings[1]("Unavailable")
        #expect(!session.pairing)
        #expect(session.message.contains("Unavailable"))
        #expect(f.deadlines.allSatisfy { $0.cancelled })
    }

    @Test func backgroundingEndsPairingAndClearsApprovalInstructions() {
        let f = Fixture()
        let session = f.session()
        session.pair(code: f.code, name: "Cart")
        session.suspend()
        f.endings[0]("Late failure")
        session.resume()
        #expect(!session.pairing)
        #expect(session.message.contains("stopped"))
        #expect(f.deadlines.allSatisfy { $0.cancelled })
        #expect(f.sockets.count == 1)
    }

    @Test func connectionCheckRequiresAReadableReplyEvenWithEmptyHistory() throws {
        func reply(_ payload: Data?) -> RemoteCommandOutcome {
            .done(.init(request: RequestID(), revisions: .init(selection: 0, queue: 0, operation: 0, settings: 0, state: 0),
                        payload: payload))
        }
        let history = [RemoteQueueRow(recordID: UUID(), title: "Card", stateLabel: "Waiting", summary: "", stateRaw: "queued")]
        let data = try JSONEncoder().encode(history)
        #expect(RemoteConnectionCheck.receivedHistory(reply(data)))
        #expect(RemoteConnectionCheck.receivedHistory(reply(Data("[]".utf8))))
        #expect(!RemoteConnectionCheck.receivedHistory(reply(nil)))
        #expect(!RemoteConnectionCheck.receivedHistory(reply(Data("{}".utf8))))
        #expect(!RemoteConnectionCheck.receivedHistory(.pending))
        #expect(!RemoteConnectionCheck.receivedHistory(.unknown(reason: "Lost reply")))
        #expect(!RemoteConnectionCheck.receivedHistory(.rejected(.unauthorized)))
    }

    @Test func aPreviousReplyCannotPassAfterReconnecting() throws {
        let time = ContinuousClock.now
        var check = RemoteConnectionCheck()
        check.observe(SessionID(), at: time)
        check.begin(interfaces: "wifi", at: time)
        let old = try #require(check.attempt)
        check.observe(nil, at: time + .seconds(1))
        check.begin(interfaces: "other")
        #expect(check.attempt == nil)
        check.observe(SessionID(), at: time + .seconds(4))
        #expect(check.recovery == .seconds(3))
        check.begin(interfaces: "ethernet", at: time + .seconds(4))
        let latest = try #require(check.attempt)
        check.finish(old, success: true, interfaces: "wifi")
        #expect(check.attempt == latest)
        #expect(check.result == .idle)
        check.finish(latest, success: true, interfaces: "ethernet", at: time + .milliseconds(4050))
        #expect(check.result == .replied(elapsed: .milliseconds(50), interfaces: "ethernet", changed: false))
        check.observe(nil)
        #expect(check.result == .idle)
        #expect(check.recovery == nil)
    }

    @Test func switchingAwayAndBackCannotValidateTheOldNetworkMeasurement() throws {
        let time = ContinuousClock.now
        var check = RemoteConnectionCheck()
        check.observe(SessionID(), at: time)
        check.begin(interfaces: "wifi", pathRevision: 2, at: time)
        let request = try #require(check.attempt)
        check.finish(request, success: true, interfaces: "wifi", pathRevision: 4, at: time + .milliseconds(50))
        #expect(check.result == .replied(elapsed: .milliseconds(50), interfaces: "wifi", changed: true))
        check.pathChanged()
        #expect(check.result == .pathChanged)
        check.begin(interfaces: "ethernet", pathRevision: 5, at: time)
        let second = try #require(check.attempt)
        check.finish(second, success: true, interfaces: "ethernet", pathRevision: 5, at: time + .milliseconds(60))
        #expect(check.result == .replied(elapsed: .milliseconds(60), interfaces: "ethernet", changed: false))
        check.pathChanged()
        #expect(check.result == .pathChanged)
        #expect(MobileRemotePath(interfaces: "wifi,ethernet").label == "Wi-Fi, Wired network")
        #expect(!MobileRemotePath(interfaces: "ethernet").label.contains("USB"))
        #expect(MobileRemotePath().label == "Network type unknown")
    }

    @Test func aChangedInterfaceAndAMissingReplyDoNotLookLikeASteadyLink() throws {
        let time = ContinuousClock.now
        var check = RemoteConnectionCheck()
        check.observe(SessionID(), at: time)
        check.begin(interfaces: "wifi", at: time)
        let first = try #require(check.attempt)
        check.begin(interfaces: "ethernet")
        #expect(check.attempt == first)
        check.finish(first, success: true, interfaces: "wifi,ethernet", at: time + .milliseconds(5))
        #expect(check.result == .replied(elapsed: .milliseconds(5), interfaces: "wifi,ethernet", changed: true))
        check.begin(interfaces: "ethernet")
        check.finish(try #require(check.attempt), success: false, interfaces: "ethernet")
        #expect(check.result == .noReply)
    }
}

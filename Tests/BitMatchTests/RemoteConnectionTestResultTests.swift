#if os(macOS)
import Foundation
import Testing
@testable import BitMatch

/// "Test connection" reports on the destination's own row, not as a project
/// error in another window.
@MainActor
struct RemoteConnectionTestResultTests {
    private func makeController() -> MacRemoteBackupController {
        MacRemoteBackupController(
            photographerJobViewModel: PhotographerJobViewModel(
                store: InMemoryPhotographerJobStore(),
                workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography)
            ),
            results: { [] }
        )
    }

    private func makeProfile() throws -> RemoteDestinationProfile {
        RemoteDestinationProfile(
            id: UUID(), name: "Archive", host: "backup.example", port: 22, username: "archive",
            root: try RemoteRelativePath(components: ["Backups"]), verificationMode: .sha256
        )
    }

    @Test func aWorkingConnectionIsReadyAndNotAProjectError() async throws {
        let controller = makeController()
        let profile = try makeProfile()
        #expect(controller.connectionTest(for: profile) == nil)

        await controller.testRemoteProfileNow(profile) { _ in PreflightOnlyProvider() }

        #expect(controller.connectionTest(for: profile) == .ready)
        #expect(controller.photographerJobViewModel.lastError == nil)
    }

    @Test func aFailedConnectionKeepsItsReason() async throws {
        let controller = makeController()
        let profile = try makeProfile()

        await controller.testRemoteProfileNow(profile) { _ in
            PreflightOnlyProvider(preflightError: .authenticationFailed)
        }

        #expect(controller.connectionTest(for: profile)
            == .failed(RemoteBackupError.authenticationFailed.localizedDescription))
        #expect(controller.photographerJobViewModel.lastError == nil)
    }

    @Test func progressShowsWhileTheTestRuns() async throws {
        let controller = makeController()
        let profile = try makeProfile()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let test = Task {
            await controller.testRemoteProfileNow(profile) { _ in
                for await _ in gate { break }
                return PreflightOnlyProvider()
            }
        }

        #expect(await waitUntil { controller.connectionTest(for: profile) == .testing })
        open.finish()
        await test.value

        #expect(controller.connectionTest(for: profile) == .ready)
    }

    /// Plant: in `connectionTest(for:)`, delete `test.profile == profile`.
    @Test func anEditedDestinationShowsNoOldResult() async throws {
        let controller = makeController()
        var profile = try makeProfile()
        await controller.testRemoteProfileNow(profile) { _ in PreflightOnlyProvider() }

        profile.host = "other.example"

        #expect(controller.connectionTest(for: profile) == nil)
    }
}

/// Answers the connection check only. A test never moves files.
private struct PreflightOnlyProvider: RemoteBackupProvider {
    var preflightError: RemoteBackupError?

    func preflight(profile _: RemoteDestinationProfile, credential _: RemoteCredential) async throws -> RemoteProviderCapabilities {
        if let preflightError { throw preflightError }
        return RemoteProviderCapabilities()
    }

    func inspect(path _: RemoteRelativePath) async throws -> RemoteObject? { throw RemoteBackupError.providerUnavailable }
    func ensureDirectory(_: RemoteRelativePath) async throws { throw RemoteBackupError.providerUnavailable }
    func discardTemporary(_: RemoteRelativePath) async throws { throw RemoteBackupError.providerUnavailable }
    func upload(
        local _: URL, toTemporary _: RemoteRelativePath, fromOffset _: Int64, expectedSHA256 _: String,
        progress _: @Sendable (Int64) async -> Void
    ) async throws { throw RemoteBackupError.providerUnavailable }
    func promoteNoReplace(temporary _: RemoteRelativePath, final _: RemoteRelativePath) async throws {
        throw RemoteBackupError.providerUnavailable
    }
    func confirmsOwnedFinal(temporary _: RemoteRelativePath, final _: RemoteRelativePath) async throws -> Bool {
        throw RemoteBackupError.providerUnavailable
    }
    func verificationEvidence(for _: RemoteRelativePath, expectedSHA256 _: String) async throws -> RemoteVerificationEvidence {
        throw RemoteBackupError.providerUnavailable
    }
    func close() async {}
}
#endif

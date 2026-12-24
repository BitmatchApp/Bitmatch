import BitMatchEngine
import Foundation
import SwiftUI
import Testing
@testable import BitMatch

/// Old server uploads stay in the saved data, do nothing, and never touch a card's verdict.
@MainActor
struct ServerUploadRetirementTests {
    private struct SavedServer {
        let profile: RemoteDestinationProfile
        let manifest: RemoteManifest
        let item: RemoteQueueItem
        let job: PhotographerJob

        @MainActor func save(in store: any PhotographerJobStore) throws {
            try store.save(profile)
            try store.save(job)
            try store.save(manifest)
            try store.save(item)
        }
    }

    // Whole seconds: the Mac's store writes dates as ISO 8601.
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    private func card(id: UUID = UUID(), state: PhotographerLocalState = .locallySafe,
                      summaries: [UUID: RemoteBackupCardSummary] = [:]) -> CardIngest {
        let safe = state == .locallySafe
        return CardIngest(
            id: id,
            provenance: CardProvenance(
                photographerID: UUID(), photographerName: "Anna", cameraName: "Sony A7 IV", cardNumber: 1,
                preliminaryFingerprint: "preliminary", confirmedFingerprint: safe ? "confirmed" : nil),
            sourceDisplayName: "CARD1", renderedRelativePath: "Smith/Card-001", localState: state,
            startedAt: date(100), locallySafeAt: safe ? date(200) : nil,
            fileCount: 1, totalBytes: 10, verifiedDestinationCount: safe ? 2 : 0,
            remoteBackupSummaries: summaries)
    }

    private func job(id: UUID = UUID(), name: String, cards: [CardIngest] = [],
                     configuration: RemoteBackupConfiguration? = nil, updatedAt: Date) -> PhotographerJob {
        PhotographerJob(
            id: id, eventDate: date(0), clientName: "Smith", jobName: name, eventType: .wedding,
            photographers: [], recipe: .wedding, requiredLocalCopyCount: 2, cardIngests: cards,
            remoteBackupConfiguration: configuration, createdAt: date(0), updatedAt: updatedAt)
    }

    /// One card whose only file stopped for the reason every version stopped.
    /// Paused, never queued: a queued upload would start by itself.
    private func savedServer(updatedAt: Date, jobID: UUID = UUID(), cardID: UUID = UUID()) throws -> SavedServer {
        let profile = RemoteDestinationProfile(
            id: UUID(), name: "Studio archive", host: "archive.example", port: 2222, username: "anna",
            root: try RemoteRelativePath(components: ["Backups", "2026"]), verificationMode: .sha256)
        let reason = RemoteBackupError.missingCredential.errorDescription
        let entry = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["DCIM", "C0001.MP4"]),
            byteCount: 10, sha256: String(repeating: "a", count: 64))
        let package = try RemoteRelativePath(components: ["Smith", "Card-001"])
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID, destinationProfileID: profile.id,
            packageRelativePath: package, entries: [entry], createdAt: updatedAt)
        let itemID = UUID()
        let item = RemoteQueueItem(
            id: itemID, jobID: jobID, cardIngestID: cardID, destinationProfileID: profile.id,
            manifestID: manifest.id, manifestEntryID: entry.id,
            localArtifactBookmarkReference: "remote-artifact.test",
            localArtifactRelativePath: entry.relativePath,
            remoteRelativePath: try package.appending(path: entry.relativePath),
            temporaryRemoteRelativePath: try RemoteRelativePath(
                components: package.components + ["DCIM", ".bitmatch-upload-\(itemID.uuidString.lowercased())"]),
            state: .paused, uploadedByteCount: 0, retryCount: 0, nextAttemptAt: nil,
            verificationEvidence: .none, errorSummary: reason, createdAt: updatedAt, updatedAt: updatedAt)
        let summary = RemoteBackupCardSummary(
            targetID: profile.id, state: .paused, totalFileCount: 1, totalByteCount: 10,
            errorSummary: reason, updatedAt: updatedAt)
        return SavedServer(
            profile: profile, manifest: manifest, item: item,
            job: job(id: jobID, name: "Old project",
                     cards: [card(id: cardID, summaries: [profile.id: summary])],
                     configuration: RemoteBackupConfiguration(isEnabled: true, destinationProfileID: profile.id),
                     updatedAt: updatedAt))
    }

    // MARK: - Saved data

    /// Plant: in `CardIngest.init(from:)`, set `remoteBackupSummaries = [:]`.
    @Test func oldServerDataSurvivesBothStores() throws {
        let old = try savedServer(updatedAt: date(1_000))
        let persistence = BitMatchPersistenceController(inMemory: true)
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let stores: [any PhotographerJobStore] = [
            CoreDataPhotographerJobStore(context: persistence.container.viewContext),   // Mac
            UserDefaultsPhotographerJobStore(defaults: folders.defaults)                // iPhone and iPad
        ]
        for store in stores {
            try old.save(in: store)
            #expect(try store.profiles() == [old.profile])
            #expect(try store.jobs() == [old.job])
            #expect(try store.manifests() == [old.manifest])
            #expect(try store.queueItems() == [old.item])
        }
    }

    /// Plant: in `RemoteBackupState`, give `.paused` the raw value "stopped".
    @Test func dataWrittenBy033StillReads() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let job = try decoder.decode(PhotographerJob.self, from: Data(DataWrittenBy033.job.utf8))
        let profile = try decoder.decode(RemoteDestinationProfile.self, from: Data(DataWrittenBy033.profile.utf8))
        let manifest = try decoder.decode(RemoteManifest.self, from: Data(DataWrittenBy033.manifest.utf8))
        let item = try decoder.decode(RemoteQueueItem.self, from: Data(DataWrittenBy033.item.utf8))
        #expect(job.remoteBackupConfiguration?.isEnabled == true)
        #expect(job.remoteBackupConfiguration?.destinationProfileID == profile.id)
        #expect(job.cardIngests.first?.localState == .locallySafe)
        #expect(job.cardIngests.first?.remoteBackupSummaries[profile.id]?.state == .paused)
        #expect(profile.host == "archive.example")
        #expect(profile.root.description == "Backups/2026")
        #expect(manifest.entries.count == 1)
        #expect(item.state == .paused)
        #expect(item.manifestID == manifest.id)
    }

    // MARK: - Settings

    /// Someone whose Settings were last open on that page gets General.
    /// Plant: put `case backups = "Backups"` back into `PreferencesPane`.
    @Test func settingsHaveNoServerPage() throws {
        typealias Pane = PreferencesWindow.PreferencesPane
        #expect(Pane(rawValue: "Backups") == nil)
        #expect(!Pane.allCases.contains { $0.title == "Off-site" })
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        folders.defaults.set("Backups", forKey: PreferencesWindow.selectedPaneKey)
        let selected = AppStorage(wrappedValue: Pane.general, PreferencesWindow.selectedPaneKey, store: folders.defaults)
        #expect(selected.wrappedValue == .general)
    }

    // MARK: - Launch

    private final class SaveCount { var value = 0 }

    /// `history` gives a second launch its own file: the first one still holds the lock on its own.
    private func launch(store: CoreDataPhotographerJobStore, folders: CoordinatorFolders,
                        history: String = "history.json") -> MacAppEnvironment {
        MacAppEnvironment.assemble(
            store: store,
            journal: LocalTransferJournal(fileURL: folders.root.appendingPathComponent(history)),
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            defaults: folders.defaults, monitorsVolumes: false)
    }

    /// Plant: in `MacAppEnvironment.assemble`, build `MacRemoteBackupController`
    /// with `makeDefault` and keep it.
    @Test func launchLeavesAnOldServerUploadAlone() async throws {
        let persistence = BitMatchPersistenceController(inMemory: true)
        let saves = SaveCount()
        let store = CoreDataPhotographerJobStore(context: persistence.container.viewContext, saveContext: {
            saves.value += 1
            try $0.save()
        })
        let old = try savedServer(updatedAt: date(1_000))
        try old.save(in: store)
        let newer = job(name: "Today", updatedAt: date(2_000))
        try store.save(newer)
        let before = saves.value
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }

        let app = launch(store: store, folders: folders)
        // Something must not happen, so this is a fixed wait and not `waitUntil`.
        try await Task.sleep(for: .milliseconds(500))
        withExtendedLifetime(app) {}
        #expect(saves.value == before)
        let savedOld = try store.jobs().first { $0.id == old.job.id }
        #expect(savedOld == old.job)
        #expect(try store.queueItems() == [old.item])

        let next = launch(store: store, folders: folders, history: "history-2.json")
        #expect(next.coordinator.photographerJobViewModel.activeJob?.id == newer.id)
    }

    /// Plant: the same.
    @Test func launchKeepsTheInterruptedCardMessage() async throws {
        let persistence = BitMatchPersistenceController(inMemory: true)
        let store = CoreDataPhotographerJobStore(context: persistence.container.viewContext)
        try savedServer(updatedAt: date(1_000)).save(in: store)
        try store.save(job(name: "Today", cards: [card(state: .copying)], updatedAt: date(2_000)))
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }

        let app = launch(store: store, folders: folders)
        let projects = app.coordinator.photographerJobViewModel
        let message = "Recovered 1 interrupted photographer card"
        #expect(projects.lastError?.hasPrefix(message) == true)
        try await Task.sleep(for: .milliseconds(500))
        withExtendedLifetime(app) {}
        #expect(projects.lastError?.hasPrefix(message) == true)
    }

    // MARK: - BitMatch Remote

    /// Plant: in `remoteProjectState`, fill `uploadStatus` from the card's summaries again.
    @Test func remoteNoLongerCarriesServerUploadProgress() async throws {
        let fixture = try await SharedProjectFixture.make()
        let project = try #require(fixture.jobs.activeJob)
        let active = try #require(fixture.jobs.activeCard)
        let old = try savedServer(updatedAt: date(1_000), jobID: project.id, cardID: active.id)
        fixture.jobs.refreshRemoteBackupSummary(for: active.id, items: [old.item])
        #expect(fixture.jobs.activeCard?.remoteBackupSummaries.isEmpty == false)

        let state = fixture.coordinator.remoteProjectState
        #expect(state.uploadStatus.isEmpty)
        let sent = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        #expect(sent.contains("\"uploadStatus\""))   // an older iPad still needs the field
        await fixture.cleanup()
    }

    // MARK: - The sentence

    /// Plant: in `hasSavedSetup`, look only at `profiles`.
    @Test func onlyPeopleWhoSetUpAServerAreTold() throws {
        let old = try savedServer(updatedAt: date(1_000))
        let plain = job(name: "Plain", cards: [card()], updatedAt: date(1_000))
        let switchedOff = job(name: "Off", configuration: .init(isEnabled: false), updatedAt: date(1_000))
        let switchedOn = job(name: "On", configuration: .init(isEnabled: true), updatedAt: date(1_000))
        let onlyResult = job(name: "Result", cards: old.job.cardIngests, updatedAt: date(1_000))
        #expect(!ServerUploadRetirement.hasSavedSetup(profiles: [], jobs: []))
        #expect(!ServerUploadRetirement.hasSavedSetup(profiles: [], jobs: [plain, switchedOff]))
        #expect(ServerUploadRetirement.hasSavedSetup(profiles: [old.profile], jobs: []))
        #expect(ServerUploadRetirement.hasSavedSetup(profiles: [], jobs: [switchedOn]))
        #expect(ServerUploadRetirement.hasSavedSetup(profiles: [], jobs: [onlyResult]))
    }

    /// Plant: in `GeneralSettings`, don't save `serverNoticeWasAnswered`.
    @Test func theSentenceStaysUntilOKAndDoesNotComeBack() throws {
        let persistence = BitMatchPersistenceController(inMemory: true)
        let store = CoreDataPhotographerJobStore(context: persistence.container.viewContext)
        let old = try savedServer(updatedAt: date(1_000))
        try store.save(old.profile)
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }

        let first = launch(store: store, folders: folders)
        #expect(first.coordinator.showsServerUploadNotice)
        let withoutOK = launch(store: store, folders: folders, history: "history-2.json")
        #expect(withoutOK.coordinator.showsServerUploadNotice)
        withoutOK.coordinator.dismissServerUploadNotice()
        #expect(!withoutOK.coordinator.showsServerUploadNotice)
        let afterOK = launch(store: store, folders: folders, history: "history-3.json")
        #expect(!afterOK.coordinator.showsServerUploadNotice)
        #expect(try store.profiles() == [old.profile])   // OK deletes nothing
    }
}

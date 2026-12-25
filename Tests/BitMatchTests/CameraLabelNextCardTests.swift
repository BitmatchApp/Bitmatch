import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// What happens to the camera label when a card from another camera is
/// chosen: names BitMatch filled in are replaced, typed names stay.
@MainActor
@Suite(.serialized)
struct CameraLabelNextCardTests {
    private final class Fixture {
        let name = "BitMatchTests.CameraLabelNextCard.\(UUID().uuidString)"
        let defaults: UserDefaults
        let memory: CameraMemoryService
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        init() throws {
            defaults = try #require(UserDefaults(suiteName: name))
            memory = CameraMemoryService(userDefaults: defaults)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        /// Called from each test's `defer`, so the cards outlive detection.
        func cleanup() {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: name)
        }

        @MainActor func model() -> CameraLabelModel {
            CameraLabelModel(defaults: defaults, cameraMemory: memory)
        }

        func sonyCard(kind: String, id: String) throws -> URL {
            let card = root.appendingPathComponent(UUID().uuidString)
            let media = card.appendingPathComponent("PRIVATE/M4ROOT")
            try FileManager.default.createDirectory(
                at: media.appendingPathComponent("CLIP"), withIntermediateDirectories: true
            )
            let xml = "<MediaProfile><Properties><System systemId=\"\(id)\" systemKind=\"\(kind)\"/></Properties></MediaProfile>"
            try Data(xml.utf8).write(to: media.appendingPathComponent("MEDIAPRO.XML"))
            return card
        }

        func fx6() throws -> URL { try sonyCard(kind: "ILME-FX6V ver.5.010", id: "FX6-0001") }
        func a7s() throws -> URL { try sonyCard(kind: "ILCE-7SM3 ver.1.00", id: "A7S-0002") }
    }

    private func detect(_ card: URL, serial: String, in model: CameraLabelModel) async {
        model.detectCameraWithMemory(at: card)
        #expect(await waitUntil(timeout: .seconds(10)) { model.currentFingerprint?.serialNumber == serial })
    }

    /// Plant: in `CameraMemoryService.getRememberedLabel`, delete `!label.isEmpty`.
    @Test func aNewSonyCameraKeepsTheTypedLabel() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        model.settings.label = "A-Cam"

        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "A-Cam")
    }

    /// Plant: in `detectCameraWithMemory`, delete the `labelAtStart` check.
    @Test func aNameTypedDuringDetectionWins() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        let card = try fixture.fx6()
        await detect(card, serial: "FX6-0001", in: model)
        model.settings.label = "Remembered"
        #expect(await waitUntil(timeout: .seconds(5)) {
            model.currentFingerprint.flatMap { fixture.memory.getRememberedLabel(for: $0) } == "Remembered"
        })
        model.settings.label = ""
        model.detectCameraWithMemory(at: card)
        model.settings.label = "Typed"
        #expect(await waitUntil(timeout: .seconds(10)) { model.currentFingerprint != nil })
        #expect(model.settings.label == "Typed")
    }

    /// Same plant.
    @Test func aNewSonyCameraGetsItsAutomaticName() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()

        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "A7SIII")
    }

    /// Plant: in `settingsDidChange`, delete `!labelIsAutomatic`.
    @Test func aGuessedNameIsNotRemembered() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let card = try fixture.fx6()
        let model = fixture.model()
        await detect(card, serial: "FX6-0001", in: model)
        #expect(model.settings.label == "FX6")

        let camera = try #require(model.currentFingerprint)
        #expect(fixture.memory.getRememberedLabel(for: camera) == nil)
    }

    /// Earlier versions saved the guess as if it had been typed.
    /// Plant: in `cameraName`, delete the
    /// `guesses` condition.
    @Test func aGuessSavedByAnOlderVersionDoesNotReplaceATypedLabel() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let card = try fixture.fx6()
        let model = fixture.model()
        await detect(card, serial: "FX6-0001", in: model)
        fixture.memory.rememberLabel("FX6", for: try #require(model.currentFingerprint))
        model.clearCameraLabel()
        model.settings.label = "A-Cam"

        await detect(card, serial: "FX6-0001", in: model)

        #expect(model.settings.label == "A-Cam")
    }

    /// A name typed for the A7S does not end up on the FX6's next card,
    /// which BitMatch named before. An older version saved that name.
    /// Plant: in `cameraName`, drop `isLabel`.
    @Test(arguments: [false, true], [false, true])
    func aNameTypedForOneCameraDoesNotReplaceAnothersGuess(savedByOlderVersion: Bool, relaunches: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fx6 = try fixture.fx6()
        let a7s = try fixture.a7s()
        var model = fixture.model()
        await detect(fx6, serial: "FX6-0001", in: model)
        #expect(model.settings.label == "FX6")
        if savedByOlderVersion {
            fixture.memory.rememberLabel("FX6", for: try #require(model.currentFingerprint))
            fixture.defaults.removeObject(forKey: CameraLabelModel.guessedCamerasKey)
        }
        // Start clears the source but keeps the settings for the next card.
        model.clearDetectionPreservingSettings()
        await detect(a7s, serial: "A7S-0002", in: model)
        model.settings.label = "B-Cam"
        model.clearDetectionPreservingSettings()
        if relaunches { model = fixture.model() }

        await detect(fx6, serial: "FX6-0001", in: model)
        #expect(model.settings.label == "FX6")
        model.clearDetectionPreservingSettings()
        await detect(a7s, serial: "A7S-0002", in: model)
        #expect(model.settings.label == "B-Cam")
    }

    /// Typed between two cards, with no card chosen: it is for the next one.
    /// Plant: in `isLabel`, ignore `typedLabel.label`.
    @Test func aNameTypedBetweenCardsStaysForAGuessedCamera() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fx6 = try fixture.fx6()
        let model = fixture.model()
        await detect(fx6, serial: "FX6-0001", in: model)
        model.clearDetectionPreservingSettings()
        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)
        model.settings.label = "B-Cam"
        model.clearDetectionPreservingSettings()
        model.settings.label = "A-Cam"

        await detect(fx6, serial: "FX6-0001", in: model)

        #expect(model.settings.label == "A-Cam")
    }

    /// A card added during a copy follows the same rule as one chosen in Setup.
    /// Plant: in `settingsForAddedCard`, return early for a typed label.
    @Test func anAddedCardIsNamedLikeACardInSetup() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fx6 = try fixture.fx6()
        let a7s = try fixture.a7s()
        let model = fixture.model()
        await detect(fx6, serial: "FX6-0001", in: model)
        model.clearDetectionPreservingSettings()
        await detect(a7s, serial: "A7S-0002", in: model)
        model.settings.label = "B-Cam"
        let running = model.settings

        let guessed = await model.settingsForAddedCard(at: fx6, like: running)
        #expect(guessed.label == "FX6")
        #expect(guessed.labelIsAutomatic == true)
        let same = await model.settingsForAddedCard(at: a7s, like: running)
        #expect(same.label == "B-Cam")
        #expect(same.labelIsAutomatic == nil)
        // BitMatch has never seen this camera, so the typed name stays.
        let new = await model.settingsForAddedCard(
            at: try fixture.sonyCard(kind: "ILME-FX3 ver.1.00", id: "FX3-0003"), like: running)
        #expect(new.label == "B-Cam")
        #expect(new.labelIsAutomatic == nil)
        // The card in Setup keeps its name.
        #expect(model.settings.label == "B-Cam")
    }

    @Test func aRememberedLabelStillComesBack() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let card = try fixture.a7s()
        let first = fixture.model()
        await detect(card, serial: "A7S-0002", in: first)
        first.settings.label = "B-Cam"
        first.clearCameraLabel()

        await detect(card, serial: "A7S-0002", in: first)

        #expect(first.settings.label == "B-Cam")
    }

    /// Plant: in `detectCameraWithMemory`, delete
    /// `if labelIsAutomatic { settings.label = "" }`.
    @Test func anAutomaticNameIsReplacedByTheNextCamera() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        await detect(try fixture.fx6(), serial: "FX6-0001", in: model)
        #expect(model.settings.label == "FX6")
        // Start clears the source but keeps the settings for the next card.
        model.clearDetectionPreservingSettings()

        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "A7SIII")
    }

    /// Same plant. The old name is gone before the new card is identified.
    @Test func anAutomaticNameIsClearedForAnUnknownCamera() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        await detect(try fixture.fx6(), serial: "FX6-0001", in: model)
        let plain = fixture.root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        model.detectCameraWithMemory(at: plain)

        #expect(model.settings.label.isEmpty)
        #expect(await waitUntil(timeout: .seconds(10)) { model.detectedCameraName == nil })
        #expect(model.settings.label.isEmpty)
    }

    /// Plant: in `settings`' `didSet`, delete the `labelIsAutomatic` line.
    @Test func aTypedNameStaysForTheNextCamera() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        await detect(try fixture.fx6(), serial: "FX6-0001", in: model)
        model.settings.label = "Ceremony"
        // Another naming choice does not make the label automatic again.
        model.settings.groupByCamera = true

        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "Ceremony")
    }

    /// Plant: in `init`, delete the `labelIsAutomatic` line.
    @Test func anAutomaticNameIsStillReplacedAfterARelaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        await detect(try fixture.fx6(), serial: "FX6-0001", in: fixture.model())

        let relaunched = fixture.model()
        #expect(relaunched.settings.label == "FX6")
        await detect(try fixture.a7s(), serial: "A7S-0002", in: relaunched)

        #expect(relaunched.settings.label == "A7SIII")
    }

    /// Versions up to 0.3.3 saved a name from a card without saying that it
    /// was automatic. It must not end up on the next camera's folder.
    /// Plant: in `init`, read only the saved flag.
    @Test func aCameraNameSavedByAnOlderVersionIsReplaced() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.defaults.set(try JSONEncoder().encode(CameraLabelSettings(label: "FX6")),
                             forKey: CameraLabelModel.settingsKey)
        let updated = fixture.model()
        #expect(updated.settings.label == "FX6")

        await detect(try fixture.a7s(), serial: "A7S-0002", in: updated)

        #expect(updated.settings.label == "A7SIII")
    }

    /// Plant: in `init`, treat every name saved without the flag as automatic.
    @Test func aTypedNameSavedByAnOlderVersionStays() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.defaults.set(try JSONEncoder().encode(CameraLabelSettings(label: "Ceremony")),
                             forKey: CameraLabelModel.settingsKey)
        let updated = fixture.model()

        await detect(try fixture.a7s(), serial: "A7S-0002", in: updated)

        #expect(updated.settings.label == "Ceremony")
    }

    /// The calls Edit and Cancel make on the label model for a waiting card.
    /// Plant: in `settings`' `didSet`, delete
    /// `|| settings.label == setAsideAutomaticLabel`.
    @Test func cancellingAQueuedCardEditKeepsTheNameAutomatic() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        await detect(try fixture.fx6(), serial: "FX6-0001", in: model)
        let composer = model.settings
        var queued = composer
        queued.label = "Queued"

        model.clearDetectionPreservingSettings()
        model.settings = queued
        model.clearDetectionPreservingSettings()
        model.settings = composer
        #expect(model.settings.label == "FX6")
        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "A7SIII")
    }

    /// An edit to a waiting card can stop the read of the chosen card. A name
    /// typed during that read still beats the remembered one afterwards.
    /// Plant: in `detectCameraWithMemory`, ignore the `labelAtStart` argument.
    @Test func aNameTypedDuringAStoppedReadStillWins() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let card = try fixture.fx6()
        let model = fixture.model()
        await detect(card, serial: "FX6-0001", in: model)
        model.settings.label = "Remembered"
        model.clearCameraLabel()
        model.detectCameraWithMemory(at: card)
        model.settings.label = "Typed"
        let read = try #require(model.unfinishedRead)
        model.clearDetectionPreservingSettings()

        model.detectCameraWithMemory(at: read.card, labelAtStart: read.labelAtStart)

        #expect(await waitUntil(timeout: .seconds(10)) { model.currentFingerprint?.serialNumber == "FX6-0001" })
        #expect(model.settings.label == "Typed")
        #expect(model.unfinishedRead == nil)
    }

    @Test func cancellingAQueuedCardEditKeepsATypedName() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        await detect(try fixture.fx6(), serial: "FX6-0001", in: model)
        model.settings.label = "Ceremony"
        let composer = model.settings
        var queued = composer
        queued.label = "Queued"

        model.clearDetectionPreservingSettings()
        model.settings = queued
        model.clearDetectionPreservingSettings()
        model.settings = composer
        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "Ceremony")
    }
}

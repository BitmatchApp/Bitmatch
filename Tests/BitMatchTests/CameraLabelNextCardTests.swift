import Foundation
import Testing
@testable import BitMatch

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

        deinit {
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
        let model = fixture.model()
        model.settings.label = "A-Cam"

        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "A-Cam")
    }

    /// Same plant.
    @Test func aNewSonyCameraGetsItsAutomaticName() async throws {
        let fixture = try Fixture()
        let model = fixture.model()

        await detect(try fixture.a7s(), serial: "A7S-0002", in: model)

        #expect(model.settings.label == "A7SIII")
    }

    @Test func aRememberedLabelStillComesBack() async throws {
        let fixture = try Fixture()
        let card = try fixture.a7s()
        let first = fixture.model()
        await detect(card, serial: "A7S-0002", in: first)
        first.settings.label = "B-Cam"
        first.clearCameraLabel()

        await detect(card, serial: "A7S-0002", in: first)

        #expect(first.settings.label == "B-Cam")
    }
}

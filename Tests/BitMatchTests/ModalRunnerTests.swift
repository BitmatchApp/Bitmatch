import Foundation
import Testing
@testable import BitMatch

@MainActor
@Suite(.serialized)
struct ModalRunnerTests {
    /// The loop stands in for `NSAlert.runModal()`.
    /// Plant: in `ModalRunner.run`, call `show()` directly.
    @Test func theAppGoesOnWhileAWindowWaits() async {
        let ran = Locked(false)
        await ModalRunner.run {
            Task { @MainActor in ran.set(true) }
            let end = Date().addingTimeInterval(2)
            while !ran.value, Date() < end {
                RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05))
            }
        }
        #expect(ran.value)
    }

    /// Plant: in `ModalRunner.run`, do not wait for the previous window.
    @Test func theSecondWindowWaitsForTheFirst() async {
        let log = Locked<[String]>([])
        let first = Task {
            await ModalRunner.run {
                log.mutate { $0.append("first opens") }
                let end = Date().addingTimeInterval(0.3)
                while Date() < end { RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05)) }
                log.mutate { $0.append("first closes") }
            }
        }
        #expect(await waitUntil { log.value == ["first opens"] })
        let second = Task { await ModalRunner.run { log.mutate { $0.append("second opens") } } }
        await first.value
        await second.value
        #expect(log.value == ["first opens", "first closes", "second opens"])
    }
}

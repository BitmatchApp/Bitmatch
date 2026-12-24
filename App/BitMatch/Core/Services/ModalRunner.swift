import Foundation

/// Shows a window that waits for an answer, without stopping the app behind it.
///
/// A modal window started inside a main-actor task keeps that task's turn
/// until somebody closes it, so no other main-actor work runs meanwhile: not
/// the queue, and not an answer to a paired iPad. The run loop starts it here,
/// outside any task. A second window waits until the first one is closed.
@MainActor
enum ModalRunner {
    private static var last: Task<Void, Never>?

    static func run<Answer: Sendable>(_ show: @escaping @MainActor @Sendable () -> Answer) async -> Answer {
        let previous = last
        let mine = Task { @MainActor in
            await previous?.value
            return await withCheckedContinuation { continuation in
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated { continuation.resume(returning: show()) }
                }
            }
        }
        last = Task { _ = await mine.value }
        return await mine.value
    }
}

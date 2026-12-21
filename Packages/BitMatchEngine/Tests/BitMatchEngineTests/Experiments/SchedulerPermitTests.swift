#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Testing
import Foundation
import Synchronization
@testable import BitMatchEngine

extension SchedulerTests {
    struct LoanState: Sendable {
        var donors = 0, all = 0, early = 0, peak = 0, primary = 0
        var timedOut = false
    }
    @Test(arguments: [2, 4])
    func cardMakesProgressWhenEveryDonorStalls(workers: Int) async throws {
        let lab = try Lab(length: 16384)
        defer { lab.close() }
        let n = 24
        for i in 2...n {
            try lab.data.write(
                to: lab.source.appendingPathComponent(String(i) + ".mov"), options: .withoutOverwriting)
        }
        let state = Mutex(LoanState())
        var h = DestinationWriter.FanOutHooks(beforeWrite: { i, _, _ in
            guard i == 2 else { return }
            // Block every active relay until we have the entire primary.
            for _ in 0..<1000 {
                if state.withLock({ $0.primary == n || $0.timedOut }) { return }
                try await Task.sleep(for: .milliseconds(4))
            }
            state.withLock { $0.timedOut = true }
        })
        h.useVerifiedRelay = true
        h.slotLab = { stage, delta in
            state.withLock { v in
                v.all += delta
                v.peak = max(v.peak, v.all)
                if stage == "donor" { v.donors += delta }
                if v.primary < n { v.early = max(v.early, v.donors) }
            }
        }
        let engine = TransferPipeline(
            fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
            concurrency: { .init(copyWorkers: workers, verifyWorkers: 2) }, fanOutHooks: h)
        let op = try await engine.performFileOperation(
            sourceURL: lab.source, destinationURLs: lab.output,
            verificationMode: .standard, settings: .init(), progressCallback: { _ in },
            onFileResult: { r in
                if r.success, r.verificationResult?.isValid == true,
                    r.destinationURL.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                        == "P"
                {
                    state.withLock { $0.primary += 1 }
                }
            })
        let done = state.withLock { $0 }
        #expect(!done.timedOut)
        #expect(done.primary == n && done.early > 0 && done.early < workers)
        #expect(done.all == 0 && done.donors == 0 && done.peak <= workers)
        #expect(
            op.results.count == 3 * n
                && op.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
    }
}
#endif

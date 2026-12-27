import AppKit
import BitMatchEngine
import SwiftUI
import Testing
@testable import BitMatch

@MainActor
struct SafeHeroRingTests {
    /// A card that finished behind another app shows a closed ring when the
    /// window comes to the front. Plant: close the ring only if it animates.
    @Test func ringStaysClosedWhenTheWindowBecomesActiveLater() async throws {
        let fixture = try QueuePresentationFixture(); defer { fixture.cleanup() }
        let record = try fixture.record(name: "A001", state: .completed, results: [.verified])
        let row = try #require(QueueSessionPresentation.make(
            records: [record], sessionIDs: [record.id], progress: nil, mountedSourceIDs: []).rows.first)
        let outcome = try #require(row.outcome)
        func hero(_ animate: Bool) -> some View {
            SafeTransferHero(outcome: outcome, animate: animate)
                .frame(width: 400, height: 60).background(.black).environment(\.colorScheme, .dark)
        }
        let host = NSHostingView(rootView: hero(false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 60),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try ringBottomGreen(host) > 0.5)
        host.rootView = hero(true)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(try ringBottomGreen(host) > 0.5)
    }

    /// The brightest green at the bottom of the ring, half way round.
    private func ringBottomGreen(_ view: NSView) throws -> CGFloat {
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        return (44...52).compactMap { y in
            image.colorAt(x: Int(19 * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB)?.greenComponent
        }.max() ?? 0
    }
}

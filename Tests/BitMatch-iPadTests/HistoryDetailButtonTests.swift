import SwiftUI
import UIKit
import XCTest
@testable import BitMatch_iPad

/// A List row runs a button that has no explicit style wherever the row is
/// tapped. An expanded History entry is one long row with text and buttons.
@MainActor
final class HistoryDetailButtonTests: XCTestCase {
    private final class Taps { var count = 0 }

    /// Plant: remove `.buttonStyle(.bordered)` from `HistoryDetailButton`.
    func testATapOnTheRowDoesNotRunItsButton() async throws {
        let plain = Taps(), detail = Taps()
        // The control proves that the simulated row tap reaches a button.
        try await tapRow { Button("Retry") { plain.count += 1 } }
        XCTAssertGreaterThan(plain.count, 0, "The simulated row tap no longer reaches a plain button")

        try await tapRow { HistoryDetailButton("Retry") { detail.count += 1 } }
        XCTAssertEqual(detail.count, 0)
    }

    /// Selects the row the way the collection view behind a List does.
    private func tapRow(@ViewBuilder button: () -> some View) async throws {
        let row = VStack(alignment: .leading) {
            Text("Rechecks copies and retries unfinished work.")
            button()
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: List { row })
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let list = try XCTUnwrap(Self.collectionView(in: window), "A List is no longer a collection view")
        let path = IndexPath(item: 0, section: 0)
        XCTAssertNotNil(list.cellForItem(at: path))
        let delegate = try XCTUnwrap(list.delegate)
        guard delegate.collectionView?(list, shouldHighlightItemAt: path) ?? true else { return }
        if delegate.collectionView?(list, shouldSelectItemAt: path) ?? true {
            list.selectItem(at: path, animated: false, scrollPosition: [])
            delegate.collectionView?(list, didSelectItemAt: path)
        }
        if delegate.collectionView?(list, canPerformPrimaryActionForItemAt: path) ?? true {
            delegate.collectionView?(list, performPrimaryActionForItemAt: path)
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    private static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        return view.subviews.lazy.compactMap { collectionView(in: $0) }.first
    }
}

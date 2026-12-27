import AppKit
import SwiftUI
import Testing
@testable import BitMatch

@MainActor
struct HistoryMessageLayoutTests {
    /// macOS takes the window's smallest height from the content at no width.
    /// A long message, one letter to a line, made the window 4,457 points tall.
    /// Plant: remove the smallest width.
    @Test func aLongMessageDoesNotStretchTheWindow() {
        let text = String(repeating: "The existing ASC MHL record was kept as it is. ", count: 8)
        let host = NSHostingController(rootView: HistoryMessage(text: text).font(.callout))
        #expect(host.sizeThatFits(in: .zero).height < 300)
        #expect(host.sizeThatFits(in: CGSize(width: 860, height: 600)).height > 25, "The whole message still shows")
    }
}

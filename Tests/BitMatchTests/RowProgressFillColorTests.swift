import AppKit
import SwiftUI
import Testing
@testable import BitMatch

struct RowProgressFillColorTests {
    /// A copying row must not turn green on a Mac whose accent colour is green.
    /// Plant: return `Color.accentColor` from `RowProgressFill.ink`.
    @Test(arguments: [(ColorScheme.dark, 0.30, 0.84, 0.94), (.light, 0.0, 0.35, 0.56)])
    func aCopyingRowUsesBitMatchsOwnBlue(scheme: ColorScheme, red: Double, green: Double, blue: Double) throws {
        let ink = try #require(NSColor(RowProgressFill.ink(scheme)).usingColorSpace(.sRGB))
        #expect(abs(ink.redComponent - red) < 0.01)
        #expect(abs(ink.greenComponent - green) < 0.01)
        #expect(abs(ink.blueComponent - blue) < 0.01)
    }
}

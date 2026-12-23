import SwiftUI
import Testing
@testable import BitMatch

/// Status words must stay readable in both appearances and with Increase Contrast.
struct StatusTextContrastTests {
    private let tints: [CardSafetyTint] = [.gray, .blue, .green, .amber, .red]
    /// The Mac's dark window and the raised panel on it.
    private let darkSurfaces = [TintComponents(0x1E, 0x1E, 0x1E), TintComponents(0x25, 0x27, 0x2B)]

    private func luminance(_ components: TintComponents) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(components.red) + 0.7152 * linear(components.green) + 0.0722 * linear(components.blue)
    }

    private func contrast(_ first: TintComponents, _ second: TintComponents) -> Double {
        let values = [luminance(first), luminance(second)].sorted()
        return (values[1] + 0.05) / (values[0] + 0.05)
    }

    @Test func increaseContrastBrightensWordsOnDarkSurfaces() throws {
        for tint in tints {
            let words = try #require(tint.textComponents(scheme: .dark, increasedContrast: true))
            for surface in darkSurfaces {
                #expect(contrast(words, surface) >= 7, "\(tint) is below 7:1 on a dark surface")
            }
        }
    }

    @Test func lightModeAndTheSolidPillKeepTheDarkValues() {
        for tint in tints {
            #expect(tint.textComponents(scheme: .light, increasedContrast: true) == tint.lightComponents)
            #expect(tint.textComponents(scheme: .light, increasedContrast: false) == tint.lightComponents)
            #expect(tint.textComponents(scheme: .dark, increasedContrast: false) == nil)
        }
        // White words sit on this green, so it must not brighten.
        #expect(CardSafetyTint.green.fillComponents(scheme: .dark, increasedContrast: true)
            == TintComponents(0x1B, 0x7F, 0x37))
        #expect(CardSafetyTint.green.fillComponents(scheme: .dark, increasedContrast: false) == nil)
    }
}

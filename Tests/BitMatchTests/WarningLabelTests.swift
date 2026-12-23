import AppKit
import SwiftUI
import Testing
@testable import BitMatch

@MainActor
struct WarningLabelTests {
    /// Counts near-black pixels on white. Amber never gets that dark, so
    /// words drawn in amber leave none.
    private func darkPixels(_ view: some View) throws -> Int {
        let renderer = ImageRenderer(content: view.padding(8).background(Color.white).environment(\.colorScheme, .light))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        var bytes = [UInt8](repeating: 255, count: image.width * image.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        try #require(drawn)
        return stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] < 90 && bytes[$0 + 1] < 90 && bytes[$0 + 2] < 90 }.count
    }

    @Test func warningWordsUseThePrimaryColourInLightMode() throws {
        #expect(try darkPixels(WarningLabel(text: "Do not erase the card").font(.title)) > 50)
        // The icon alone stays amber, so the dark pixels above are the words.
        #expect(try darkPixels(WarningLabel(text: "Do not erase the card").font(.title).labelStyle(.iconOnly)) == 0)
    }
}

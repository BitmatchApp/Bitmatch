#if os(macOS)
import AppKit
import SwiftUI

/// The box around every text field in the Mac's Settings. A one-line field and
/// the notes share it, so that edges, border and first line match.
struct SettingsFieldBox: ViewModifier {
    nonisolated static let width: CGFloat = 320
    nonisolated static let topPadding: CGFloat = 4
    nonisolated static let textInset: CGFloat = 7
    /// Where a text editor's first line stands in the box. It has no text
    /// baseline of its own for the title beside it.
    nonisolated static let firstBaseline = topPadding + NSFont.preferredFont(forTextStyle: .body).ascender

    @FocusState private var isFocused: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control)
        content
            .focused($isFocused)
            .focusEffectDisabled()
            .padding(.vertical, Self.topPadding)
            .frame(width: Self.width)
            .background {
                // The edge around the text takes a click too.
                shape.fill(Color(nsColor: .textBackgroundColor)).onTapGesture { isFocused = true }
            }
            .overlay {
                shape.strokeBorder(isFocused ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary.opacity(contrast == .increased ? 0.8 : 0.25)),
                                   lineWidth: isFocused ? 2 : 1)
                    .allowsHitTesting(false)
            }
    }
}

/// A one-line text field in the Mac's Settings.
struct SettingsTextField: View {
    let title: String
    @Binding var text: String
    var prompt = ""

    var body: some View {
        TextField("", text: $text, prompt: Text(prompt).foregroundStyle(.secondary))
            // Inside a Form even an empty title takes room and moves the text.
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(.body)
            .multilineTextAlignment(.leading)
            .accessibilityLabel(title)
            .padding(.horizontal, SettingsFieldBox.textInset)
            .modifier(SettingsFieldBox())
    }
}
#endif

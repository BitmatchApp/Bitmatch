import SwiftUI

/// The shared empty location box; its entire area opens the picker.
struct SetupLocationPicker: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.colorScheme) private var scheme
    let isEnabled: Bool
    let action: () -> Void
    var minimumHeight: CGFloat = 88

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: Spacing.row) {
                MediaGlyph(symbol: symbol, size: 36)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(WorkflowColor.accent(scheme))
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: minimumHeight)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.65)
    }
}

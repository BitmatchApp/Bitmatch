import SwiftUI

/// The visual tokens (visual polish spec §7): one spacing scale, one
/// radius scale, and the semantic tint palette with iOS light values and
/// Increase Contrast variants. Custom surfaces use these; system Forms,
/// sheets and controls keep their own metrics.
enum Spacing {
    static let xs: CGFloat = 4
    static let small: CGFloat = 8
    static let row: CGFloat = 12
    static let container: CGFloat = 16
    static let section: CGFloat = 24
    static let large: CGFloat = 32

    static let gutter: CGFloat = 24
    static let controlSmall: CGFloat = 28
    static let control: CGFloat = 32
    static let bar: CGFloat = 56
}

enum Radius {
    static let container: CGFloat = 12
    static let control: CGFloat = 8

    /// A surface nested inside another: outer minus padding, floored at 4.
    static func nested(outer: CGFloat, padding: CGFloat) -> CGFloat {
        max(outer - padding, 4)
    }
}

/// RGB components (0...1) of a tint on a light surface. Kept as data so
/// the 4.5:1 contrast requirement is testable without rendering.
struct TintComponents: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    init(_ red: Int, _ green: Int, _ blue: Int) {
        self.red = Double(red) / 255
        self.green = Double(green) / 255
        self.blue = Double(blue) / 255
    }

    var color: Color { Color(red: red, green: green, blue: blue) }
}

extension CardSafetyTint {
    /// The tint on a light surface (iOS light mode), chosen to clear
    /// 4.5:1 against white. The dark values stay the system colours,
    /// which the Mac's forced-dark appearance already uses.
    var lightComponents: TintComponents {
        switch self {
        case .gray: return TintComponents(0x5A, 0x5A, 0x5A)
        case .blue: return TintComponents(0x05, 0x50, 0xAE)
        case .green: return TintComponents(0x1B, 0x7F, 0x37)
        case .amber: return TintComponents(0xBC, 0x4C, 0x00)
        case .red: return TintComponents(0xB6, 0x23, 0x24)
        }
    }

    /// Increase Contrast words and icons on a dark surface: brighter than
    /// the system colours, at least 7:1 on the Mac's dark window.
    var darkIncreasedContrastComponents: TintComponents {
        switch self {
        case .gray: return TintComponents(0xC7, 0xC7, 0xCC)
        case .blue: return TintComponents(0x7C, 0xC0, 0xFF)
        case .green: return TintComponents(0x5B, 0xE0, 0x7F)
        case .amber: return TintComponents(0xFF, 0xB8, 0x4D)
        case .red: return TintComponents(0xFF, 0x9A, 0x92)
        }
    }

    /// Nil where the system colour is used unchanged.
    func textComponents(scheme: ColorScheme, increasedContrast: Bool) -> TintComponents? {
        if scheme == .light { return lightComponents }
        return increasedContrast ? darkIncreasedContrastComponents : nil
    }

    /// An opaque fill behind white words, which Increase Contrast uses on
    /// both appearances. Nil where the system colour is used unchanged.
    func fillComponents(scheme: ColorScheme, increasedContrast: Bool) -> TintComponents? {
        increasedContrast || scheme == .light ? lightComponents : nil
    }

    /// The tint for words and icons in the current appearance.
    func color(scheme: ColorScheme, increasedContrast: Bool) -> Color {
        if let components = textComponents(scheme: scheme, increasedContrast: increasedContrast) {
            return components.color
        }
        return color
    }

    /// The fill of a solid label; callers add the 1 pt border under
    /// Increase Contrast (see `QueueStateLabel`).
    func fillColor(scheme: ColorScheme, increasedContrast: Bool) -> Color {
        if let components = fillComponents(scheme: scheme, increasedContrast: increasedContrast) {
            return components.color
        }
        return color
    }
}

extension TransferPlanStatusTone {
    func color(scheme: ColorScheme, increasedContrast: Bool) -> Color {
        let tint: CardSafetyTint = switch self {
        case .success: .green
        case .info: .blue
        case .warning: .amber
        case .error: .red
        }
        return tint.color(scheme: scheme, increasedContrast: increasedContrast)
    }
}

/// A warning whose words use the primary colour, so they stay readable in
/// light mode. Only the icon carries the amber.
struct WarningLabel: View {
    let text: String
    var symbol = "exclamationmark.triangle"

    var body: some View {
        Label {
            Text(text).foregroundStyle(Color.primary)
        } icon: {
            WarningSymbol(name: symbol)
        }
    }
}

/// The amber sign of a warning, readable in every appearance.
struct WarningSymbol: View {
    let name: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Image(systemName: name)
            .foregroundStyle(CardSafetyTint.amber.color(scheme: scheme, increasedContrast: contrast == .increased))
    }
}

/// Active work uses cool tones. Green remains reserved for verified results.
enum WorkflowColor {
    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.30, green: 0.84, blue: 0.94) : Color(red: 0.0, green: 0.35, blue: 0.56)
    }
    static func panel(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.145, green: 0.154, blue: 0.168) : .white
    }
}

/// A quiet surface that remains distinct on both black and grouped backgrounds.
struct WorkflowPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    var emphasized = false
    var dashed = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let accent = WorkflowColor.accent(scheme)
        shape.fill(WorkflowColor.panel(scheme))
            .overlay(shape.fill(accent.opacity(emphasized ? 0.07 : 0)))
            .overlay(shape.strokeBorder(
                emphasized ? accent : Color.primary.opacity(contrast == .increased ? 0.48 : (dashed ? 0.34 : 0.12)),
                style: StrokeStyle(lineWidth: emphasized ? 1.5 : 1, dash: dashed && !emphasized ? [5, 4] : [])))
            .accessibilityHidden(true)
    }
}

struct MediaGlyph: View {
    let symbol: String
    var size: CGFloat = 32
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let ink = WorkflowColor.accent(scheme)
        Image(systemName: symbol)
            .font(.system(size: size * 0.52, weight: .medium))
            .foregroundStyle(ink)
            .frame(width: size, height: size)
            .background(ink.opacity(0.11), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

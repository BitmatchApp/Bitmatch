import SwiftUI

/// A running row is its own progress bar (visual polish spec §6). This is
/// a leaf view that takes only its own fraction: the queue section observes
/// live progress at the top, so the fill must not make every row redraw on
/// every tick. `Equatable` lets SwiftUI skip rows whose fraction has not
/// changed.
///
/// Keep the precise edge on the bottom track, clear of filenames. The
/// translucent field is lighter during verification.
struct RowProgressFill: View, Equatable {
    /// 0...1; rows are created at zero before the first tick lands.
    let fraction: Double
    let isVerifying: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fraction == rhs.fraction
            && lhs.isVerifying == rhs.isVerifying
    }

    private var clamped: Double { min(max(fraction, 0), 1) }

    /// Mac uses a 22 % fill; iOS in light mode uses 12 % with a border,
    /// because the lighter surface washes the fill out.
    private var fillOpacity: Double {
        #if os(macOS)
        return 0.22
        #else
        return colorScheme == .light ? 0.12 : 0.22
        #endif
    }

    /// BitMatch's own blue. The Mac's accent colour can be green, and green
    /// means safe to erase.
    nonisolated static func ink(_ scheme: ColorScheme) -> Color { WorkflowColor.accent(scheme) }

    private var fillColor: Color {
        return Self.ink(colorScheme).opacity(isVerifying ? fillOpacity * 0.55 : fillOpacity)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(fillColor)
                    .frame(width: geometry.size.width * clamped)
                #if !os(macOS)
                if colorScheme == .light {
                    Rectangle()
                        .strokeBorder(Self.ink(colorScheme).opacity(0.35), lineWidth: 1)
                }
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) {
                GeometryReader { track in
                    Rectangle()
                        .fill(Self.ink(colorScheme).opacity(isVerifying ? 0.45 : 0.8))
                        .frame(width: track.size.width * clamped, height: 2)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .frame(height: 2)
            }
        }
        .animation(Motion.data(reduceMotion: reduceMotion), value: clamped)
        .accessibilityHidden(true)
    }
}

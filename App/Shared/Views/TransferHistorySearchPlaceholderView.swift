import SwiftUI

enum TransferHistorySearchPlaceholder: CaseIterable, Equatable, Sendable {
    case searching, failed, noMatches, emptyHistory

    var title: String {
        switch self {
        case .searching: "Searching…"
        case .failed: "Search couldn’t finish"
        case .noMatches: "No matching transfers"
        case .emptyHistory: "No finished transfers yet"
        }
    }

    var description: String? {
        switch self {
        case .searching: nil
        case .failed: "Your saved transfers are still available."
        case .noMatches: "Try another card, clip or backup name."
        case .emptyHistory: "Search past transfers by card, clip or backup. You can also open a receipt from a backup drive."
        }
    }

    var symbol: String {
        switch self {
        case .searching, .noMatches: "magnifyingglass"
        case .failed: "exclamationmark.triangle"
        case .emptyHistory: "clock.arrow.circlepath"
        }
    }
}

struct TransferHistorySearchPlaceholderView: View {
    let state: TransferHistorySearchPlaceholder
    var retry: () -> Void = {}
    var clearSearch: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        ViewThatFits(in: .vertical) {
            message.fixedSize(horizontal: false, vertical: true)
            ScrollView { message }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var message: some View {
        VStack(spacing: Spacing.row) {
            if state == .searching {
                ProgressView().accessibilityHidden(true)
            } else {
                MediaGlyph(symbol: state.symbol, size: 52)
            }
            Text(state.title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let description = state.description {
                Text(description)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state == .failed { Button("Try again", action: retry).buttonStyle(.borderedProminent) }
            if let clearSearch, state == .noMatches || state == .failed {
                Button("Clear search", action: clearSearch).buttonStyle(.bordered)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: textSize.isAccessibilitySize ? .infinity : 350)
        .padding(Spacing.container)
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .controlSize(.large)
        #endif
    }
}

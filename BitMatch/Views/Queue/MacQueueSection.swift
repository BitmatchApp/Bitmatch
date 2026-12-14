import SwiftUI

/// Mac adapter for the shared row-as-transfer queue. Eject and the composer's
/// matched-geometry transition remain explicit Mac-only capabilities.
struct MacQueueSection: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let transferTransitionContext: QueueTransferTransitionContext?

    init(
        coordinator: SharedAppCoordinator,
        transferTransitionContext: QueueTransferTransitionContext? = nil
    ) {
        self.coordinator = coordinator
        self.transferTransitionContext = transferTransitionContext
    }

    var body: some View {
        TransferQueueSection(
            coordinator: coordinator,
            hasPinnedTransferControls: transferTransitionContext != nil,
            ejectSource: { id in await coordinator.ejectQueueSource(id) },
            transferTransitionContext: transferTransitionContext
        )
    }
}

extension QueueSessionRow {
    var pinnedStatus: String {
        switch action {
        case .ejecting: "Ejecting…"
        case .ejected: "Ejected"
        case .removed: "Removed"
        default: queueLabel
        }
    }
}

/// Frozen values from the accepted transfer. The actual setup fields stay
/// where they are and can immediately accept another card.
struct MacQueueFlight: Equatable {
    let rowID: UUID
    let name: String
    let targets: String
    let mode: String
    var frame: CGRect
    var returnsToComposer: Bool
}

struct MacQueueFlightCard: View {
    let flight: MacQueueFlight
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let accent = WorkflowColor.accent(scheme)
        HStack(spacing: 10) {
            Image(systemName: "sdcard.fill")
                .foregroundStyle(accent)
                .frame(width: 30, height: 30)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            Text(flight.name).font(.headline).layoutPriority(1)
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            Text(flight.targets).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(flight.mode).font(.callout.weight(.medium)).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 14)
        .frame(width: flight.frame.width, height: flight.frame.height)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(accent.opacity(0.08))
                        .strokeBorder(accent.opacity(0.55))
                }
        }
        .offset(x: flight.frame.minX, y: flight.frame.minY)
    }
}

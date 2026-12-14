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

/// A projection of one session, separate from journal and execution order.
/// Keep the active row and the next waiting card near the setup area, and
/// leave a real landing place for the last card even in a long queue.
struct MacQueueDisplay {
    let visible: [QueueSessionRow]
    let waiting: [QueueSessionRow]
    let middleCount: Int
    let olderCount: Int

    init(rows: [QueueSessionRow], pausedID: UUID?, expanded: Bool = false,
         showsOlder: Bool = false, keepVisible: Set<UUID> = []) {
        var active: [QueueSessionRow] = []
        var pending: [QueueSessionRow] = []
        var review: [QueueSessionRow] = []
        var receipts: [QueueSessionRow] = []
        for row in rows {
            if row.isRunning || row.id == pausedID {
                active.append(row)
            } else if row.isEditable {
                pending.append(row)
            } else if row.action == .review {
                review.append(row)
            } else {
                receipts.append(row)
            }
        }
        // Legacy receipts without dates retain reverse session order.
        let recent = receipts.reversed().sorted { ($0.endedAt ?? .distantPast) > ($1.endedAt ?? .distantPast) }
        let earlier = recent.dropFirst().filter { !keepVisible.contains($0.id) && $0.action != .ejecting }
        olderCount = earlier.count
        waiting = pending
        // A newly appended card can turn the focused tail into a middle row.
        // Never remove the user's editing or keyboard target from the layout.
        let protectedMiddle = pending.dropFirst().dropLast().contains { keepVisible.contains($0.id) }
        middleCount = pending.count > 3 && !protectedMiddle ? pending.count - 2 : 0
        var result = active
        if !expanded, middleCount > 0 {
            result.append(pending[0])
            result.append(pending[pending.count - 1])
        } else {
            result += pending
        }
        result += review.reversed()
        if showsOlder || olderCount == 0 {
            result += recent
        } else {
            result += recent.prefix(1)
            result += recent.dropFirst().filter { keepVisible.contains($0.id) || $0.action == .ejecting }
        }
        visible = result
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

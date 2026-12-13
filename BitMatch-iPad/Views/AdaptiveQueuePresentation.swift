import SwiftUI

@MainActor
final class CompactQueuePresentationState: ObservableObject {
    @Published var showingQueue = false
    @Published private(set) var flashedSafeRecordID: UUID?
    @Published private(set) var acknowledgedAttention: Set<QueueAttentionToken> = []
    @Published private(set) var successFeedbackCount = 0
    private var flashTask: Task<Void, Never>?
    private var announcedSafeIDs: Set<UUID> = []

    func openQueue(rows: [QueueSessionRow]) {
        acknowledgedAttention.formUnion(QueueAccessoryPresentation.attentionTokens(in: rows))
        showingQueue = true
    }

    func update(previousRows: [QueueSessionRow], currentRows: [QueueSessionRow]) {
        acknowledgedAttention = QueueAccessoryPresentation.reconciledAcknowledgements(
            acknowledgedAttention,
            with: currentRows
        )
        showSafeFlash(previousRows: previousRows, currentRows: currentRows)
    }

    private func showSafeFlash(previousRows: [QueueSessionRow], currentRows: [QueueSessionRow]) {
        // Refreshing an existing verification can hide the claim and bring
        // it back. That is not another completed transfer.
        announcedSafeIDs.formUnion(previousRows.filter { $0.safetyState == .safeToErase }.map(\.id))
        announcedSafeIDs.formIntersection(currentRows.map(\.id))
        if let id = flashedSafeRecordID, !currentRows.contains(where: { $0.id == id && $0.safetyState == .safeToErase }) {
            flashTask?.cancel()
            flashedSafeRecordID = nil
        }
        guard let newlySafe = currentRows.first(where: { $0.safetyState == .safeToErase && !announcedSafeIDs.contains($0.id) }) else { return }
        announcedSafeIDs.insert(newlySafe.id)
        beginSafeFlash(for: newlySafe)
    }

    private func beginSafeFlash(for row: QueueSessionRow) {
        guard flashedSafeRecordID != row.id else { return }
        flashedSafeRecordID = row.id
        successFeedbackCount += 1
        AccessibilityNotification.Announcement(row.cardName + " is safe to erase").post()
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            if self.flashedSafeRecordID == row.id {
                self.flashedSafeRecordID = nil
            }
        }
    }
}

/// The height of the compact shell's pinned bottom bar. A `safeAreaInset`
/// applied around a `NavigationStack` does not reach the scroll view inside
/// it, so the content pads itself by this much (see `PhoneContentView`).
private struct CompactBottomBarHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}
extension EnvironmentValues {
    var compactBottomBarHeight: CGFloat {
        get { self[CompactBottomBarHeightKey.self] }
        set { self[CompactBottomBarHeightKey.self] = newValue }
    }
}

struct CompactQueuePresentation<Content: View>: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject var state: CompactQueuePresentationState
    @ObservedObject private var progress: LiveProgressFeed
    @ObservedObject private var background: IOSBackgroundTaskService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bottomBarHeight: CGFloat = 0
    private let content: Content
    private let showsTransferActions: Bool

    init(
        coordinator: SharedAppCoordinator,
        state: CompactQueuePresentationState,
        showsTransferActions: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.coordinator = coordinator
        self.state = state
        self.showsTransferActions = showsTransferActions
        _progress = ObservedObject(wrappedValue: coordinator.liveProgress)
        _background = ObservedObject(wrappedValue: IOSBackgroundTaskService.shared)
        self.content = content()
    }

    var body: some View {
        content
            .environment(\.compactBottomBarHeight, bottomBarHeight)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if accessory.isVisible {
                        QueueAccessoryButton(
                            presentation: accessory,
                            reduceMotion: reduceMotion,
                            successEffectValue: state.successFeedbackCount,
                            action: openQueue
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.bar)
                        .transition(reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
                    }
                    if showsTransferActions && !state.showingQueue {
                        MobileTransferActionBar(coordinator: coordinator,
                            showsRunningContext: !accessory.isVisible)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    bottomBarHeight = newHeight
                }
            }
            .animation(
                reduceMotion ? .easeInOut(duration: 0.15) : .snappy(duration: 0.28),
                value: accessory.isVisible
            )
            .sensoryFeedback(.success, trigger: state.successFeedbackCount)
            .onChange(of: coordinator.editingSetupTransferID) { _, id in
                if id != nil { state.showingQueue = false }
            }
            .onChange(of: coordinator.queuePresentation.rows) { oldRows, newRows in
                state.update(previousRows: oldRows, currentRows: newRows)
            }
    }

    private var accessory: QueueAccessoryPresentation {
        let live = TransferProgressPresentation.make(coordinator: coordinator)
        let keepOpen = live.deviceNotes.first {
            $0.text == TransferProgressPresentation.iOSBackgroundLimit
        }?.text
        return QueueAccessoryPresentation.make(
            queue: coordinator.queuePresentation,
            timeRemaining: live.timeRemaining,
            isPaused: live.phase == .paused,
            waitingForProgress: live.waitingForProgress,
            backgroundMessage: keepOpen,
            flashedSafeRecordID: state.flashedSafeRecordID,
            acknowledgedAttention: state.acknowledgedAttention,
            isQueueRunning: coordinator.queueIsRunning
        )
    }

    private func openQueue() {
        state.openQueue(rows: coordinator.queuePresentation.rows)
    }
}

private struct QueueAccessoryButton: View {
    let presentation: QueueAccessoryPresentation
    let reduceMotion: Bool
    let successEffectValue: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                statusIcon
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail = presentation.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let message = presentation.backgroundMessage {
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // The row is the progress bar: it fills from the leading edge
                // as the queue's bytes are copied and checked.
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        tint.opacity(0.1)
                        if let fraction = presentation.progressFraction {
                            tint.opacity(0.22)
                                .frame(width: proxy.size.width * min(1, max(0, fraction)))
                                .animation(reduceMotion ? nil : .linear(duration: 0.3), value: fraction)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(tint.opacity(0.24), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityHint("Shows the queue")
    }

    @ViewBuilder
    private var statusIcon: some View {
        if reduceMotion {
            Image(systemName: presentation.symbol)
        } else {
            Image(systemName: presentation.symbol)
                .symbolEffect(.bounce, value: successEffectValue)
        }
    }

    private var tint: Color {
        switch presentation.tone {
        case .safeToErase: .green
        case .warning, .paused: .orange
        case .failure: .red
        case .neutral: .secondary
        case .progress: .accentColor
        }
    }
}

struct RegularQueuePresentation<Content: View>: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @Binding var isInspectorPresented: Bool
    private let content: Content
    private let showsTransferActions: Bool
    private let initiallyExpandedQueueRows: Set<UUID>

    init(
        coordinator: SharedAppCoordinator,
        isInspectorPresented: Binding<Bool>,
        showsTransferActions: Bool = false,
        initiallyExpandedQueueRows: Set<UUID> = [],
        @ViewBuilder content: () -> Content
    ) {
        self.coordinator = coordinator
        self.showsTransferActions = showsTransferActions
        self.initiallyExpandedQueueRows = initiallyExpandedQueueRows
        _isInspectorPresented = isInspectorPresented
        self.content = content()
    }

    var body: some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsTransferActions {
                    MobileTransferActionBar(coordinator: coordinator)
                }
            }
            .inspector(isPresented: $isInspectorPresented) {
                ScrollView {
                    TransferQueueSection(coordinator: coordinator, offersAddCard: true,
                        hasPinnedTransferControls: showsTransferActions,
                        initiallyExpandedIDs: initiallyExpandedQueueRows)
                        .padding()
                }
                .inspectorColumnWidth(
                    min: AdaptiveQueueLayoutPolicy.minimumInspectorWidth,
                    ideal: AdaptiveQueueLayoutPolicy.inspectorWidth,
                    max: AdaptiveQueueLayoutPolicy.maximumInspectorWidth
                )
            }
            .onChange(of: coordinator.queuePresentation.rows.map(\.id)) { oldIDs, newIDs in
                if oldIDs.isEmpty && !newIDs.isEmpty { isInspectorPresented = true }
                if newIDs.isEmpty { isInspectorPresented = false }
            }
    }
}

struct QueueInspectorToolbarButton: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject private var progress: LiveProgressFeed
    let isInspectorPresented: Bool
    let action: () -> Void

    init(
        coordinator: SharedAppCoordinator,
        isInspectorPresented: Bool,
        action: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        _progress = ObservedObject(wrappedValue: coordinator.liveProgress)
        self.isInspectorPresented = isInspectorPresented
        self.action = action
    }

    var body: some View {
        if status.isVisible {
            Button(action: action) {
                if isInspectorPresented {
                    Image(systemName: "sidebar.right")
                } else {
                    Label(compactTitle, systemImage: status.symbol)
                        .foregroundStyle(tint)
                }
            }
            .frame(minHeight: 44)
            .accessibilityLabel(isInspectorPresented ? "Hide queue" : status.accessibilityLabel)
            .accessibilityHint(isInspectorPresented ? "Hides the queue" : "Shows the queue")
        }
    }

    private var status: QueueAccessoryPresentation {
        let live = TransferProgressPresentation.make(coordinator: coordinator)
        return QueueAccessoryPresentation.make(
            queue: coordinator.queuePresentation,
            timeRemaining: live.timeRemaining,
            isPaused: live.phase == .paused,
            waitingForProgress: live.waitingForProgress,
            isQueueRunning: coordinator.queueIsRunning
        )
    }

    private var compactTitle: String {
        if status.tone == .paused { return "Paused" }
        if status.tone == .warning || status.tone == .failure { return "Needs attention" }
        if let fraction = status.progressFraction, fraction < 1 {
            return "\(Int((fraction * 100).rounded(.down)))%"
        }
        return "Queue"
    }

    private var tint: Color {
        switch status.tone {
        case .safeToErase: .green
        case .warning, .paused: .orange
        case .failure: .red
        case .neutral, .progress: .primary
        }
    }
}

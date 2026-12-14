import SwiftUI

/// Pass stable references through the setup tree. Updating the transfer
/// percentage should not invalidate the pickers via a new closure.
struct MobileQueueAdmission: Equatable {
    let state: CompactQueuePresentationState
    let coordinator: SharedAppCoordinator

    @MainActor func callAsFunction(_ id: UUID) {
        state.didAdmit(id, rows: coordinator.queuePresentation.rows)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state === rhs.state && lhs.coordinator === rhs.coordinator
    }
}

extension EnvironmentValues {
    @Entry var mobileQueueAdmission: MobileQueueAdmission? = nil
}

@MainActor
final class CompactQueuePresentationState: ObservableObject {
    @Published var showingQueue = false
    @Published private(set) var flashedSafeRecordID: UUID?
    @Published private(set) var addedCardID: UUID?
    private var admissionTask: Task<Void, Never>?

    /// Only the local commit callback triggers this cue. Restoration, progress
    /// refreshes and changes to the order never impersonate a new admission.
    func didAdmit(_ id: UUID, rows: [QueueSessionRow]) {
        guard let row = rows.first(where: { $0.id == id && $0.isEditable }) else { return }
        admissionTask?.cancel()
        addedCardID = id
        AccessibilityNotification.Announcement("\(row.cardName) queued").post()
        admissionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self?.addedCardID == id else { return }
            self?.addedCardID = nil
        }
    }
    @Published private(set) var acknowledgedAttention: Set<QueueAttentionToken> = []
    @Published private(set) var successFeedbackCount = 0
    private var flashTask: Task<Void, Never>?
    private var announcedSafeIDs: Set<UUID> = []

    func openQueue(rows: [QueueSessionRow]) {
        acknowledgedAttention.formUnion(QueueAccessoryPresentation.attentionTokens(in: rows))
        showingQueue = true
    }

    func update(previousRows: [QueueSessionRow], currentRows: [QueueSessionRow]) {
        if let id = addedCardID, !currentRows.contains(where: { $0.id == id && $0.isEditable }) {
            admissionTask?.cancel()
            addedCardID = nil
        }
        if currentRows.isEmpty { showingQueue = false }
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
        if let id = flashedSafeRecordID, !currentRows.contains(where: { $0.id == id && QueueAccessoryPresentation.canAnnounceSafe($0, among: currentRows) }) {
            flashTask?.cancel()
            flashedSafeRecordID = nil
        }
        let newlySafe = currentRows.filter { $0.safetyState == .safeToErase && !announcedSafeIDs.contains($0.id) }
        announcedSafeIDs.formUnion(newlySafe.map(\.id))
        // A spoken name alone cannot distinguish two cards named UNTITLED.
        // Suppress ambiguous announcements, even after the other card leaves.
        guard let row = newlySafe.first(where: { candidate in
            QueueAccessoryPresentation.canAnnounceSafe(candidate, among: currentRows)
        }) else { return }
        beginSafeFlash(for: row)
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

struct MobileQueuePresentation<Content: View>: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject var state: CompactQueuePresentationState
    @ObservedObject private var progress: LiveProgressFeed
    @ObservedObject private var background: IOSBackgroundTaskService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bottomBarHeight: CGFloat = 0
    private let content: Content
    private let showsTransferActions: Bool
    private let inspector: Binding<Bool>?

    init(
        coordinator: SharedAppCoordinator,
        state: CompactQueuePresentationState,
        inspector: Binding<Bool>? = nil,
        showsTransferActions: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.coordinator = coordinator
        self.state = state
        self.inspector = inspector
        self.showsTransferActions = showsTransferActions
        _progress = ObservedObject(wrappedValue: coordinator.liveProgress)
        _background = ObservedObject(wrappedValue: IOSBackgroundTaskService.shared)
        self.content = content()
    }

    var body: some View {
        let status = accessory
        let showsStatus = status.isVisible && inspector?.wrappedValue != true
        return content
            .environment(\.compactBottomBarHeight, bottomBarHeight)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if showsStatus {
                        QueueAccessoryButton(
                            presentation: status,
                            reduceMotion: reduceMotion,
                            successEffectValue: state.successFeedbackCount,
                            action: openQueue
                        )
                        .frame(maxWidth: 640)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.bar)
                        .transition(reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
                    }
                    if showsTransferActions && !state.showingQueue {
                        MobileTransferActionBar(coordinator: coordinator,
                            showsRunningContext: !showsStatus || status.attentionRecordID != nil)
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
                value: showsStatus
            )
            .sensoryFeedback(.success, trigger: state.successFeedbackCount)
            .onChange(of: coordinator.editingSetupTransferID) { _, id in
                if id != nil { state.showingQueue = false }
            }
            .environment(\.mobileQueueAdmission, MobileQueueAdmission(state: state, coordinator: coordinator))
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
            addedCardID: state.addedCardID,
            liveTitle: live.title,
            acknowledgedAttention: state.acknowledgedAttention,
            isQueueRunning: coordinator.queueIsRunning
        )
    }

    private func openQueue() {
        if let inspector {
            inspector.wrappedValue = true
        } else {
            state.openQueue(rows: coordinator.queuePresentation.rows)
        }
    }
}

private struct QueueAccessoryButton: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let presentation: QueueAccessoryPresentation
    let reduceMotion: Bool
    let successEffectValue: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    if !typeSize.isAccessibilitySize {
                        statusIcon
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(tint)
                            .frame(width: 28)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(presentation.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            .truncationMode(.middle)
                        if !typeSize.isAccessibilitySize {
                            detailLine
                        }
                    }
                    Spacer(minLength: 0)
                    if !typeSize.isAccessibilitySize, let percent = presentation.activePercent {
                        Text(percent)
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(tint)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                if typeSize.isAccessibilitySize {
                    detailLine
                }
                if let message = presentation.backgroundMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, typeSize.isAccessibilitySize ? 0 : 38)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // Only the named card drives this fill. Appending another
                // card must never move the current card's progress backwards.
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
        .animation(reduceMotion ? nil : Motion.quick, value: presentation.addedCardName)
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityHint("Shows the queue")
    }

    // Keep the live detail in layout so the acknowledgement cannot move
    // Pause and Cancel. At large sizes the percentage shares this full line.
    @ViewBuilder
    private var detailLine: some View {
        if let detail = presentation.detail {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if typeSize.isAccessibilitySize, let percent = presentation.activePercent {
                    Text(percent)
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(tint)
                        .fixedSize()
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(presentation.addedCardName == nil ? 1 : 0)
                    .overlay(alignment: .leading) {
                        if let added = presentation.addedCardName {
                            Label("\(added) queued", systemImage: "tray.and.arrow.down.fill")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .id(added)
                                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .clipped()
            }
        }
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
    @ObservedObject var state: CompactQueuePresentationState
    @Binding var isInspectorPresented: Bool
    let showsTransferActions: Bool
    let initiallyExpandedQueueRows: Set<UUID>
    @ViewBuilder let content: () -> Content

    var body: some View {
        MobileQueuePresentation(coordinator: coordinator, state: state, inspector: $isInspectorPresented,
            showsTransferActions: showsTransferActions, content: content)
            .inspector(isPresented: $isInspectorPresented) {
                Group {
                    if coordinator.queuePresentation.rows.isEmpty {
                        ContentUnavailableView("No transfers", systemImage: "tray",
                            description: Text("Add a card to see it here."))
                    } else {
                        ScrollView {
                            TransferQueueSection(coordinator: coordinator, offersAddCard: true,
                                hasPinnedTransferControls: showsTransferActions,
                                initiallyExpandedIDs: initiallyExpandedQueueRows)
                                .padding()
                        }
                    }
                }
                .inspectorColumnWidth(
                    min: AdaptiveQueueLayoutPolicy.minimumInspectorWidth,
                    ideal: AdaptiveQueueLayoutPolicy.inspectorWidth,
                    max: AdaptiveQueueLayoutPolicy.maximumInspectorWidth
                )
            }
    }
}

struct QueueInspectorToolbarButton: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let isInspectorPresented: Bool
    let action: () -> Void

    var body: some View {
        // Live card status lives with Pause and Cancel. This is a stable
        // navigation target, including when an open queue becomes empty.
        if isInspectorPresented || !coordinator.queuePresentation.rows.isEmpty {
            Button(action: action) {
                if isInspectorPresented {
                    Image(systemName: "sidebar.right")
                } else {
                    Label("Transfers", systemImage: "tray.full")
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel(isInspectorPresented ? "Hide transfers" : "Show transfers")
        }
    }
}

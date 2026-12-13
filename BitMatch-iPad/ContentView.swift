// ContentView.swift - Modular iPad interface using component architecture
import SwiftUI
import UIKit

// MARK: - Color Extension for Hex Support
extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (1, 1, 1, 0)
        }
        
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

/// Remote is a mobile destination. Keep the local mode and all of its
/// selections intact, and never restore over a queue needing review.
struct RemoteLaunchPolicy {
    var wasUsingRemote: Bool
    var hasLocalWork: Bool
    var hasPair: () throws -> Bool

    func shouldOpen() -> Bool {
        guard wasUsingRemote, !hasLocalWork else { return false }
        return (try? hasPair()) == true
    }
}

// MARK: - Main ContentView using Modular Architecture
struct ContentView: View {
    @StateObject private var coordinator: SharedAppCoordinator
    @StateObject private var compactQueueState: CompactQueuePresentationState
    // One session per window, even when an iPad resizes across the
    // compact breakpoint with an unacknowledged Start on the Mac.
    @StateObject private var remoteSession = MobileRemoteSession()
    @State private var showingRemote = false
    @AppStorage("BitMatch.lastUsedRemote") private var lastUsedRemote = false
    @State private var checkedLaunch = false
    private let restoresRemote: Bool
    @State private var showingQueueInspector = false
    @State private var showingTransfers = false
    @State private var queueDetent: PresentationDetent = .medium
    private let initiallyExpandedQueueRows: Set<UUID>
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    init(coordinator: SharedAppCoordinator? = nil,
         initiallyShowingTransfers: Bool = false,
         initiallyShowingQueue: Bool = false,
         initiallyShowingInspector: Bool = false,
         initiallyExpandedQueueRows: Set<UUID> = []) {
        restoresRemote = coordinator == nil && !initiallyShowingTransfers
            && !initiallyShowingQueue && !initiallyShowingInspector
        _coordinator = StateObject(wrappedValue: coordinator ?? SharedAppCoordinator())
        let queueState = CompactQueuePresentationState()
        queueState.showingQueue = initiallyShowingQueue
        _compactQueueState = StateObject(wrappedValue: queueState)
        _showingTransfers = State(initialValue: initiallyShowingTransfers)
        _showingQueueInspector = State(initialValue: initiallyShowingInspector)
        self.initiallyExpandedQueueRows = initiallyExpandedQueueRows
        // Capture/navigation seeds can show an already-expanded queue row.
        // Plain launches retain the existing medium sheet and collapsed rows.
        _queueDetent = State(initialValue: initiallyExpandedQueueRows.isEmpty ? .medium : .large)
    }
    
    var body: some View {
        GeometryReader { proxy in
            let usesInspector = AdaptiveQueueLayoutPolicy.usesInspector(
                availableWidth: proxy.size.width,
                isPad: UIDevice.current.userInterfaceIdiom == .pad,
                isRegularWidth: horizontalSizeClass == .regular
            )
            let inspectorWidth = AdaptiveQueueLayoutPolicy.maximumInspectorWidth
            let setupWidth = proxy.size.width
                - (usesInspector && showingQueueInspector ? inspectorWidth : 0)
            let navigation = AdaptiveNavigationPolicy.presentation(for: setupWidth)
            // History owns the backup check. Moving between compact and
            // regular widths must not destroy its sheet or cancel that job.
            if showingTransfers {
                NavigationStack {
                    TransferLibraryView(coordinator: coordinator, journal: coordinator.transferJournal,
                                        onBack: { showingTransfers = false })
                }
            } else if !usesInspector {
                CompactQueuePresentation(coordinator: coordinator, state: compactQueueState,
                    showsTransferActions: !showingTransfers && coordinator.currentMode == .copyAndVerify) {
                    PhoneContentView(coordinator: coordinator, showingTransfers: $showingTransfers, openRemote: openRemote)
                }
                // Screenshot helper: -BitMatchDemoOpenQueue opens the queue
                // sheet automatically after seeding. The flag is DEBUG-only
                // in practice (always false in Release), so this stays inert
                // in plain and Release launches.
                .onChange(of: coordinator.demoQueueAutoOpen) { _, autoOpen in
                    guard autoOpen else { return }
                    compactQueueState.openQueue(rows: coordinator.queuePresentation.rows)
                }
            } else {
                RegularQueuePresentation(
                    coordinator: coordinator,
                    isInspectorPresented: $showingQueueInspector,
                    showsTransferActions: !showingTransfers && !compactQueueState.showingQueue
                        && coordinator.currentMode == .copyAndVerify,
                    initiallyExpandedQueueRows: initiallyExpandedQueueRows
                ) {
                    ModularContentView(
                        coordinator: coordinator,
                        navigationPresentation: navigation,
                        showingQueueInspector: $showingQueueInspector,
                        showingTransfers: $showingTransfers,
                        openRemote: openRemote
                    )
                }
                // Screenshot helper: -BitMatchDemoOpenQueue shows the
                // inspector automatically after seeding (the empty-to-nonempty
                // transition below usually beats it there; this is the
                // explicit trigger).
                .onChange(of: coordinator.demoQueueAutoOpen) { _, autoOpen in
                    if autoOpen { showingQueueInspector = true }
                }
            }
        }
        .fullScreenCover(isPresented: $showingRemote) {
            MobileRemoteView(session: remoteSession)
        }
        .onChange(of: remoteSession.saved) { _, pair in
            lastUsedRemote = showingRemote && pair != nil
        }
        .onChange(of: showingRemote) { _, visible in
            lastUsedRemote = visible && remoteSession.saved != nil
        }
        .onChange(of: coordinator.isModeSwitchLocked) { _, locked in
            if locked { showingRemote = false }
        }
        .sheet(isPresented: $compactQueueState.showingQueue) {
            NavigationStack {
                ScrollView {
                    TransferQueueSection(
                        coordinator: coordinator,
                        offersAddCard: true,
                        showsHeaderTitle: false,
                        hasPinnedTransferControls: coordinator.currentMode == .copyAndVerify,
                        initiallyExpandedIDs: initiallyExpandedQueueRows
                    )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    MobileTransferActionBar(coordinator: coordinator, showsSetupAction: false)
                }
                .navigationTitle("Transfers")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large], selection: $queueDetent)
            .presentationBackground(Color(uiColor: .systemBackground))
            .presentationDragIndicator(.visible)
        }
        .onChange(of: coordinator.queuePresentation.rows) { oldRows, newRows in
            compactQueueState.update(previousRows: oldRows, currentRows: newRows)
            if oldRows.isEmpty && !newRows.isEmpty { showingQueueInspector = true }
            if newRows.isEmpty { showingQueueInspector = false }
        }
        .onAppear {
#if DEBUG
            // Screenshot scenario: -BitMatchDemoQueue seeds the real queue.
            // Compiled out of Release; plain launches are unaffected.
            DemoQueueSeeder.seedIfRequested(coordinator: coordinator)
#endif
            guard restoresRemote, !checkedLaunch else { return }
            checkedLaunch = true
            let launch = RemoteLaunchPolicy(
                wasUsingRemote: lastUsedRemote,
                hasLocalWork: coordinator.isModeSwitchLocked || coordinator.hasUnresolvedQueueRecords
                    || coordinator.transferJournal.persistenceError != nil
                    || (!coordinator.queueSessionEnded && !coordinator.queuePresentation.rows.isEmpty)
                    || coordinator.demoQueueAutoOpen,
                hasPair: { try !RemotePairStore.load().isEmpty }
            )
            if launch.shouldOpen() { openRemote() }
        }
    }

    private func openRemote() {
        guard !coordinator.isModeSwitchLocked, !compactQueueState.showingQueue else { return }
        showingRemote = true
    }
}

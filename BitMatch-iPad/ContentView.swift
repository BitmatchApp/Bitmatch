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
    @StateObject private var queueState: MobileQueueState
    // One session per window, even when an iPad resizes across the
    // compact breakpoint with an unacknowledged Start on the Mac.
    @StateObject private var remoteSession = MobileRemoteSession()
    @State private var showingRemote = false
    @AppStorage("BitMatch.lastUsedRemote") private var lastUsedRemote = false
    @State private var checkedLaunch = false
    private let restoresRemote: Bool
    @State private var showingTasks = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingTransfers = false
    private let initiallyExpandedQueueRows: Set<UUID>
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    init(coordinator: SharedAppCoordinator? = nil,
         initiallyShowingTasks: Bool = false,
         initiallyShowingTransfers: Bool = false,
         initiallyShowingQueue: Bool = false,
         initiallyExpandedQueueRows: Set<UUID> = []) {
        restoresRemote = coordinator == nil && !initiallyShowingTransfers
            && !initiallyShowingQueue
        _coordinator = StateObject(wrappedValue: coordinator ?? SharedAppCoordinator())
        let queue = MobileQueueState()
        if initiallyShowingQueue, let coordinator {
            queue.openQueue(rows: coordinator.queuePresentation.rows, expanded: !initiallyExpandedQueueRows.isEmpty)
        }
        _showingTasks = State(initialValue: initiallyShowingTasks && coordinator != nil)
        _queueState = StateObject(wrappedValue: queue)
        _showingTransfers = State(initialValue: initiallyShowingTransfers)
        self.initiallyExpandedQueueRows = initiallyExpandedQueueRows
    }
    
    var body: some View {
        GeometryReader { proxy in
            // History owns the backup check. Moving between compact and
            // regular widths must not destroy its sheet or cancel that job.
            if showingTransfers {
                NavigationStack {
                    TransferLibraryView(coordinator: coordinator, journal: coordinator.transferJournal,
                                        onBack: { showingTransfers = false })
                }
            } else {
                let isPhone = UIDevice.current.userInterfaceIdiom == .phone
                let drawerVisible = isPhone && showingTasks && !coordinator.isModeSwitchLocked
                MobileQueuePresentation(coordinator: coordinator, state: queueState,
                    showsTransferActions: coordinator.currentMode == .copyAndVerify) {
                    if MobileNavigationLayout.usesTabletHeader(width: proxy.size.width,
                        isPad: UIDevice.current.userInterfaceIdiom == .pad,
                        regularWidth: horizontalSizeClass == .regular) {
                        ModularContentView(coordinator: coordinator,
                            showingTransfers: $showingTransfers, openRemote: openRemote)
                    } else {
                        PhoneContentView(coordinator: coordinator, showingTransfers: $showingTransfers,
                            openRemote: openRemote, openTasks: isPhone ? { showingTasks = true } : nil)
                    }
                }
                // Keep shortcuts such as Command-Y from opening History behind the drawer.
                .disabled(drawerVisible)
                .allowsHitTesting(!drawerVisible)
                .accessibilityHidden(drawerVisible)
                .overlay {
                    ZStack(alignment: .leading) {
                        if drawerVisible {
                            Color.black.opacity(0.35)
                                .ignoresSafeArea()
                                .onTapGesture { showingTasks = false }
                                .accessibilityHidden(true)
                                .transition(.opacity)
                            PhoneTaskDrawer(coordinator: coordinator, openRemote: openRemote,
                                            close: { showingTasks = false })
                                .frame(width: max(0, min(340, proxy.size.width - 64)))
                                .transition(reduceMotion ? .opacity : .move(edge: .leading))
                        }
                    }
                    .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: drawerVisible)
                }
                .onChange(of: coordinator.demoQueueAutoOpen) { _, autoOpen in
                    if autoOpen { queueState.openQueue(rows: coordinator.queuePresentation.rows) }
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
            if locked {
                showingTasks = false
                showingRemote = false
            }
        }
        .sheet(isPresented: $queueState.showingQueue) {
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
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { queueState.showingQueue = false }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("queue.done")
                    }
                }
            }
            .presentationDetents([.medium, .large], selection: $queueState.detent)
            .presentationBackground(Color(uiColor: .systemBackground))
            .presentationDragIndicator(.visible)
        }
        .onChange(of: coordinator.queuePresentation.rows) { oldRows, newRows in
            queueState.update(previousRows: oldRows, currentRows: newRows)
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
        guard !coordinator.isModeSwitchLocked, !queueState.showingQueue else { return }
        showingRemote = true
    }
}

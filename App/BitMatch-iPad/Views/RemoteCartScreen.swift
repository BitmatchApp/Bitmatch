import SwiftUI

/// Uses the existing full-screen Remote navigation stack. No second pairing,
/// session or control path, and no changes to what the paired device may do.
struct RemoteCartScreen: View {
    @ObservedObject var remote: RemoteCoordinatorView
    @Environment(\.scenePhase) private var phase
    @State private var displayOwner = UUID()
    @AppStorage("PreventAutoLockDuringTransfer") private var keepAwake = true

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            RemoteCartPanel(display: phase == .active ? remote.cartDisplay(at: Date()) : nil)
        }
        .navigationTitle("Cart display")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { updateTimer(active: phase == .active) }
        .onChange(of: phase) { _, new in updateTimer(active: new == .active) }
        .onChange(of: keepAwake) { _, _ in updateTimer(active: phase == .active) }
        .onDisappear { updateTimer(active: false) }
    }

    private func updateTimer(active: Bool) {
        DisplayWakeRequests.shared.set(active && keepAwake, for: displayOwner)
    }
}

struct RemoteCartPanel: View {
    let display: RemoteCartDisplay?
    private let maximumWidth: CGFloat = 1260
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .title2) private var minimumBackupWidth: CGFloat = 400
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 680 && !typeSize.isAccessibilitySize
            let inset = wide ? Spacing.large : Spacing.container
            // Align the Mac, transfer and backups on one pair of edges.
            // Keep the compact layout and the readable width at large type.
            let sideInset = wide && sizeClass == .regular
                ? max(inset, (geo.size.width * 0.05).rounded()) : inset
            ScrollView {
                if let display {
                    VStack(alignment: .leading, spacing: wide ? 26 : 18) {
                        statusBar(display)
                        VStack(alignment: .leading, spacing: wide ? 20 : 12) {
                            Text(display.source)
                                .font(wide ? .system(size: 58, weight: .bold) : .largeTitle.bold())
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                                .truncationMode(.middle)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                            transfer(display, wide: wide)
                            if let issue = display.issue {
                                Label(issue, systemImage: "exclamationmark.triangle.fill")
                                    .font(.title3.bold())
                                    .foregroundStyle(CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(wide ? 28 : Spacing.container)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WorkflowPanel())
                        if !display.backups.isEmpty {
                            backups(display, wide: wide, width: min(maximumWidth, geo.size.width - 2 * sideInset))
                        }
                    }
                    .frame(maxWidth: maximumWidth, alignment: .leading)
                    .padding(.horizontal, sideInset)
                    .padding(.vertical, inset)
                    .frame(maxWidth: .infinity)
                } else {
                    ContentUnavailableView("Waiting for the Mac", systemImage: "wifi.exclamationmark",
                        description: Text("Transfers can continue on the Mac. Check there before removing a card."))
                        .frame(minHeight: geo.size.height * 0.8)
                }
            }
        }
    }

    private func statusBar(_ display: RemoteCartDisplay) -> some View {
        let host = Label(display.host, systemImage: "desktopcomputer")
        let queue = Label(display.waiting == 0 ? "Queue empty" : "\(display.waiting) waiting in queue",
                          systemImage: "list.bullet").foregroundStyle(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack { host.fixedSize(); Spacer(minLength: Spacing.container); queue.fixedSize() }
            VStack(alignment: .leading, spacing: Spacing.small) { host; queue }
        }
        .font(.headline)
    }

    private func transfer(_ display: RemoteCartDisplay, wide: Bool) -> some View {
        let ink = display.paused || display.issue != nil
            ? CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false)
            : WorkflowColor.accent(scheme)
        let heading = Text(display.title)
            .font(wide ? .system(size: 38, weight: .medium) : .title2.weight(.medium))
        return VStack(alignment: .leading, spacing: wide ? 16 : 12) {
            if let fraction = display.fraction {
                let percent = Text("\(Int((fraction * 100).rounded(.down)))%")
                    .font(wide ? .system(size: 76, weight: .bold, design: .rounded) : .largeTitle.bold())
                    .monospacedDigit().foregroundStyle(ink)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        heading.fixedSize()
                        Spacer(minLength: 12)
                        percent.fixedSize()
                    }
                    VStack(alignment: .leading) { heading; percent }
                }
                .accessibilityElement(children: .combine)
                // One visible numeric value and one spoken value. This meter
                // never carries a verification verdict, even at 100%.
                Capsule().fill(ink.opacity(0.17))
                    .overlay(alignment: .leading) {
                        GeometryReader { bounds in
                            Capsule().fill(ink).frame(width: bounds.size.width * fraction)
                        }
                    }
                    .frame(height: wide ? 14 : 9)
                    .accessibilityHidden(true)
            } else {
                heading.fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.section) {
                    if let detail = display.detail { Text(detail).fixedSize() }
                    Spacer(minLength: 0)
                    if let time = display.timeRemaining { Text(time).fontWeight(.semibold).fixedSize() }
                }
                VStack(alignment: .leading, spacing: 6) {
                    if let detail = display.detail { Text(detail) }
                    if let time = display.timeRemaining { Text(time).fontWeight(.semibold) }
                }
            }
            .font(wide ? .title : .title3).monospacedDigit()
        }
    }

    private func backups(_ display: RemoteCartDisplay, wide: Bool, width: CGFloat) -> some View {
        let gap = wide && sizeClass == .regular ? Spacing.container : Spacing.row
        // Give each drive enough room to keep the file count with its status.
        let count = wide && display.backups.count > 1 && width >= 2 * minimumBackupWidth + gap ? 2 : 1
        return VStack(alignment: .leading, spacing: Spacing.row) {
            Text("Backups").font(.headline).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap, alignment: .leading),
                                      count: count), spacing: gap) {
                ForEach(display.backups.indices, id: \.self) { i in
                    HStack(spacing: Spacing.row) {
                        if !typeSize.isAccessibilitySize { MediaGlyph(symbol: "externaldrive", size: wide ? 40 : 32) }
                        Text(display.backups[i])
                            .font(wide ? .title2.weight(.medium) : .headline)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(wide ? Spacing.container : Spacing.row)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WorkflowPanel())
                }
            }
        }
    }
}

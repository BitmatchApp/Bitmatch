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
    @Environment(\.dynamicTypeSize) private var typeSize

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 680 && !typeSize.isAccessibilitySize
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
                            backups(display, wide: wide)
                        }
                    }
                    .frame(maxWidth: 1260, alignment: .leading)
                    .padding(wide ? Spacing.large : Spacing.container)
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

    private func backups(_ display: RemoteCartDisplay, wide: Bool) -> some View {
        let count = wide && display.backups.count > 1 ? 2 : 1
        return VStack(alignment: .leading, spacing: Spacing.row) {
            Text("Backups").font(.headline).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .leading),
                                      count: count), spacing: 12) {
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

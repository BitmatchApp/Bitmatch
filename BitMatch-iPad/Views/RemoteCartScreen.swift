import SwiftUI

/// Uses the existing full-screen Remote navigation stack. No second pairing,
/// session or control path, and no changes to what the paired device may do.
struct RemoteCartScreen: View {
    @ObservedObject var remote: RemoteCoordinatorView
    @Environment(\.scenePhase) private var phase
    @State private var originalTimer: Bool?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            RemoteCartPanel(display: phase == .active ? remote.cartDisplay(at: Date()) : nil)
        }
        .navigationTitle("Cart display")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { updateTimer(active: phase == .active) }
        .onChange(of: phase) { _, new in updateTimer(active: new == .active) }
        .onDisappear { updateTimer(active: false) }
    }

    private func updateTimer(active: Bool) {
        if active {
            guard originalTimer == nil,
                  UserDefaults.standard.object(forKey: "PreventAutoLockDuringTransfer") as? Bool ?? true else { return }
            originalTimer = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let originalTimer {
            UIApplication.shared.isIdleTimerDisabled = originalTimer
            self.originalTimer = nil
        }
    }
}

struct RemoteCartPanel: View {
    let display: RemoteCartDisplay?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 680 && !typeSize.isAccessibilitySize
            ScrollView {
                if let display {
                    VStack(alignment: .leading, spacing: wide ? 26 : 18) {
                        Label(display.host, systemImage: "desktopcomputer")
                            .font(.headline).foregroundStyle(.secondary)
                        Text(display.source)
                            .font(.system(size: wide ? 62 : 35, weight: .bold, design: .rounded))
                            .minimumScaleFactor(0.65).lineLimit(3).truncationMode(.middle)
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                heading(display, wide: wide).fixedSize(horizontal: true, vertical: false)
                                Spacer(minLength: 20)
                                percent(display, wide: wide).fixedSize(horizontal: true, vertical: false)
                            }
                            VStack(alignment: .leading) { heading(display, wide: wide); percent(display, wide: wide) }
                        }
                        if let fraction = display.fraction {
                            ProgressView(value: fraction).tint(.teal).controlSize(.large)
                                .scaleEffect(x: 1, y: wide ? 2.5 : 1.5)
                        }
                        if let issue = display.issue {
                            Label(issue, systemImage: "exclamationmark.triangle.fill")
                                .font(.title3.bold()).foregroundStyle(.orange)
                        }
                        let layout = wide ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                        layout {
                            if let detail = display.detail { Text(detail) }
                            if let time = display.timeRemaining { Text(time).fontWeight(.medium) }
                        }
                        .font(wide ? .title : .title3).monospacedDigit()
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading),
                                                 count: wide && display.backups.count > 1 ? 2 : 1), spacing: 12) {
                            ForEach(display.backups.indices, id: \.self) { i in
                                Label(display.backups[i], systemImage: "externaldrive")
                                    .font(.title3.weight(.medium)).monospacedDigit()
                                    .frame(maxWidth: .infinity, alignment: .leading).padding()
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
                            }
                        }
                        Text(display.waiting == 0 ? "Queue empty" : "\(display.waiting) waiting in queue").font(.headline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(wide ? 40 : 20)
                } else {
                    ContentUnavailableView("Waiting for the Mac", systemImage: "wifi.exclamationmark",
                        description: Text("Transfers can continue on the Mac. Check there before removing a card."))
                        .frame(minHeight: geo.size.height * 0.8)
                }
            }
        }
    }

    private func heading(_ display: RemoteCartDisplay, wide: Bool) -> some View {
        Text(display.title).font(wide ? .system(size: 44, weight: .semibold) : .title.bold())
    }

    @ViewBuilder private func percent(_ display: RemoteCartDisplay, wide: Bool) -> some View {
        if let fraction = display.fraction {
            Text("\(Int((fraction * 100).rounded(.down)))%")
                .font(wide ? .system(size: 76, weight: .bold, design: .rounded) : .largeTitle.bold())
                .monospacedDigit().foregroundStyle(.teal)
        }
    }
}

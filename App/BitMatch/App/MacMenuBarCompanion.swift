import AppKit
import BitMatchEngine
import SwiftUI

/// A read-only, small window onto the same operation shown in BitMatch.
/// Nothing here starts, pauses, or settles a transfer.
@MainActor
struct MacMenuBarCompanion: View {
    @ObservedObject private var coordinator: SharedAppCoordinator
    @ObservedObject private var stateService: OperationStateService
    @ObservedObject private var liveProgress: LiveProgressFeed
    @ObservedObject private var journal: LocalTransferJournal
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var station: MacRemoteStation
    private let appDelegate: AppDelegate

    init(coordinator: SharedAppCoordinator, station: MacRemoteStation, appDelegate: AppDelegate) {
        self.station = station
        self.coordinator = coordinator
        self.stateService = coordinator.stateService
        self.liveProgress = coordinator.liveProgress
        self.journal = coordinator.transferJournal
        self.appDelegate = appDelegate
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("BitMatch")
                .font(.headline)

            if coordinator.isOperationInProgress && coordinator.currentMode == .copyAndVerify {
                MenuBarTransferStatus(presentation: .make(coordinator: coordinator))
            } else if coordinator.queueIsRunning {
                Label("Preparing the next card", systemImage: "hourglass")
                    .foregroundStyle(.secondary)
            } else {
                Text("No transfer running")
                    .foregroundStyle(.secondary)
            }

            if station.enabled {
                let count = station.connected.count
                Label(count == 1 ? "Remote · 1 device connected" : "Remote · \(count) devices connected", systemImage: "ipad.and.iphone")
                    .font(.caption)
            }

            if let recent = MenuBarRecentTransfer.latest(in: journal.records) {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Last transfer")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(recent.cardName)
                        .lineLimit(2).truncationMode(.middle)
                        .help(recent.cardName)
                    if let notice = coordinator.paraShootNotices[recent.recordID] {
                        Text(notice).font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(recent.status)
                        .font(.caption)
                        .foregroundStyle(recent.needsAttention ? Color.orange : Color.secondary)
                }
                .accessibilityElement(children: .combine)
            }

            Divider()
            HStack {
                Button("Open BitMatch") {
                    if !appDelegate.focusExistingContentWindow() {
                        openWindow(id: "main")
                        NSApplication.shared.activate(ignoringOtherApps: true)
                    }
                }
                .keyboardShortcut(.return, modifiers: [])
                Spacer()
                SettingsLink { Image(systemName: "gearshape").accessibilityLabel("Settings") }
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }
}

/// Keep the same card in view when a pause, stall or report stage replaces
/// the normal route description. All progress still comes from the live row.
struct MenuBarTransferStatus: View {
    let presentation: TransferProgressPresentation
    @Environment(\.colorScheme) private var scheme

    private var ink: Color {
        presentation.tone == .active ? WorkflowColor.accent(scheme) : presentation.tone.color(in: scheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text(presentation.sourceName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2).truncationMode(.middle)
                    .help(presentation.sourceName)
                HStack(alignment: .firstTextBaseline) {
                    Label(presentation.waitingForProgress ? "Waiting for progress" : presentation.title,
                          systemImage: presentation.waitingForProgress ? "hourglass" : presentation.symbol)
                        .labelStyle(.titleAndIcon)
                    Spacer(minLength: 4)
                    if let percent = presentation.percentText {
                        Text(percent)
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .fixedSize()
                    }
                }
                .foregroundStyle(ink)
                if let fraction = presentation.fraction {
                    MacTransferProgressTrack(fraction: fraction, ink: ink)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(ink)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .combine)

            if let detail = presentation.phase == .paused ? presentation.detail : presentation.phaseDetail {
                Text(detail)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let metrics = copyMetrics {
                Text(metrics)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let issue = presentation.issueLine {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(ink)
            }
            if !presentation.destinations.isEmpty {
                Divider()
                ViewThatFits(in: .vertical) {
                    destinations.fixedSize(horizontal: false, vertical: true)
                    ScrollView { destinations }
                }
                .frame(maxHeight: 145, alignment: .top)
            }
        }
    }

    private var copyMetrics: String? {
        guard presentation.phase == .copying else { return nil }
        var parts: [String] = []
        if let speed = presentation.speed, speed != TransferProgressPresentation.estimating {
            parts.append(speed)
        }
        if let time = presentation.timeRemaining, time != TransferProgressPresentation.estimatingTimeLeft {
            parts.append("\(time) left to copy")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var destinations: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(presentation.destinations) { destination in
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(destination.name).lineLimit(2).truncationMode(.middle)
                        .help(destination.helpPath)
                    Spacer(minLength: 4)
                    Text(MenuBarDestinationLabel.text(for: destination.state, countText: destination.countText,
                                                      waitingForProgress: presentation.waitingForProgress))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The menu bar item always occupies the same width; progress never claims a
/// green verdict, including while report generation holds it near 100%.
@MainActor
struct MacMenuBarStatusLabel: View {
    @ObservedObject private var coordinator: SharedAppCoordinator
    @ObservedObject private var stateService: OperationStateService
    @ObservedObject private var liveProgress: LiveProgressFeed

    init(coordinator: SharedAppCoordinator) {
        self.coordinator = coordinator
        self.stateService = coordinator.stateService
        self.liveProgress = coordinator.liveProgress
    }

    var body: some View {
        let isActive = coordinator.isOperationInProgress && coordinator.currentMode == .copyAndVerify
        let presentation = isActive ? TransferProgressPresentation.make(coordinator: coordinator) : nil
        Image(nsImage: MenuBarStatusIcon.image(isActive: isActive, fraction: presentation?.fraction))
            .frame(width: 18, height: 18)
            .accessibilityLabel(presentation.map {
                "BitMatch, \($0.title), \($0.percentText ?? "progress not yet measured")"
            } ?? "BitMatch")
    }
}

/// Supply an image for the system menu bar, rather than relying on a hosted
/// Shape hierarchy. At most 102 small vector images are retained.
@MainActor
enum MenuBarStatusIcon {
    private nonisolated enum State: Hashable, Sendable {
        case idle
        case indeterminate
        case progress(Int)
    }

    private static var images: [State: NSImage] = [:]

    static func image(isActive: Bool, fraction: Double?) -> NSImage {
        let state: State
        if !isActive {
            state = .idle
        } else if let fraction, fraction.isFinite {
            // Finishing work must not draw a completed progress ring.
            state = .progress(Int(min(max(fraction, 0), 0.99) * 100))
        } else {
            state = .indeterminate
        }
        if let image = images[state] { return image }

        // AppKit can draw on a background thread. Capture only the
        // sendable state and build the small path on the drawing thread.
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { @Sendable rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setLineCap(.round)
            context.setLineJoin(.round)

            if state == .idle {
                context.setStrokeColor(CGColor(gray: 0, alpha: 1))
                context.setLineWidth(1.7)
                context.addPath(brandPath(in: rect))
                context.strokePath()
            } else {
                let ring = rect.insetBy(dx: 2, dy: 2)
                context.setLineWidth(2.5)
                context.setStrokeColor(CGColor(gray: 0, alpha: 0.4))
                context.strokeEllipse(in: ring)

                switch state {
                case .progress(let percent) where percent > 0:
                    context.setStrokeColor(CGColor(gray: 0, alpha: 1))
                    context.addArc(center: CGPoint(x: ring.midX, y: ring.midY),
                                   radius: ring.width / 2,
                                   startAngle: -.pi / 2,
                                   endAngle: -.pi / 2 + 2 * .pi * CGFloat(percent) / 100,
                                   clockwise: false)
                    context.strokePath()
                case .indeterminate:
                    context.setFillColor(CGColor(gray: 0, alpha: 1))
                    context.fillEllipse(in: CGRect(x: rect.midX - 2, y: rect.midY - 2,
                                                  width: 4, height: 4))
                default:
                    break
                }
            }
            return true
        }
        image.isTemplate = true
        images[state] = image
        return image
    }

    /// The app icon’s twelve segments and check in a single-color template.
    private nonisolated static func brandPath(in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        let unit = side / 18
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + x * unit, y: origin.y + y * unit)
        }

        let mark = CGMutablePath()
        let step = CGFloat.pi / 6
        for index in 0..<12 {
            let middle = (CGFloat(index) + 0.5) * step
            let arc = CGMutablePath()
            arc.addArc(center: point(9, 9), radius: 7.35 * unit,
                       startAngle: middle - step / 6, endAngle: middle + step / 6,
                       clockwise: false)
            mark.addPath(arc)
        }
        mark.move(to: point(5.8, 9.1))
        mark.addLine(to: point(8.2, 11.5))
        mark.addLine(to: point(12.3, 6.4))
        return mark
    }
}

enum MenuBarDestinationLabel {
    /// While nothing moves, the count says more than "Copying". A backup that
    /// already failed is not waiting for anything.
    static func text(for state: DestinationProgressRow.State, countText: String?, waitingForProgress: Bool) -> String {
        waitingForProgress && state != .problem ? countText ?? "Waiting" : text(for: state)
    }

    static func text(for state: DestinationProgressRow.State) -> String {
        switch state {
        case .waiting: "Waiting"
        case .copying: "Copying"
        case .copied: "Processed · result pending"
        case .verifying: "Verifying"
        case .paused: "Paused"
        case .resultPending: "Result pending"
        case .problem: "Problem"
        }
    }
}

struct MenuBarRecentTransfer: Equatable {
    let recordID: UUID
    let cardName: String
    let status: String
    let needsAttention: Bool

    static func latest(in records: [LocalTransferRecord]) -> Self? {
        guard let record = records
            .filter({ $0.state != .queued && $0.state != .running })
            .max(by: { ($0.endedAt ?? $0.createdAt) < ($1.endedAt ?? $1.createdAt) }) else {
            return nil
        }
        guard let result = status(for: record, history: records) else { return nil }
        return Self(recordID: record.id, cardName: record.title, status: result.text, needsAttention: result.needsAttention)
    }

    static func status(for record: LocalTransferRecord, history: [LocalTransferRecord]) -> (text: String, needsAttention: Bool)? {
        guard record.state != .queued, record.state != .running else { return nil }
        if TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: history) {
            return ("Selected files verified", false)
        }
        return switch TransferLibraryPresentation.safetyState(for: record, in: history) {
        case .safeToErase: ("Completed · review results in BitMatch", false)
        case .copiedNotVerified: ("Copied, not verified", true)
        case .needsAttention: ("Needs review", true)
        case .failed: ("Transfer failed", true)
        case .interrupted:
            (record.state == .cancelled ? "Transfer cancelled" : "Transfer interrupted", true)
        case .waiting, .preparing, .copying, .verifying, .finishing: nil
        }
    }
}

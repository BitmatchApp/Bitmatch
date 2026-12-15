import SwiftUI
import BitMatchEngine

/// Only the mounted volumes selected in Setup. Never consult the link
/// for a safety verdict, a readiness decision, or the time remaining.
struct DriveConnectionDetailsSection: View {
    let volumes: [ConnectedDrivesPresentation.Volume]
    let source: URL?
    let backups: [URL]
    @ObservedObject var journal: LocalTransferJournal
    let mode: VerificationMode
    let workload: USBCopyHistory.Workload?
    @State private var history = USBCopyHistory(records: [])

    struct Selection: Equatable, Sendable {
        let mount: URL
        let volumeID: String
        let role: String
        let isBackup: Bool

        @MainActor static func make(volumes: [ConnectedDrivesPresentation.Volume], source: URL?, backups: [URL]) -> [Selection] {
            let inputs = [source] + backups.map(Optional.some)
            var seen = Set<URL>()
            return inputs.enumerated().compactMap { index, url in
                guard let url, url.isFileURL else { return nil }
                let key = DriveAccessWorker.mountKey(for: url.standardizedFileURL)
                guard let match = volumes.first(where: {
                    $0.url.path.utf8.elementsEqual(key.utf8) && ConnectedDrivesPresentation.isVisible($0)
                }), let id = match.volumeID, seen.insert(match.url).inserted else { return nil }
                return Selection(mount: match.url, volumeID: id, role: index == 0 ? "Source" : "Backup \(index)", isBackup: index > 0)
            }
        }
    }

    @StateObject private var model = DriveConnectionDetailsModel()
    @State private var checked: [Selection] = []
    @State private var expanded = false

    var body: some View {
        let selection = Selection.make(volumes: volumes, source: source, backups: backups)
        VStack(alignment: .leading, spacing: 0) {
            if !model.rows.isEmpty && checked == selection {
                DriveConnectionReadings(rows: model.rows, selection: selection, expanded: $expanded,
                    history: history, mode: mode, workload: workload, showHistory: source == nil || workload != nil)
            }
        }
        .task(id: selection) {
            let expected = Dictionary(uniqueKeysWithValues: selection.map { ($0.mount, $0.volumeID) })
            await model.refresh(destinations: selection.map(\.mount), expectedVolumes: expected)
            guard !Task.isCancelled else { return }
            checked = selection
        }
        .onReceive(journal.$records) { history = USBCopyHistory(records: $0) }
        .onDisappear { model.clear() }
    }
}

struct DriveConnectionReadings: View {
    let rows: [DriveConnectionDetail]
    let selection: [DriveConnectionDetailsSection.Selection]
    @Binding var expanded: Bool
    let history: USBCopyHistory
    let mode: VerificationMode
    let workload: USBCopyHistory.Workload?
    let showHistory: Bool

    private func advisory(_ row: DriveConnectionDetail) -> DriveSpeedAdvisory? {
        guard showHistory, let rate = row.connection.bitsPerSecond,
              let item = selection.first(where: { $0.mount == row.url }), item.isBackup,
              let id = UUID(uuidString: item.volumeID),
              selection.filter({ UUID(uuidString: $0.volumeID) == id }).count == 1 else { return nil }
        let shared = rows.contains { $0.id != row.id && $0.connection.sharesUSBPath(with: row.connection) }
        let multiple = selection.filter(\.isBackup).count > 1
        guard let reading = history.reading(volume: id, link: rate, mode: mode, workload: workload,
            preferred: shared ? .sharedWrites : multiple ? .activeWrites : .singleCopy) else { return nil }
        return DriveSpeedAdvisory(role: item.role, reading: reading, connectedLink: rate)
    }

    private func role(_ row: DriveConnectionDetail) -> String {
        selection.first { $0.mount == row.url }?.role ?? row.title
    }

    var body: some View {
        let slow = rows.first { $0.hasLimitedUSBRate }
        let advisories = rows.compactMap(advisory)
        let upgrade = advisories.first { $0.suggestion != nil }
        let shared = rows.filter { item in
            rows.contains { $0.id != item.id && item.connection.sharesUSBPath(with: $0.connection) }
        }
        return DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(rows) { item in
                    if item.id != rows.first?.id { Divider() }
                    driveRow(item, advisory: advisories.first { $0.role == role(item) })
                }
                if advisories.contains(where: { $0.reading.basis != .singleCopy }) {
                    Text("Active writes include file flushes and exclude time spent waiting for other drives.")
                        .foregroundStyle(.secondary)
                }
                if let slow, !advisories.contains(where: { $0.role == role(slow) && $0.suggestion != nil }) {
                    Text("If you expected a faster USB connection, check the cable, hub and port.")
                }
                if !shared.isEmpty {
                    Text("\(shared.map(role).formatted(.list(type: .and))) share USB bandwidth. Separate ports may improve speed.")
                }
                Text("Link speeds are upper limits. Time left uses this transfer’s copy speed.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.top, 6)
            .fixedSize(horizontal: false, vertical: true)
        } label: {
            if let upgrade {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(upgrade.role) · Slower USB connection")
                        if !expanded { Text(upgrade.summary).foregroundStyle(.secondary).font(.callout) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "cable.connector").foregroundStyle(.orange)
                }
                .accessibilityHint("Show previous copy speeds and cable advice")
            } else if let slow {
                Label {
                    Text("\(role(slow)) · \(slow.connectionLabel)")
                } icon: {
                    Image(systemName: "cable.connector").foregroundStyle(.orange)
                }
                .accessibilityHint("Show connection details and troubleshooting")
            } else {
                Label(shared.isEmpty ? "Drive connections" : "Drives share USB bandwidth", systemImage: "cable.connector")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func driveRow(_ item: DriveConnectionDetail, advisory: DriveSpeedAdvisory?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            let name = Label("\(role(item)) · \(item.url.lastPathComponent)",
                             systemImage: selection.first(where: { $0.mount == item.url })?.isBackup == true
                                ? "externaldrive" : "sdcard")
                .font(.subheadline.weight(.semibold))
            let link = Text(item.connectionLabel).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { name; Spacer(minLength: 6); link }.fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 3) { name; link }
            }
            .accessibilityElement(children: .combine)
            if let advisory {
                VStack(alignment: .leading, spacing: 8) {
                    let title = Text(advisory.heading).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    if let current = advisory.reading.current, advisory.reading.faster == nil {
                        let speed = Text(advisory.speed(current)).font(.headline.monospacedDigit())
                        let count = Text(advisory.copies(current)).foregroundStyle(.secondary)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) { title; Spacer(minLength: 0); speed; count }
                            VStack(alignment: .leading, spacing: 4) {
                                title
                                HStack { speed; count }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        title
                        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                            ForEach([advisory.reading.current, advisory.reading.faster].compactMap { $0 },
                                    id: \.linkBitsPerSecond) { average in
                                GridRow {
                                    Text(advisory.link(average.linkBitsPerSecond))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(advisory.speed(average)).font(.headline.monospacedDigit())
                                        .gridColumnAlignment(.trailing)
                                    Text(advisory.copies(average)).foregroundStyle(.secondary)
                                        .gridColumnAlignment(.trailing)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    if let suggestion = advisory.suggestion {
                        Label(suggestion, systemImage: "cable.connector")
                            .labelStyle(.titleAndIcon)
                            .font(.callout)
                    }
                }
                .padding(12)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

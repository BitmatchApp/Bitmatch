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
              selection.filter({ UUID(uuidString: $0.volumeID) == id }).count == 1,
              let reading = history.reading(volume: id, link: rate, mode: mode, workload: workload)
        else { return nil }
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
            VStack(alignment: .leading, spacing: 7) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                    ForEach(rows) { item in
                        GridRow {
                            Text(role(item))
                                .foregroundStyle(.secondary)
                            Text(item.url.lastPathComponent)
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(item.connectionLabel)
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                                .layoutPriority(1)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                ForEach(advisories, id: \.role) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.heading).fontWeight(.medium)
                        if let current = item.current { Text(current) }
                        if let previous = item.previous { Text(previous) }
                        if let suggestion = item.suggestion { Text(suggestion).foregroundStyle(.secondary) }
                    }
                    .monospacedDigit()
                    .padding(.top, 3)
                    .accessibilityElement(children: .combine)
                }
                if let slow, !advisories.contains(where: { $0.role == role(slow) && $0.suggestion != nil }) {
                    Text("If you expected a faster USB connection, check the cable, hub and port.")
                }
                if !shared.isEmpty {
                    Text("\(shared.map(role).formatted(.list(type: .and))) share USB bandwidth. Separate ports may improve speed.")
                }
                Text("Time left uses actual copy speed. Link speeds are upper limits.")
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
}

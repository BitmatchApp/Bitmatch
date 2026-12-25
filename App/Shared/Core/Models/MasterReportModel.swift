import Foundation
import Combine
import BitMatchEngine

/// How a finished Master Report left the app.
enum MasterReportDelivery: Equatable {
    /// Written to this file (the Mac save panel), with a JSON file beside it.
    case saved(URL)
    /// Handed to the share sheet, and the person finished sharing or saving it.
    case shared
}

/// The state behind the one Master Report screen (UI plan step 4.10): the
/// chosen folder and day, the scan, what was found and selected, and
/// generating the report. Choosing a folder, saving and sharing are platform
/// work, passed in as closures, so this model runs the same on every device.
@MainActor
final class MasterReportModel: ObservableObject {
    typealias ScanFunction = (URL, Date) async -> ReportScanner.ScanResult
    typealias Renderer = @MainActor ([TransferCard], SharedReportGenerationService.ReportConfiguration) async throws -> MasterReportResult
    /// Saves or shares the rendered report. Returns nil when the person
    /// cancelled, and throws when writing failed.
    typealias Deliver = @MainActor (_ result: MasterReportResult, _ suggestedName: String) async throws -> MasterReportDelivery?

    /// Keeps the device awake until the returned closure is called. Calling it
    /// again does nothing.
    typealias KeepAwake = @MainActor () -> @MainActor () -> Void

    enum Phase: Equatable {
        /// No folder scanned yet.
        case idle
        case scanning
        /// A scan finished; `cards` and `skipped` hold what it found.
        case scanned
    }

    enum Generation: Equatable {
        case idle
        case generating
        /// Success, set only after the platform's write or share succeeded.
        case delivered(MasterReportDelivery)
        case failed(String)
    }

    @Published private(set) var location: URL?
    /// The day whose reports are listed. Defaults to today; changing it
    /// scans the chosen folder again.
    @Published var day: Date {
        didSet {
            guard !calendar.isDate(day, inSameDayAs: oldValue) else { return }
            scan()
        }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var cards: [TransferCard] = []
    @Published private(set) var skipped: [ReportScanner.SkippedReport] = []
    @Published private(set) var selection: Set<UUID> = []
    @Published private(set) var generation: Generation = .idle
    /// Notes for this report only, and which parts of the screen are open.
    /// Kept here so they last as long as the scan they belong to.
    @Published var productionNotes = ""
    @Published var detailsExpanded = false
    @Published var collapsedCameras: Set<String> = []

    /// True for a transfer whose card or backup this device found changed
    /// after its report was written.
    var hasChanged: @MainActor (UUID) -> Bool = { _ in false }
    /// Kept here, not on the screen, so a report that History covers for a
    /// while still hears of a change.
    private var historyWatch: AnyCancellable?

    private let calendar: Calendar
    private let scanner: ScanFunction
    private let renderer: Renderer
    private let keepAwake: KeepAwake
    /// Ends the wake request of the scan in progress.
    private var releaseWake: (@MainActor () -> Void)?
    private var scanTask: Task<Void, Never>?
    /// Only the newest scan may publish results; an older one that finishes
    /// late is dropped.
    private var activeScanID: UUID?

    init(
        day: Date = Date(),
        calendar: Calendar = .current,
        scanner: ScanFunction? = nil,
        renderer: Renderer? = nil,
        keepAwake: KeepAwake? = nil
    ) {
        self.day = day
        self.calendar = calendar
        self.keepAwake = keepAwake ?? {
            let wake = CheckKeepAwake(reason: "Looking for transfer reports")
            return { wake.release() }
        }
        self.scanner = scanner ?? { url, day in
            await ReportScanner.scanReports(at: url, day: day, calendar: calendar)
        }
        self.renderer = renderer ?? { cards, configuration in
            try await SharedReportGenerationService().generateMasterReport(
                transfers: cards,
                configuration: configuration
            )
        }
    }

    // MARK: - Derived

    var groups: [MasterReportCameraGroup] { MasterReportPresentation.groups(cards) }
    var selectedCards: [TransferCard] { cards.filter { selection.contains($0.id) } }
    var selectedTotals: MasterReportTotals { MasterReportPresentation.totals(selectedCards) }
    /// Reports that were found but could not be listed.
    var skippedReports: [ReportScanner.SkippedReport] { skipped.filter { !$0.isFolder } }
    /// True when the drive, or a folder on it, could not be opened, so some
    /// transfers may be missing from `cards`.
    var couldNotReadEverything: Bool { skipped.contains(where: \.isFolder) }
    var isScanning: Bool { phase == .scanning }
    var isGenerating: Bool { generation == .generating }
    var isToday: Bool { calendar.isDateInToday(day) }

    func presentation(deliverVerb: String) -> MasterReportPresentation {
        MasterReportPresentation.make(
            hasLocation: location != nil,
            isScanning: isScanning,
            foundCount: cards.count,
            selectedCount: selection.count,
            isGenerating: isGenerating,
            deliverVerb: deliverVerb
        )
    }

    func isSelected(_ card: TransferCard) -> Bool { selection.contains(card.id) }

    func isFullySelected(_ group: MasterReportCameraGroup) -> Bool {
        group.cards.allSatisfy { selection.contains($0.id) }
    }

    // MARK: - Scanning

    /// Scans `url` for the chosen day's reports.
    @discardableResult
    func choose(_ url: URL) -> Task<Void, Never>? {
        location = url
        return scan()
    }

    /// Scans the chosen folder again. A scan already running is cancelled,
    /// and its results are never shown.
    @discardableResult
    func scan() -> Task<Void, Never>? {
        guard let location else { return nil }
        scanTask?.cancel()
        let previousWake = releaseWake
        let release = keepAwake()
        releaseWake = release
        previousWake?()
        let scanID = UUID()
        activeScanID = scanID
        phase = .scanning
        generation = .idle
        let day = self.day
        let scanner = self.scanner
        let task = Task { [weak self] in
            let result = await scanner(location, day)
            // Before the guard: the screen may have closed during the scan.
            release()
            guard let self, self.activeScanID == scanID else { return }
            self.cards = result.cards
            self.withholdChangedCards()
            self.skipped = result.skipped
            // Everything found is included until the person says otherwise.
            self.selection = Set(result.cards.map(\.id))
            self.phase = .scanned
            self.scanTask = nil
            self.releaseWake = nil
        }
        scanTask = task
        return task
    }

    /// Asks this device's History now, and again whenever it changes.
    func follow(_ platform: MasterReportPlatform) {
        hasChanged = platform.hasChanged
        historyWatch = platform.historyChanges?.sink { [weak self] _ in self?.withholdChangedCards() }
    }

    /// The report file still says verified; this device knows better.
    private func withholdChangedCards() {
        for index in cards.indices where isOutdated(cards[index]) {
            cards[index] = cards[index].withheld()
            // The report just saved or shared still says verified.
            if case .delivered = generation, selection.contains(cards[index].id) { generation = .idle }
        }
    }

    private func isOutdated(_ card: TransferCard) -> Bool {
        card.verified && card.jobID.map(hasChanged) == true
    }

    /// Stops the scan and shows nothing from it.
    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        releaseWake?()
        releaseWake = nil
        activeScanID = nil
        cards = []
        skipped = []
        selection = []
        phase = .idle
    }

    /// The task of the scan in progress, for tests.
    var currentScan: Task<Void, Never>? { scanTask }

    // MARK: - Selection

    func toggle(_ card: TransferCard) {
        if selection.contains(card.id) {
            selection.remove(card.id)
        } else {
            selection.insert(card.id)
        }
        generation = .idle
    }

    func setGroup(_ group: MasterReportCameraGroup, included: Bool) {
        let ids = group.cards.map(\.id)
        if included {
            selection.formUnion(ids)
        } else {
            selection.subtract(ids)
        }
        generation = .idle
    }

    // MARK: - Generating

    /// Renders the selected transfers and hands the result to `deliver`.
    /// Success is recorded only once `deliver` returns without throwing;
    /// a cancelled save or share records nothing.
    func generate(
        configuration: SharedReportGenerationService.ReportConfiguration,
        deliver: Deliver
    ) async {
        // A check may have finished since the scan.
        if !isGenerating, !isScanning { withholdChangedCards() }
        var chosen = selectedCards
        guard !chosen.isEmpty, !isGenerating, !isScanning else { return }
        generation = .generating
        var configuration = configuration
        configuration.reportDay = day
        do {
            var result = try await renderer(chosen, configuration)
            // A check may have found a card changed while the report was made.
            while chosen.contains(where: { isOutdated($0) }) {
                chosen = chosen.map { isOutdated($0) ? $0.withheld() : $0 }
                result = try await renderer(chosen, configuration)
            }
            guard let delivery = try await deliver(result, MasterReportPresentation.fileName(for: day, calendar: calendar)) else {
                generation = .idle
                return
            }
            // Nor is it a success if that happened during the save or share.
            generation = chosen.contains(where: { isOutdated($0) }) ? .idle : .delivered(delivery)
        } catch {
            SharedLogger.error("Master Report failed: \(error)", category: .transfer)
            generation = .failed(error.localizedDescription)
        }
    }
}

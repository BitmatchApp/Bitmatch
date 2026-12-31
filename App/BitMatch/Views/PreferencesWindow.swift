// Views/PreferencesWindow.swift - Native Settings scene content
import SwiftUI
import BitMatchEngine

private struct SettingsPaneHeightKey: PreferenceKey {
    static let defaultValue: [SettingsPane: CGFloat] = [:]

    static func reduce(value: inout [SettingsPane: CGFloat], nextValue: () -> [SettingsPane: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// The Settings window: five tabs and one sheet at a time. The pages are in
/// `Views/Settings`. Opening it, or any page, saves nothing.
struct PreferencesWindow: View {
    let coordinator: SharedAppCoordinator
    private let notifier: TransferNotifier
    let cameraAutoSource: MacCameraAutoSourceController
    let volumeAccess: MacVolumeAccessModel
    let updater: UpdaterController
    @ObservedObject var router: SettingsRouter
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(SettingsPane.savedNameKey) private var savedPane = SettingsPane.general.rawValue
    @State private var measuredHeights: [SettingsPane: CGFloat] = [:]
    @State private var sheet: Sheet?

    enum Sheet: String, Identifiable {
        case paraShoot, experiments, pairing
        var id: String { rawValue }
    }

    init(coordinator: SharedAppCoordinator, cameraAutoSource: MacCameraAutoSourceController,
         volumeAccess: MacVolumeAccessModel, updater: UpdaterController, router: SettingsRouter) {
        self.coordinator = coordinator
        notifier = coordinator.transferNotifier
        self.cameraAutoSource = cameraAutoSource
        self.volumeAccess = volumeAccess
        self.updater = updater
        self.router = router
    }

    /// Where a request leads: the page, and the sheet on it.
    static func target(for request: SettingsRouter.Request) -> (pane: SettingsPane, sheet: Sheet?) {
        switch request {
        case .pane(let pane): (pane, nil)
        case .paraShootSetup: (.transfers, .paraShoot)
        }
    }

    /// An older page name is translated when it is read and saved only when
    /// the person changes the page.
    private var pane: Binding<SettingsPane> {
        Binding(get: { SettingsPane(savedName: savedPane) },
                set: { if $0 != SettingsPane(savedName: savedPane) { savedPane = $0.rawValue } })
    }

    var body: some View {
        TabView(selection: pane) {
            ForEach(SettingsPane.shown) { pane in
                measured(pane)
                    .tabItem { Label(pane.title, systemImage: pane.icon) }
                    .tag(pane)
            }
        }
        .frame(width: SettingsWindowSize.width, height: height)
        .tint(.blue)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: savedPane)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: height)
        .onPreferenceChange(SettingsPaneHeightKey.self) { measuredHeights = $0 }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .paraShoot: ParaShootSetupSheet()
            case .pairing: PairDeviceSheet()
            case .experiments:
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                ExperimentsSettingsSheet()
                #else
                EmptyView()
                #endif
            }
        }
        .onChange(of: router.request, initial: true) { _, request in
            guard let request else { return }
            let target = Self.target(for: request)
            pane.wrappedValue = target.pane
            sheet = target.sheet
            router.request = nil
        }
        .task { await notifier.refreshAuthorizationStatus() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await notifier.refreshAuthorizationStatus() }
        }
    }

    private var height: CGFloat {
        SettingsWindowSize.height(content: measuredHeights[pane.wrappedValue],
                                  visibleHeight: NSScreen.main?.visibleFrame.height)
    }

    @ViewBuilder private func page(_ pane: SettingsPane) -> some View {
        switch pane {
        case .general:
            GeneralPage(coordinator: coordinator, updater: updater) { sheet = $0 }
        case .transfers:
            TransfersPage(coordinator: coordinator, isVisible: self.pane.wrappedValue == .transfers) { sheet = $0 }
        case .cards:
            CardsPage(coordinator: coordinator, cameraAutoSource: cameraAutoSource, volumeAccess: volumeAccess)
        case .reports:
            ReportsPage(coordinator: coordinator)
        case .connections:
            ConnectionsPage(volumeAccess: volumeAccess) { sheet = $0 }
        }
    }

    private func measured(_ pane: SettingsPane) -> some View {
        // Measure the complete form for window sizing, but give capped pages
        // a real viewport. A fixed-height TabView otherwise centers and clips
        // an intrinsically taller form, leaving its first/last rows unreachable.
        ScrollView {
            page(pane)
                .frame(width: SettingsWindowSize.width, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: SettingsPaneHeightKey.self, value: [pane: proxy.size.height])
                    }
                }
        }
        .frame(width: SettingsWindowSize.width, alignment: .topLeading)
    }
}

#if DEBUG
struct PreferencesWindow_Previews: PreviewProvider {
    @MainActor
    static var previews: some View {
        let persistence = BitMatchPersistenceController(inMemory: true)
        let store = CoreDataPhotographerJobStore(persistence: persistence)
        let environment = MacAppEnvironment.makeForTesting(coordinator: SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            photographerJobViewModel: PhotographerJobViewModel(store: store)
        ))
        return PreferencesWindow(
            coordinator: environment.coordinator,
            cameraAutoSource: environment.cameraAutoSource, volumeAccess: environment.volumeAccess,
            updater: UpdaterController(coordinator: environment.coordinator), router: environment.settingsRouter
        ).environmentObject(environment.remoteStation)
    }
}
#endif

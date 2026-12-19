import Domain
import PendantKit
import SwiftUI

struct AppShellView: View {
    @EnvironmentObject private var settings: AppSettingsController
    @EnvironmentObject private var navigation: AppNavigation
    @EnvironmentObject private var client: PendantClient
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var sync: PendantSyncCoordinator
    /// What the sidebar shows as selected and the detail shows. Kept as view state so a click updates both
    /// at once; `AppNavigation` mirrors it for the menu commands (⌘1…⌘5).
    @State private var selection: Destination? = .library

    private var visibleDestinations: [Destination] {
        Destination.allCases.filter { $0 != .record || settings.showMacRecording }
    }

    var body: some View {
        NavigationSplitView {
            List(visibleDestinations, selection: $selection) { destination in
                Label(destination.title, systemImage: destination.symbol)
                    .tag(destination)
            }
            .navigationTitle(AppIdentity.displayName)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    SidebarActivity()
                    Label(settings.privacyStatus.text, systemImage: settings.privacyStatus.symbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        } detail: {
            let current = selection ?? .library
            destinationView(current)
                .id(current)
        }
        .onChange(of: selection) { _, new in
            if let new, new != navigation.destination { navigation.destination = new }
        }
        .onChange(of: navigation.destination) { _, new in
            if selection != new { selection = new }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: settings.showMacRecording) { _, shown in
            if !shown, navigation.destination == .record { navigation.destination = .library }
        }
        .task(id: client.state) { await autoSync() }
        .task { await settings.warmUpEncoderIfNeeded() }
    }

    @ViewBuilder
    private func destinationView(_ destination: Destination) -> some View {
        switch destination {
        case .library: LibraryView()
        case .day: DayTimelineView()
        case .record: RecordView()
        case .pendant: PendantView()
        case .speakers: SpeakersView()
        }
    }

    /// While the pendant is connected: sync right away, then every ten minutes. Each pass
    /// is skipped if the setting is off; leaving the connected state cancels this task.
    private func autoSync() async {
        guard client.state == .ready else { return }
        try? await Task.sleep(for: .seconds(3))
        while !Task.isCancelled {
            if settings.autoSyncPendant {
                await sync.sync(client: client, library: library, settings: settings, automatic: true)
            }
            try? await Task.sleep(for: .seconds(600))
        }
    }
}

enum Destination: String, CaseIterable, Identifiable {
    case library
    case day
    case speakers
    case pendant
    case record

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .library: "rectangle.stack"
        case .day: "chart.bar.xaxis"
        case .record: "record.circle"
        case .pendant: "wave.3.right.circle"
        case .speakers: "person.2"
        }
    }
}

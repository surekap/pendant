import ChinwaggleUI
import Domain
import PendantKit
import SwiftUI

struct AppShellView: View {
    @EnvironmentObject private var settings: AppSettingsController
    @EnvironmentObject private var navigation: AppNavigation
    @EnvironmentObject private var library: LibraryController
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
                    SidebarWag {
                        Label(settings.privacyStatus.text, systemImage: settings.privacyStatus.symbol)
                            .font(.caption)
                            .foregroundStyle(Color.lookSoftInk)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .scrollContentBackground(.hidden)
            .background(Color.lookSidebar)
        } detail: {
            let current = selection ?? .library
            // The ground of every page. A page with its own ground keeps it.
            ZStack {
                Color.lookGround.ignoresSafeArea()
                destinationView(current)
                    .id(current)
                    .scrollContentBackground(.hidden)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: selection) { _, new in
            if let new, new != navigation.destination { navigation.destination = new }
        }
        .onChange(of: navigation.destination) { _, new in
            if selection != new { selection = new }
        }
        .navigationSplitViewStyle(.balanced)
        .modifier(WelcomeTour())
        .modifier(MadeUpPicture())
        .tint(Color.lookPrimary)
        .alert("Library", isPresented: Binding(get: { library.notice != nil }, set: { if !$0 { library.notice = nil } })) {
            Button("OK") { library.notice = nil }
        } message: {
            Text(library.notice ?? "")
        }
        .onChange(of: settings.showMacRecording) { _, shown in
            if !shown, navigation.destination == .record { navigation.destination = .library }
        }
    }

    @ViewBuilder
    private func destinationView(_ destination: Destination) -> some View {
        switch destination {
        case .library: LibraryView()
        case .day: DayTimelineView()
        case .live: LiveView()
        case .record: RecordView()
        case .pendant: PendantView()
        case .speakers: SpeakersView()
        }
    }
}

enum Destination: String, CaseIterable, Identifiable {
    case library
    case day
    case live
    case speakers
    case pendant
    case record

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .library: "rectangle.stack"
        case .day: "chart.bar.xaxis"
        case .live: "dot.radiowaves.left.and.right"
        case .record: "record.circle"
        case .pendant: "wave.3.right.circle"
        case .speakers: "person.2"
        }
    }
}

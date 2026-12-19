import PendantKit
import SwiftUI

@main
struct LessLimitlessApp: App {
    @StateObject private var pendantClient = PendantClient()
    @StateObject private var library = LibraryController()
    @StateObject private var settings = AppSettingsController()
    @StateObject private var navigation = AppNavigation()
    @StateObject private var sync = PendantSyncCoordinator()

    var body: some Scene {
        WindowGroup {
            AppShellView()
                .environmentObject(pendantClient)
                .environmentObject(library)
                .environmentObject(settings)
                .environmentObject(navigation)
                .environmentObject(sync)
                .frame(minWidth: 900, minHeight: 620)
                .onChange(of: settings.waitForSpeakerNames, initial: true) { _, wait in library.holdSummariesForSpeakerNames = wait }
        }
        .windowStyle(.automatic)
        .commands {
            AppCommands(navigation: navigation, client: pendantClient, sync: sync, library: library, settings: settings)
        }
        Settings {
            SettingsView()
                .environmentObject(library)
                .environmentObject(settings)
                .frame(width: 580, height: 640)
        }
    }
}

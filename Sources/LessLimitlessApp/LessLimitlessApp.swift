import PendantKit
import SwiftUI

/// The objects that must exist exactly once per process, whether or not a window is open. They are made here, not
/// in the `@StateObject` initializers, so SwiftUI creating the `App` value again cannot make a second sync loop.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let client = PendantClient()
    let library = LibraryController()
    let settings = AppSettingsController()
    let navigation = AppNavigation()
    let sync = PendantSyncCoordinator()
    let background: BackgroundSync

    private init() {
        background = BackgroundSync(client: client, library: library, settings: settings, coordinator: sync)
    }
}

@main
struct LessLimitlessApp: App {
    @StateObject private var pendantClient: PendantClient
    @StateObject private var library: LibraryController
    @StateObject private var settings: AppSettingsController
    @StateObject private var navigation: AppNavigation
    @StateObject private var sync: PendantSyncCoordinator
    @StateObject private var background: BackgroundSync

    init() {
        let model = AppModel.shared
        _pendantClient = StateObject(wrappedValue: model.client)
        _library = StateObject(wrappedValue: model.library)
        _settings = StateObject(wrappedValue: model.settings)
        _navigation = StateObject(wrappedValue: model.navigation)
        _sync = StateObject(wrappedValue: model.sync)
        _background = StateObject(wrappedValue: model.background)
        model.background.start()
    }

    var body: some Scene {
        WindowGroup {
            AppShellView()
                .environmentObject(pendantClient)
                .environmentObject(library)
                .environmentObject(settings)
                .environmentObject(navigation)
                .environmentObject(sync)
                .environmentObject(background)
                .frame(minWidth: 900, minHeight: 620)
        }
        .windowStyle(.automatic)
        .commands {
            AppCommands(navigation: navigation, client: pendantClient, sync: sync, background: background, library: library, settings: settings)
        }
        Settings {
            SettingsView()
                .environmentObject(library)
                .environmentObject(settings)
                .frame(width: 580, height: 640)
        }
    }
}

import AppKit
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
    let status: AppStatusModel
    /// Opens the one window. Set by the menu bar icon, which exists from launch, so the Dock icon can use it.
    var openMainWindow: (() -> Void)?

    private init() {
        background = BackgroundSync(client: client, library: library, settings: settings, coordinator: sync)
        status = AppStatusModel(client: client, sync: sync, background: background, library: library)
    }
}

/// Clicking the Dock icon while no window is open opens the window, as "Open library" does.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        return MainActor.assumeIsolated {
            guard let open = AppModel.shared.openMainWindow else { return true } // let SwiftUI do its own default
            open()
            return false
        }
    }
}

@main
struct LessLimitlessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var pendantClient: PendantClient
    @StateObject private var library: LibraryController
    @StateObject private var settings: AppSettingsController
    @StateObject private var navigation: AppNavigation
    @StateObject private var sync: PendantSyncCoordinator
    @StateObject private var background: BackgroundSync
    @StateObject private var status: AppStatusModel

    init() {
        let model = AppModel.shared
        _pendantClient = StateObject(wrappedValue: model.client)
        _library = StateObject(wrappedValue: model.library)
        _settings = StateObject(wrappedValue: model.settings)
        _navigation = StateObject(wrappedValue: model.navigation)
        _sync = StateObject(wrappedValue: model.sync)
        _background = StateObject(wrappedValue: model.background)
        _status = StateObject(wrappedValue: model.status)
        model.background.start()
        model.status.start()
    }

    var body: some Scene {
        Window("Pendant", id: MainWindow.id) {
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
        // Closing the window does not stop the app. It is not shown at launch when a Pendant is remembered, so
        // the app starts in the menu bar, and it is shown when none is, so that the user can pair.
        .defaultLaunchBehavior(AppModel.shared.client.hasRememberedPendant ? .suppressed : .presented)
        .restorationBehavior(.disabled)
        .commands {
            AppCommands(navigation: navigation, client: pendantClient, sync: sync, background: background, library: library, settings: settings)
        }
        MenuBarExtra {
            MenuBarView(model: status, client: pendantClient, background: background, sync: sync, loginItem: status.loginItem)
        } label: {
            MenuBarIcon(model: status)
        }
        .menuBarExtraStyle(.menu)
        Settings {
            SettingsView()
                .environmentObject(status.loginItem)
                .onAppear { status.loginItem.refresh() }
                .environmentObject(library)
                .environmentObject(settings)
                .frame(width: 580, height: 640)
        }
    }
}

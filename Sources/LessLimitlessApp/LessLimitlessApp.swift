import AppKit
import Domain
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
    let phone: PhoneLinkController
    let live: LiveController
    let background: BackgroundSync
    let status: AppStatusModel
    let gateway: GatewayController
    /// Opens the one window. Set by the menu bar icon, which exists from launch, so the Dock icon can use it.
    var openMainWindow: (() -> Void)?
    /// Set at the same place.
    var openSettings: (() -> Void)?

    private init() {
        phone = PhoneLinkController(client: client, library: library, settings: settings, sync: sync)
        live = LiveController(client: client, library: library, settings: settings)
        phone.onLive = { [live] in await live.receive($0) }
        background = BackgroundSync(client: client, library: library, settings: settings, coordinator: sync, phone: phone)
        status = AppStatusModel(client: client, sync: sync, background: background, library: library, phone: phone)
        gateway = GatewayController(library: library, client: client, background: background, phone: phone)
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

/// The start of the program. Only the first copy for a library folder starts the app. A second one ends here, before
/// `AppModel` exists, so it never opens the library, the vault or Bluetooth.
@main
enum Main {
    /// Held until the process ends.
    @MainActor private static var lock: LibraryLock?

    @MainActor
    static func main() {
        switch LibraryLock.take(in: AppIdentity.libraryRoot(), waiting: 3) {
        case .held(let lock): Self.lock = lock
        case .unavailable: break // a folder that cannot be used shows its own errors later
        case .usedByAnotherCopy:
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let alert = NSAlert()
            alert.messageText = "Pendant is already open."
            alert.informativeText = "Use the Pendant icon in the menu bar. This second copy closes now."
            app.activate()
            alert.runModal()
            return
        }
        LessLimitlessApp.main()
    }
}

struct LessLimitlessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var pendantClient: PendantClient
    @StateObject private var library: LibraryController
    @StateObject private var settings: AppSettingsController
    @StateObject private var navigation: AppNavigation
    @StateObject private var sync: PendantSyncCoordinator
    @StateObject private var background: BackgroundSync
    @StateObject private var status: AppStatusModel
    @StateObject private var phone: PhoneLinkController
    @StateObject private var gateway: GatewayController
    @StateObject private var live: LiveController

    init() {
        let model = AppModel.shared
        _pendantClient = StateObject(wrappedValue: model.client)
        _library = StateObject(wrappedValue: model.library)
        _settings = StateObject(wrappedValue: model.settings)
        _navigation = StateObject(wrappedValue: model.navigation)
        _sync = StateObject(wrappedValue: model.sync)
        _background = StateObject(wrappedValue: model.background)
        _status = StateObject(wrappedValue: model.status)
        _phone = StateObject(wrappedValue: model.phone)
        _gateway = StateObject(wrappedValue: model.gateway)
        _live = StateObject(wrappedValue: model.live)
        model.background.start()
        model.live.start()
        model.phone.start()
        model.gateway.start()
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
                .environmentObject(phone)
                .environmentObject(gateway)
                .environmentObject(live)
                .frame(minWidth: 900, minHeight: 620)
        }
        .windowStyle(.automatic)
        // Closing the window does not stop the app. It is not shown at launch when a Pendant is remembered, so
        // the app starts in the menu bar, and it is shown when none is, so that the user can pair.
        .defaultLaunchBehavior(AppModel.shared.client.hasRememberedPendant || AppModel.shared.phone.collector == .iPhone ? .suppressed : .presented)
        .restorationBehavior(.disabled)
        .commands {
            AppCommands(navigation: navigation, client: pendantClient, sync: sync, background: background, library: library, settings: settings, phone: phone)
        }
        MenuBarExtra {
            MenuBarView(model: status, client: pendantClient, background: background, sync: sync, loginItem: status.loginItem, phone: phone, live: live, navigation: navigation, gateway: gateway)
        } label: {
            MenuBarIcon(model: status, live: live)
        }
        .menuBarExtraStyle(.menu)
        Settings {
            SettingsView()
                .environmentObject(status.loginItem)
                .onAppear { status.loginItem.refresh() }
                .environmentObject(library)
                .environmentObject(settings)
                .environmentObject(phone)
                .environmentObject(gateway)
                .frame(width: 580, height: 640)
        }
    }
}

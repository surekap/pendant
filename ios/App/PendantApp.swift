import SwiftUI
import UIKit

@main
struct PendantApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            LibraryView(model: delegate.model, library: delegate.model.library, quick: delegate.model.quick, clips: delegate.model.clips, soundLink: delegate.model.sounds, files: delegate.model.files)
                .fileImports(delegate.model.files, delegate.model.sounds)
                .onOpenURL { delegate.model.files.take($0) }
                .modifier(WelcomeTour(model: delegate.model))
                .modifier(PhoneLook())
                .environment(\.liveQuick, delegate.model.quick)
        }
            .onChange(of: phase, initial: true) { _, phase in
                switch phase {
                case .active: delegate.model.opened()
                case .background: delegate.model.wentToBackground()
                default: break
                }
            }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()

    /// Runs at each start, also when iOS starts the app in the background.
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        model.launched(forBluetooth: options?[.bluetoothCentrals] != nil)
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Uploader.identifier else { return completionHandler() }
        model.systemHasUploadEvents(completionHandler)
    }

    /// The silent push of iCloud: something came from the Mac.
    func application(_ application: UIApplication, didReceiveRemoteNotification info: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await model.cloudHasNews()
        return .newData
    }

    func applicationWillTerminate(_ application: UIApplication) {
        model.writeNotes()
        model.journal.note("the app is ending")
    }
}

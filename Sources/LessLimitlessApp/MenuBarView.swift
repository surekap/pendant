import AppKit
import PendantKit
import SwiftUI

/// The icon in the menu bar. One system symbol for each kind of state, with the state in words for VoiceOver.
struct MenuBarIcon: View {
    @ObservedObject var model: AppStatusModel
    @Environment(\.openWindow) private var openWindow

    private var symbol: String {
        switch model.status {
        case .connected, .phoneCollects: "waveform.circle.fill"
        case .syncing: "arrow.triangle.2.circlepath.circle.fill"
        case .outOfRange, .disconnected, .bluetoothNotUsed: "antenna.radiowaves.left.and.right.slash"
        case .problem: "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .accessibilityLabel(model.status.accessibilityLabel)
            // The icon exists from launch, so the Dock icon can open the window through this.
            .onAppear { AppModel.shared.openMainWindow = { MainWindow.open(openWindow) } }
    }
}

/// The menu (spec section 7.4). The lines come from the pure functions in `PendantKit`.
struct MenuBarView: View {
    @ObservedObject var model: AppStatusModel
    @ObservedObject var client: PendantClient
    @ObservedObject var background: BackgroundSync
    @ObservedObject var sync: PendantSyncCoordinator
    @ObservedObject var loginItem: LoginItemController
    @ObservedObject var phone: PhoneLinkController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let now = Date()
        Group {
            Text(MenuLines.pendant(status: model.status, isSetUp: client.hasRememberedPendant, batteryPercent: client.batteryPercent))
            if phone.collector == .iPhone {
                Text(MenuLines.phone(phone.contact, now: now))
            } else {
                Text(MenuLines.lastSync(lastSuccess: background.lastSuccess, importedCount: background.lastSync.newRecordings, now: now))
            }
            Text(SecondBrainLine.text(receipt: model.receipt, now: now))
            Divider()
            if phone.collector == .mac {
                Button("Sync now") { background.syncNow() }
                    .disabled(!SyncNowPolicy.isEnabled(isReady: client.state == .ready, isSyncing: sync.isSyncing))
            }
            Button("Open library") { MainWindow.open(openWindow) }
            loginItemRow
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }

    @ViewBuilder
    private var loginItemRow: some View {
        if loginItem.state == .requiresApproval {
            Button(loginItem.state.title) { loginItem.set(true) }
        } else {
            Toggle(loginItem.state.title, isOn: Binding(get: { loginItem.state.isOn }, set: { loginItem.set($0) }))
        }
        if let error = loginItem.errorText { Text(error) }
    }
}

/// Opens the one window and brings the app to the front.
enum MainWindow {
    static let id = "main"

    @MainActor
    static func open(_ openWindow: OpenWindowAction) {
        openWindow(id: id)
        NSApplication.shared.activate()
    }
}

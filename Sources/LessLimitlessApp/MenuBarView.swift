import AppKit
import ChinwaggleUI
import PendantKit
import SwiftUI

/// The icon in the menu bar. One system symbol for each kind of state, with the state in words for VoiceOver.
struct MenuBarIcon: View {
    @ObservedObject var model: AppStatusModel
    @ObservedObject var live: LiveController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    /// The menu bar shows a symbol in one color, except when it is an image that is no template.
    private static let redDot: NSImage = {
        let image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white, .systemRed])) ?? NSImage()
        image.isTemplate = false
        return image
    }()

    /// Wag in the colour of the menu bar, for the states in which all is well. The other states keep their system symbols.
    private static let wag: NSImage = {
        let renderer = ImageRenderer(content: WagGlyph().fill(.black).frame(width: 19.2, height: 16))
        renderer.scale = 3
        let image = renderer.nsImage ?? NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: nil) ?? NSImage()
        image.size = NSSize(width: 19.2, height: 16)
        image.isTemplate = true
        return image
    }()

    private var isLive: Bool { live.scribe.state == .live }
    private var symbol: String? {
        switch model.status {
        case .connected, .phoneCollects: nil
        case .syncing: "arrow.triangle.2.circlepath.circle.fill"
        case .outOfRange, .disconnected, .bluetoothNotUsed: "antenna.radiowaves.left.and.right.slash"
        case .problem: "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        (isLive ? Image(nsImage: Self.redDot) : symbol.map { Image(systemName: $0) } ?? Image(nsImage: Self.wag))
            .accessibilityLabel(isLive ? "Live audio arrives" : model.status.accessibilityLabel)
            // The icon exists from launch, so the Dock icon can open the window through this.
            .onAppear {
                AppModel.shared.openMainWindow = { MainWindow.open(openWindow) }
                AppModel.shared.openSettings = {
                    openSettings()
                    NSApplication.shared.activate()
                }
            }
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
    @ObservedObject var live: LiveController
    @ObservedObject var navigation: AppNavigation
    @ObservedObject var gateway: GatewayController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let now = Date()
        Group {
            if live.scribe.session != nil {
                Button("Show live text", systemImage: "text.bubble") { navigation.destination = .live; MainWindow.open(openWindow) }
                Button("Stop live", systemImage: "stop.circle") { live.stop() }
                Divider()
            }
            Text(MenuLines.pendant(status: model.status, isSetUp: client.hasRememberedPendant, batteryPercent: client.batteryPercent))
            if phone.collector == .iPhone {
                Text(MenuLines.phone(phone.contact, now: now))
            } else {
                Text(MenuLines.lastSync(lastSuccess: background.lastSuccess, importedCount: background.lastSync.newRecordings, now: now))
            }
            Text(SecondBrainLine.text(receipt: model.receipt, now: now))
            if let request = gateway.request { Button("“\(request.name)” waits for your answer…") { gateway.review() } }
            Divider()
            if phone.collector == .mac {
                Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { background.syncNow() }
                    .disabled(!SyncNowPolicy.isEnabled(isReady: client.state == .ready, isSyncing: sync.isSyncing))
            }
            Button("Open library", systemImage: "books.vertical") { MainWindow.open(openWindow) }
            loginItemRow
            Divider()
            Button("Quit", systemImage: "power") { NSApplication.shared.terminate(nil) }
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

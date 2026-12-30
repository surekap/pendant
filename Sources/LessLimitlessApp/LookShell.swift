import AppKit
import ChinwaggleUI
import PendantKit
import SwiftUI

/// Wag at the bottom of the sidebar, with the state of the recorder in plain words. `below` is the privacy line.
/// Wag shows a state of the app, and the text says the same: VoiceOver reads only the text.
struct SidebarWag<Below: View>: View {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @EnvironmentObject private var client: PendantClient
    @EnvironmentObject private var sync: PendantSyncCoordinator
    @EnvironmentObject private var phone: PhoneLinkController
    @AppStorage(WagSwitch.key) private var showsWag = true
    @ViewBuilder let below: Below

    private var isWriting: Bool { !library.activities.isEmpty || settings.preparingModel }

    private var mood: WagMood {
        if isWriting { return .macWrites }
        if sync.phase != nil { return .listening }
        if phone.collector == .iPhone { return .listening }
        return client.state == .ready ? .hello : .noDevice
    }

    private var text: String {
        if phone.collector == .iPhone { return "Your iPhone collects" }
        return client.state == .ready ? "Pendant connected" : "No Pendant connected"
    }

    var body: some View {
        HStack(spacing: 10) {
            if showsWag { Wag(mood: mood, size: 30, seat: true) }
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(.caption.weight(.semibold)).foregroundStyle(Color.lookInk)
                below
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Settings: turn Wag off, and open the welcome tour again.
struct LookSettingsSection: View {
    @AppStorage(WagSwitch.key) private var showsWag = true
    @AppStorage(TourStore.openKey) private var tourIsOpen = false

    var body: some View {
        Section {
            Toggle("Show Wag", isOn: $showsWag)
            Button("Welcome Tour") { tourIsOpen = true }
        } header: { Text("Look") } footer: {
            Text("Wag is the speech bubble that shows the state of the app. Without Wag, the app shows the same facts as plain text.")
        }
    }
}

/// For pictures of the app with a made-up library: `-madeUpPicture <file>` writes each window of the app as a PNG
/// file after a moment, and ends the app. macOS does not let an agent take a picture of the screen, and this needs
/// no permission, because the app draws its own windows. Only in a debug build.
struct MadeUpPicture: ViewModifier {
    @EnvironmentObject private var navigation: AppNavigation
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        #if DEBUG
        content.task {
            guard let file = UserDefaults.standard.string(forKey: "madeUpPicture") else { return }
            // -madeUpPage day|live|speakers|pendant|record|settings: the page of the picture.
            if let page = UserDefaults.standard.string(forKey: "madeUpPage") {
                if page == "settings" { openSettings() } else if let place = Destination(rawValue: page) { navigation.destination = place }
            }
            // -madeUpStyle light|dark: the picture does not depend on the setting of this Mac.
            switch UserDefaults.standard.string(forKey: "madeUpStyle") {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            default: break
            }
            try? await Task.sleep(for: .seconds(UserDefaults.standard.double(forKey: "madeUpPictureAfter").nonZero ?? 4))
            for (number, window) in NSApp.windows.filter({ $0.isVisible && $0.frame.width > 200 }).sorted(by: { $0.frame.width > $1.frame.width }).enumerated() {
                let url = URL(fileURLWithPath: number == 0 ? file : file.replacingOccurrences(of: ".png", with: "-\(number).png"))
                try? Self.picture(of: window)?.representation(using: .png, properties: [:])?.write(to: url)
            }
            NSApp.terminate(nil)
        }
        #else
        content
        #endif
    }
}

#if DEBUG
extension MadeUpPicture {
    /// The views draw themselves into the picture. This needs no permission, but it is not the screen: the glass of
    /// the sidebar and of the toolbar is missing or flat. macOS lets no program read the screen without the permission
    /// of the person, also not its own window, so a true picture must be taken by hand.
    @MainActor static func picture(of window: NSWindow) -> NSBitmapImageRep? {
        guard let view = window.contentView?.superview ?? window.contentView else { return nil }
        let scale = window.backingScaleFactor, size = view.bounds.size
        guard let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              NSGraphicsContext(bitmapImageRep: picture) != nil else { return nil }
        picture.size = size
        view.cacheDisplay(in: view.bounds, to: picture)
        return picture
    }
}
#endif

private extension Double {
    var nonZero: Double? { self == 0 ? nil : self }
}

extension View {
    /// A card of the recording page.
    func lookCard() -> some View {
        background(Color.lookSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.lookLine, lineWidth: 1) }
    }
}

extension Text {
    /// The title of a card.
    func lookCardTitle() -> some View { font(.system(.title3, design: .serif).weight(.semibold)).foregroundStyle(Color.lookInk) }
}

import ChinwaggleUI
import PendantKit
import SwiftUI

/// The welcome tour of the Mac app. It opens one time for an empty library, and again from the Help menu.
/// It starts nothing itself: no Bluetooth, no download. Its buttons open the place where the person decides.
enum Welcome {
    static let collector = "collector"
    static let recorder = "recorder"
    static let text = "text"

    static let steps: [TourStep] = [
        TourStep(id: "welcome", mood: .hello, wagSays: "Hello. I\u{2019}m Wag.", title: "I love a good chinwag.", lines: [
            .init("waveform", "Chinwaggle keeps your conversations and turns them into text you can read and search."),
            .init("hand.wave", "This takes about a minute. You can skip any step and come back to it.")
        ], button: "Show me around"),
        TourStep(id: "what", mood: .listening, wagSays: "You talk. I listen.", title: "What Chinwaggle does", lines: [
            .init("dot.radiowaves.left.and.right", "Your recorder captures the conversation."),
            .init("text.alignleft", "This Mac writes the text and works out who spoke."),
            .init("sparkles", "It can write a summary, with decisions and action items."),
            .init("magnifyingglass", "You read, listen and search in the Library.")
        ]),
        TourStep(plain: "privacy", title: "Where your recordings are", lines: [
            .init("folder", "On this Mac, in a folder on its disk.")
        ] + (CloudRights.ofThisApp == nil ? [] : [.init("icloud", "If your iPhone collects: on the way, in your own iCloud storage, locked with a key that only your devices have.")]) + [
            .init("person.crop.circle.badge.xmark", "No account, and no recorder company\u{2019}s cloud."),
            .init("cpu", "This Mac writes the text itself."),
            .init("network.slash", "Online services stay off unless you turn one on in Settings. The sidebar shows which it is.")
        ]),
        TourStep(id: collector, mood: .macWrites, wagSays: "Who fetches the recordings?", title: "This Mac or your iPhone", lines: [
            .init("desktopcomputer", "This Mac can collect from the Pendant over Bluetooth."),
            .init("iphone", "Or your iPhone collects all day and passes the recordings to this Mac. Then this Mac leaves Bluetooth alone."),
            .init("gearshape", "Choose in Settings, under \u{201C}Recordings come from\u{201D}. The link with your iPhone is there too.")
        ], button: "Open Settings", hasAction: true),
        TourStep(id: recorder, mood: .noDevice, wagSays: "Now, something to listen with.", title: "Your recorder", lines: [
            .init("dot.radiowaves.left.and.right", "If this Mac collects, the Pendant page finds your Pendant. macOS asks for Bluetooth at that point."),
            .init("iphone", "If your iPhone collects, add the recorder in the iPhone app.")
        ], button: "Show the Pendant page", hasAction: true),
        TourStep(id: text, mood: .macWrites, wagSays: "I type with one chin.", title: "Text on this Mac", lines: [
            .init("arrow.down.circle", "Writing the text needs a speech model on this Mac. Nothing downloads until you click."),
            .init("gearshape", "Pick the model and your languages in Settings.")
        ], button: "Open Settings", hasAction: true),
        TourStep(id: "first", mood: .done, wagSays: "That\u{2019}s us.", title: "Your first recording", lines: [
            .init("mouth", "Say something near your recorder."),
            .init("list.bullet", "It shows up in the Library, and the text follows."),
            .init("questionmark.circle", "You can open this tour again from the Help menu.")
        ], button: "Start")
    ]
}

/// Shows the tour as a sheet over the main window.
struct WelcomeTour: ViewModifier {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var navigation: AppNavigation
    @Environment(\.openSettings) private var openSettings
    @AppStorage(TourStore.openKey) private var isOpen = false

    func body(content: Content) -> some View {
        content
            // Only a loaded library can say that it is empty. Before that, a person with recordings would get the tour.
            .onChange(of: library.hasLoaded, initial: true) { _, loaded in
                if UserDefaults.standard.string(forKey: "madeUpWelcome") != nil { isOpen = true } // -madeUpWelcome <step>, for pictures
                else if loaded, library.errorMessage == nil { TourStore.openAtFirstStart(hasData: !library.recordings.isEmpty) }
            }
            .sheet(isPresented: $isOpen) {
                TourView(steps: Welcome.steps, startAt: UserDefaults.standard.string(forKey: "madeUpWelcome"), act: { step, done in
                    switch step.id {
                    case Welcome.collector, Welcome.text: openSettings()
                    case Welcome.recorder: navigation.destination = .pendant
                    default: break
                    }
                    done()
                }, finish: { _ in isOpen = false })
            }
    }
}

/// Help menu: open the tour again.
struct WelcomeCommands: Commands {
    @AppStorage(TourStore.openKey) private var isOpen = false

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Welcome Tour") { isOpen = true }
        }
    }
}

import ChinwaggleUI
import SwiftUI

/// The welcome tour of the iPhone app. It opens one time for a person without a link to a Mac, and again when
/// `TourStore.openKey` is set. It asks for no permission itself: the camera is asked by the link screen, at the tap.
enum Welcome {
    static let link = "link"

    @MainActor static var steps: [TourStep] { first + [privacy(iCloud: CloudPhone.isAvailable), CloudPhone.isAvailable ? cloudStep : codeStep] + last }

    private static let first: [TourStep] = [
        TourStep(id: "welcome", mood: .hello, wagSays: "Hello. I\u{2019}m Wag.", title: "I love a good chinwag.", lines: [
            .init("waveform", "Chinwaggle keeps your conversations and turns them into text you can read and search."),
            .init("hand.wave", "This takes about a minute. You can skip any step and come back to it.")
        ], button: "Show me around"),
        TourStep(id: "what", mood: .listening, wagSays: "You talk. I listen.", title: "What the app does", lines: [
            .init("dot.radiowaves.left.and.right", "Your recorder captures the conversation."),
            .init("iphone", "This iPhone collects the recordings and passes them to your Mac."),
            .init("desktopcomputer", "Your Mac writes the text and works out who spoke."),
            .init("magnifyingglass", "You read, listen and search here.")
        ])
    ]

    private static func privacy(iCloud: Bool) -> TourStep {
        TourStep(plain: "privacy", title: "Where your recordings are", lines: [
            .init("desktopcomputer", "On your Mac, in a folder on its disk."),
            .init("iphone", "On this iPhone, until the Mac has them.")
        ] + (iCloud ? [.init("icloud", "On the way between them, in your own iCloud storage, locked with a key that only your devices have.")] : []) + [
            .init("person.crop.circle.badge.xmark", "No account, and no recorder company\u{2019}s cloud."),
            .init("network.slash", "The Mac writes the text itself. Online services stay off unless you turn one on, on the Mac.")
        ])
    }

    /// Nothing to do: the link sets itself up.
    private static let cloudStep =
        TourStep(id: "icloud", mood: .macNotReached, wagSays: "I\u{2019}ll find your Mac.", title: "Your Mac", lines: [
            .init("desktopcomputer", "Open Chinwaggle on your Mac. The two find each other by themselves."),
            .init("icloud", "They use your own iCloud storage, so both need the same Apple Account."),
            .init("lock", "What goes through iCloud is locked with a key that only your devices have."),
            .init("switch.2", "You can turn this off on the State screen.")
        ])

    private static let codeStep =
        TourStep(id: link, mood: .macNotReached, wagSays: "Where is your Mac?", title: "Link with your Mac", lines: [
            .init("qrcode.viewfinder", "On your Mac, open Settings and show the link code. Scan it here, or paste it."),
            .init("camera", "Scanning needs the camera. It is used for the code and nothing else."),
            .init("point.3.connected.trianglepath.dotted", "The two talk over Tailscale. Keep it on for both.")
        ], button: "Link now", hasAction: true)

    private static let last: [TourStep] = [
        TourStep(id: "recorder", mood: .noDevice, wagSays: "Now, something to listen with.", title: "Your recorder", lines: [
            .init("dot.radiowaves.left.and.right", "A Pendant. The iPhone asks for Bluetooth the first time it looks for one."),
            .init("eyeglasses", "Glasses, for personal notes. The iPhone asks for the microphone at your first note."),
            .init("slider.horizontal.3", "Both are on the State screen, at the top of the list.")
        ]),
        TourStep(id: "first", mood: .done, wagSays: "That\u{2019}s us.", title: "Your first recording", lines: [
            .init("mouth", "Say something near your recorder."),
            .init("list.bullet", "It shows up in the list. The text follows once your Mac has written it."),
            .init("arrow.uturn.backward", "You can open this tour again from the State screen.")
        ], button: "Start")
    ]
}

/// Shows the tour over the app. Put it on the first screen.
struct WelcomeTour: ViewModifier {
    @ObservedObject var model: AppModel
    @AppStorage(TourStore.openKey) private var isOpen = false
    @State private var showsLink = false
    @State private var afterLink: (() -> Void)?

    /// -madeUpWalk <seconds>: the tour goes on by itself, for a video in the simulator.
    private static var walk: Double? {
        let seconds = UserDefaults.standard.double(forKey: "madeUpWalk")
        return seconds > 0 ? seconds : nil
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                if UserDefaults.standard.string(forKey: "madeUpWelcome") != nil { isOpen = true } // -madeUpWelcome <step>, for the simulator
                else {
                    // The link through iCloud is there from the first start, so it says nothing about the person.
                    TourStore.openAtFirstStart(hasData: model.library.hasLibrary || model.hasCode)
                    if !isOpen { model.askForNotifications() } // no tour: the question does not wait
                }
            }
            .fullScreenCover(isPresented: $isOpen) {
                TourView(steps: Welcome.steps, startAt: UserDefaults.standard.string(forKey: "madeUpWelcome"), walk: Self.walk, act: { step, done in
                    guard step.id == Welcome.link else { return done() }
                    afterLink = done
                    showsLink = true
                }, finish: { _ in
                    isOpen = false
                    model.askForNotifications() // it waited for the end of the tour
                })
                .sheet(isPresented: $showsLink, onDismiss: { afterLink?(); afterLink = nil }) { LinkView(model: model) }
            }
    }
}

/// State screen: open the tour again, and turn Wag off.
struct LookEntries: View {
    @AppStorage(TourStore.openKey) private var tourIsOpen = false
    @AppStorage(WagSwitch.key) private var showsWag = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button("Welcome tour") {
            dismiss()
            // The tour covers the whole screen, and iOS shows it only after this sheet is gone.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { tourIsOpen = true }
        }
        Toggle("Show Wag", isOn: $showsWag)
    }
}

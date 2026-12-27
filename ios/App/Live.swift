import Domain
import Foundation
import PendantKit
import SwiftUI

/// Live audio from the Pendant to the Mac. It gets a copy of each page after the page was stored. It cannot reach the
/// uploads or the freeing, and nothing here confirms a page.
@MainActor
final class Live: ObservableObject {
    @Published private(set) var state = LiveSender.State.ended
    @Published private(set) var isOn = false
    var note: (String) -> Void = { _ in }

    private let sender: LiveSender
    private var source = PendantStreamSource()
    private var ticking: Task<Void, Never>?

    init(send: @escaping @Sendable (LiveRequest) async -> LiveSender.Reply) { sender = LiveSender(send: send) }

    /// The iPhone must collect, and know the Mac.
    static func mayStart(step: WakePlan.Step, link: PhoneLinkCode?, pendant: PendantClientState?) -> Bool {
        step == .collect && link != nil && pendant == .ready
    }

    /// Only when the person presses the button.
    func start() {
        guard !isOn else { return }
        source = PendantStreamSource()
        sender.start(now: .now)
        note("live: start")
        show()
        ticking = Task { [weak self] in
            while !Task.isCancelled, let self, isOn {
                await tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Ends only the live audio. The Pendant keeps recording, and the collecting goes on.
    func stop() async {
        await sender.stop(now: .now)
        show()
    }

    func take(_ page: PendantPageIngestion) {
        guard isOn else { return }
        sender.take(source.take(page, now: .now), now: .now)
        show()
        Task { await tick() } // in the background, iOS gives time only when a page comes
    }

    private func tick() async {
        await sender.tick(now: .now)
        show()
    }

    private func show() {
        let old = state
        if state != sender.state { state = sender.state }
        if isOn != sender.isOn { isOn = sender.isOn }
        if !isOn { (ticking, _) = (nil, ticking?.cancel()) }
        if old != state { note("live: \(Self.text(state).lowercased())") }
    }

    static func text(_ state: LiveSender.State) -> String {
        switch state {
        case .live: "Live"
        case .catchingUp(let minutes): "Catching up: about \(minutes) min of older audio"
        case .noNewAudio: "No new audio"
        case .wrongClock: "The clock of the Pendant is wrong"
        case .macDoesNotAnswer: "The Mac does not answer"
        case .macTooOld: "Update Chinwaggle on your Mac"
        case .ended: "Ended"
        }
    }
}

/// The red bar during a session. A sheet covers the screen below it, so each sheet has its own.
private struct LiveBar: ViewModifier {
    @ObservedObject var live: Live

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if live.isOn {
                HStack {
                    VStack(alignment: .leading) {
                        Text(Live.text(live.state)).font(.headline)
                        Text("The Pendant keeps recording after Stop.").font(.caption)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    Button("Stop") { Task { await live.stop() } }.buttonStyle(.bordered).tint(.white)
                }
                .foregroundStyle(.white)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.red.ignoresSafeArea(edges: .top))
            }
        }
    }
}

extension View {
    func liveBar(_ live: Live) -> some View { modifier(LiveBar(live: live)) }
}

/// "Go live" on the main screen.
struct GoLiveButton: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: Live

    var body: some View {
        if !live.isOn, model.hasLink {
            Button("Go live", systemImage: "dot.radiowaves.left.and.right") { live.start() }
                .disabled(!Live.mayStart(step: model.step, link: model.uploader?.link, pendant: model.collector?.client.state))
                .accessibilityHint("Your Mac then shows the text while people speak.")
        }
    }
}

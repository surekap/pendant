import PendantKit
import SwiftUI
import UIKit

/// The red bar during a recording, on each screen and sheet.
private struct GlassesBar: ViewModifier {
    @ObservedObject var glasses: Glasses

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if glasses.isOn {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Glasses.text(glasses.state, isSilent: glasses.isSilent, wasHeard: glasses.wasHeard)).font(.headline).lineLimit(1).minimumScaleFactor(0.6) // a third line would cover the title below
                        HStack {
                            Text(ClockTime.place(glasses.seconds)).font(.caption.monospacedDigit())
                            if glasses.state == .recording, !glasses.isSilent { SoundLevel(level: glasses.level) } else {
                                Text(glasses.state != .recording ? "Saved on this iPhone" : glasses.wasHeard ? "Still recording" : "Speak. If this stays, stop and try again.").font(.caption).lineLimit(1).minimumScaleFactor(0.6)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    Button("Stop") { Task { await glasses.stop() } }.buttonStyle(.bordered).tint(.white)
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
    func glassesBar(_ glasses: Glasses) -> some View { modifier(GlassesBar(glasses: glasses)) }
}

/// Shows that the microphone hears something.
private struct SoundLevel: View {
    let level: Float
    private static let bars = 28

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<Self.bars, id: \.self) { place in
                Capsule().frame(maxWidth: 6).frame(height: 16).opacity(level > Float(place) / Float(Self.bars) ? 1 : 0.3)
            }
        }
        .animation(.easeOut(duration: 0.2), value: level)
        .accessibilityHidden(true)
    }
}

/// The button and the recordings of the glasses, in the list of the main screen.
struct GlassesSection: View {
    @ObservedObject var model: AppModel
    @ObservedObject var glasses: Glasses
    @ObservedObject var clips: ClipTexts
    @ObservedObject var quick: QuickTextMaker
    @ObservedObject var player: Player
    @State private var asksDelete: SoundRecording?

    var body: some View {
        Section {
            if !glasses.isOn { Button("Record with glasses", systemImage: "eyeglasses") { Task { await glasses.press() } } }
            if let problem = glasses.problem {
                HStack(alignment: .top) {
                    Problem(text: problem)
                    Spacer(minLength: 0)
                    Button("Close", systemImage: "xmark") { glasses.problem = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            ForEach(glasses.recordings) { recording in
                row(recording)
                    .swipeActions {
                        Button("Delete", systemImage: "trash") { asksDelete = recording }.tint(.red)
                        share(recording).tint(.blue)
                    }
                    .contextMenu {
                        share(recording)
                        Button("Delete", systemImage: "trash", role: .destructive) { asksDelete = recording }
                    }
            }
        } header: { if !glasses.recordings.isEmpty { Text("Glasses") } } footer: {
            if !glasses.recordings.isEmpty { Text("These recordings are only on this iPhone. Tap one to see its text.") }
        }
        .confirmationDialog("Which headset are your glasses?", isPresented: .init(get: { glasses.choices != nil }, set: { if !$0 { glasses.choices = nil } }), titleVisibility: .visible) {
            ForEach(glasses.choices ?? []) { headset in Button(headset.name) { glasses.choose(headset) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The app records only with this one.") }
        .clipDeletion($asksDelete, glasses, player)
    }

    /// Not a `ShareLink`: in a swipe, its sheet does not stay open. See `GlassesSharing`.
    private func share(_ recording: SoundRecording) -> some View {
        Button("Share sound", systemImage: "square.and.arrow.up") { Task { await glasses.share(recording, playing: player.file) } }
    }

    private func row(_ recording: SoundRecording) -> some View {
        let isPlaying = player.id == recording.id.uuidString && player.isPlaying, lines = clips.lines(of: recording.id)
        return NavigationLink(value: LibraryView.Place.clip(recording.id)) {
            RowLayout {
                Text(ClockTime.text(recording.start)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(ClipTexts.text(clips.check(of: recording.id), hasText: !lines.isEmpty))
                    if let first = lines.first { HStack(alignment: .firstTextBaseline, spacing: 6) { DraftMark(); Text(first.text).lineLimit(2) }.font(.subheadline) }
                    Group {
                        if let status = clips.status(of: recording.id).text { Text(status) }
                        if recording.damaged > 0 { Text("Parts that cannot be read: \(recording.damaged)") }
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Text(ClockTime.short(recording.audio)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                if glasses.preparing == recording.id { ProgressView() } else {
                    Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.circle.fill" : "play.circle") {
                        if isPlaying { player.pause() } else { model.play(recording) }
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
        }
    }
}

/// Asks before the only copy goes.
private struct ClipDeletion: ViewModifier {
    @Binding var asked: SoundRecording?
    let glasses: Glasses
    let player: Player

    func body(content: Content) -> some View {
        content.alert("Delete this recording?", isPresented: .init(get: { asked != nil }, set: { if !$0 { asked = nil } }), presenting: asked) { recording in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if player.id == recording.id.uuidString { player.stop() }
                Task { await glasses.delete(recording) }
            }
        } message: { _ in Text("This is the only copy of the sound, and its draft text goes too. They cannot be brought back.") }
    }
}

extension View {
    func clipDeletion(_ asked: Binding<SoundRecording?>, _ glasses: Glasses, _ player: Player) -> some View { modifier(ClipDeletion(asked: asked, glasses: glasses, player: player)) }
}

struct SharedSound: Identifiable {
    let file: URL
    var id: String { file.path }
}

/// The share sheet of iOS.
private struct ShareSheet: UIViewControllerRepresentable {
    let file: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [file], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// On the whole screen and not on the list section: there, the sheet closed again when the row changed.
private struct GlassesSharing: ViewModifier {
    @ObservedObject var glasses: Glasses

    func body(content: Content) -> some View {
        content.sheet(item: $glasses.shared) { ShareSheet(file: $0.file).presentationDetents([.medium, .large]) }
    }
}

extension View {
    func glassesSharing(_ glasses: Glasses) -> some View { modifier(GlassesSharing(glasses: glasses)) }
}

/// The main screen does not look at the player itself, so without this the bar came only at its next change.
struct PlayBarWhenNeeded: View {
    @ObservedObject var player: Player
    var body: some View { if player.id != nil || player.problem != nil { PlayBar(player: player) } }
}

/// The headset, on the State screen.
struct GlassesState: View {
    @ObservedObject var glasses: Glasses
    @AppStorage(Glasses.callModeKey) private var isCallMode = false

    var body: some View {
        if let headset = glasses.headset {
            Section {
                LabeledContent("Headset", value: headset.name)
                Button("Choose another one") { glasses.forgetHeadset() }.disabled(glasses.isOn)
            } header: { Text("Glasses") } footer: { Text("After \u{201C}Choose another one\u{201D}, the next recording asks which headset are your glasses.") }
            Section { Toggle("Test: record as in a phone call", isOn: $isCallMode).disabled(glasses.isOn) } footer: {
                Text("Only for a test, when a recording has no voice. iOS then takes the sound of the glasses in another way. Other sound can be less loud during the recording.")
            }
        }
    }
}

extension AppModel {
    func play(_ recording: SoundRecording, from line: QuickText.Line, in store: SoundPartStore) {
        Task {
            let anchors = await Task.detached(priority: .userInitiated) { store.anchors(of: recording.id) }.value
            play(recording, from: QuickSound.place(of: line, in: anchors))
        }
    }

    func play(_ recording: SoundRecording, from start: TimeInterval? = nil) {
        player.play(recording.id.uuidString, title: "Glasses recording", from: start) { [glasses, player] in try await glasses.wav(recording, playing: player.file) }
    }

    func makeGlasses() -> Glasses {
        #if targetEnvironment(simulator)
        let glasses = MadeUpGlasses.what == nil ? Glasses() : MadeUpGlasses.make()
        #else
        let glasses = Glasses()
        #endif
        glasses.note = { [journal] in journal.note($0) }
        glasses.willStart = { [player] in player.stop() }
        glasses.looked = { [clips] in clips.take($0, in: $1) }
        glasses.turned = { [clips] in clips.lookAgain() }
        clips.isRecording = { [weak glasses] in glasses?.isOn == true }
        player.block = { [weak glasses] in glasses?.isOn == true ? "Stop the glasses recording first." : nil }
        return glasses
    }
}

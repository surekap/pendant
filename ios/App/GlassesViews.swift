import PendantKit
import SwiftUI
import UIKit

/// The red bar during a recording, on each screen and sheet.
private struct GlassesBar: ViewModifier {
    @ObservedObject var glasses: Glasses

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if glasses.isOn, !glasses.isForLive {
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

/// The button that records with the glasses. The recordings are in the list with all others.
struct GlassesSection<More: View>: View {
    @ObservedObject var glasses: Glasses
    @ViewBuilder var more: More

    var body: some View {
        Section {
            if !glasses.isOn {
                Button("Record a personal note", systemImage: "eyeglasses") { Task { await glasses.press() } }
                    .accessibilityLabel("Record a personal note with glasses")
            }
            if let problem = glasses.problem {
                HStack(alignment: .top) {
                    Problem(text: problem)
                    Spacer(minLength: 0)
                    Button("Close", systemImage: "xmark") { glasses.problem = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            more
            if glasses.unreadable > 0 { Problem(text: "Recordings that cannot be read: \(glasses.unreadable). Their files stay on this iPhone.") }
        } footer: {
            if !glasses.isOn { Text("The glasses record mainly you. For conversations, use the Pendant.") }
        }
        .confirmationDialog("Which headset are your glasses?", isPresented: .init(get: { glasses.choices != nil }, set: { if !$0 { glasses.choices = nil } }), titleVisibility: .visible) {
            ForEach(glasses.choices ?? []) { headset in Button(headset.name) { glasses.choose(headset) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The app records only with this one.") }
    }
}

/// Asks before the sound goes.
private struct ClipDeletion: ViewModifier {
    @Binding var asked: SoundRecording?
    let hasLink: Bool
    let glasses: Glasses
    let player: Player

    func body(content: Content) -> some View {
        content.alert("Delete this personal note?", isPresented: .init(get: { asked != nil }, set: { if !$0 { asked = nil } }), presenting: asked) { recording in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if player.id == recording.id.uuidString { player.stop() }
                Task { await glasses.delete(recording) }
            }
        } message: { _ in Text("Its sound and its text are deleted on this iPhone\(hasLink ? " and on the Mac" : ""). They cannot be brought back.") }
    }
}

extension View {
    func clipDeletion(_ asked: Binding<SoundRecording?>, _ model: AppModel) -> some View { modifier(ClipDeletion(asked: asked, hasLink: model.hasLink, glasses: model.glasses, player: model.player)) }
}

struct SharedSound: Identifiable {
    let file: URL
    var id: String { file.path }
}

/// The share sheet of iOS.
struct ShareSheet: UIViewControllerRepresentable {
    let file: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [file], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// On the whole screen and not on the list section: there, the sheet closed again when the row changed.
private struct GlassesSharing: ViewModifier {
    @ObservedObject var glasses: Glasses

    func body(content: Content) -> some View {
        content.sheet(item: $glasses.shared) { ShareSheet(file: $0.file).presentationDetents([.medium, .large]) }
            .alert("That did not work", isPresented: .init(get: { glasses.failure != nil }, set: { if !$0 { glasses.failure = nil } }), presenting: glasses.failure) { _ in Button("OK") {} } message: { Text($0) }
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

extension AppModel {
    func play(_ recording: SoundRecording, from line: QuickText.Line, in store: SoundPartStore) {
        Task {
            let anchors = await Task.detached(priority: .userInitiated) { store.anchors(of: recording.id) }.value
            play(recording, from: QuickSound.place(of: line, in: anchors))
        }
    }

    func play(_ recording: SoundRecording, from start: TimeInterval? = nil) {
        player.play(recording.id.uuidString, title: LibraryDays.Sound.title, from: start) { [glasses, player] in try await glasses.wav(recording, playing: player.file) }
    }

    func makeGlasses() -> Glasses {
        #if targetEnvironment(simulator)
        let glasses = MadeUpGlasses.what == nil ? Glasses() : MadeUpGlasses.make()
        #else
        let glasses = Glasses()
        #endif
        glasses.note = { [journal] in journal.note($0) }
        glasses.willStart = { [weak self, player] in
            self?.assistant.makeWay()
            player.stop()
        }
        glasses.looked = { [weak self] recordings, store in
            guard let self else { return }
            clips.take(recordings, in: store)
            Task { await self.sounds.take(recordings.map(\.id)) }
        }
        glasses.willDelete = { [weak self] in try self?.sounds.willDelete($0) }
        glasses.deleted = { [library] in library.refresh() }
        glasses.turned = { [weak self, weak glasses, clips] in
            clips.lookAgain()
            if let glasses, !glasses.isOn { self?.live.ended(LiveDevice.glassesID, problem: glasses.problem) }
        }
        glasses.sound = { [weak self] in self?.live.take($0, from: LiveDevice.glassesID) }
        glasses.goes = { [weak self] in self?.live.remove(DateInterval(start: $0.start, end: max($0.start, $0.end)), of: LiveDevice.glassesID) }
        clips.running = { [weak glasses] in glasses?.running }
        clips.isRecording = { [weak self, weak glasses] in glasses?.isOn == true || self?.live.isBusy == true || self?.assistant.isHearing == true } // the live text needs the engine
        player.block = { [weak self, weak glasses] in glasses?.isOn == true ? "Stop the personal note first." : self?.assistant.isHearing == true ? "End your question first." : nil }
        return glasses
    }

    func makeSounds() -> SoundLink {
        let sounds = SoundLink(parts: glasses.store, folder: Storage.notes) { [weak self] in self?.glasses.running }
        sounds.note = { [journal] in journal.note($0) }
        sounds.deletedOnTheMac = { [weak self] in
            await self?.glasses.deletedOnTheMac($0)
            self?.assistant.deletedOnTheMac($0)
        }
        sounds.changed = { [weak self] in
            self?.uploader?.sounds.lookAgain()
            self?.uploader?.send()
        }
        files.importAgain = { [weak self] in self?.importAgain($0) }
        sounds.statesCame = { [files] in await files.statesCame($0) }
        files.changed = { [weak self] in
            guard let self else { return }
            sounds.changed()
            if sounds.macTakesSound != true { library.refresh() } // it asks the Mac
        }
        library.beforeLibrary = { [weak self] in await self?.sounds.talk($0) }
        return sounds
    }

    /// The uploader sends all sound that `SoundLink` knows.
    func connect(_ uploader: Uploader) {
        sounds.open()
        uploader.sounds.isAllowed = { [weak self] in self?.sounds.macTakesSound == true }
        uploader.sounds.macHasNoInbox = { [weak self] in self?.sounds.macHasNoInbox() }
        uploader.sounds.answered = { [weak self] in Task { await self?.sounds.look(); await self?.files.look() } }
        sounds.sources[SoundLink.imports] = files.source
        sounds.sources[SoundLink.assistant] = assistantSource
        uploader.sounds.sources = sounds.sources
    }

    /// The row of this recording is gone on the Mac, and nobody deleted it.
    func importAgain(_ id: UUID) {
        guard let link = uploader?.link else { return }
        Task {
            if let wrong = await sounds.importAgain(id, MacClient(link)) { glasses.failure = wrong }
            library.refresh()
        }
    }
}

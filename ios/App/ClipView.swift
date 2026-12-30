import ChinwaggleUI
import Domain
import PendantKit
import SwiftUI

/// One glasses recording: the check of its sound, its draft text, and the player.
struct ClipView: View {
    let model: AppModel
    @ObservedObject var glasses: Glasses
    @ObservedObject var clips: ClipTexts
    @ObservedObject var quick: QuickTextMaker
    @ObservedObject var link: SoundLink
    let player: Player
    let id: UUID
    @State private var asksDelete: SoundRecording?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let recording = glasses.recordings.first(where: { $0.id == id }) { content(recording) } else {
                ContentUnavailableView("This recording was deleted", systemImage: "waveform")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .clipDeletion($asksDelete, model)
        .onChange(of: glasses.recordings.contains { $0.id == id }) { _, isThere in if !isThere { dismiss() } }
    }

    private func content(_ recording: SoundRecording) -> some View {
        let lines = clips.lines(of: id)
        return LookList {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LibraryDays.Sound.title).font(.system(.title2, design: .serif).bold()).foregroundStyle(Color.lookInk)
                    Text("\(recording.start.formatted(.dateTime.weekday().day().month())) · \(ClockTime.clock(recording.start)) · \(ClockTime.short(recording.audio))")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(SoundLink.place(link.progress[id], hasLink: model.hasLink, macTakesSound: link.macTakesSound)).font(.footnote).foregroundStyle(.secondary)
                    if recording.damaged > 0 { Text("Parts that cannot be read: \(recording.damaged)").font(.footnote).foregroundStyle(.secondary) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label(ClipTexts.text(clips.check(of: id), hasText: !lines.isEmpty), systemImage: "waveform").font(.headline)
                    if let detail = clips.check(of: id).flatMap(ClipTexts.detail) { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                }
                if let problem = glasses.problem { Problem(text: problem) }
            }
            .listRowSeparator(.hidden)
            Section {
                ForEach(lines) { line in DraftLine(line: line, allowed: { model.library.mayShare(id) }) { model.play(recording, from: line, in: glasses.store) } }
                status
                DraftButtons(lines: lines, allowed: { model.library.mayShare(id) })
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DRAFT").font(.headline).accessibilityLabel("Draft")
                    if !lines.isEmpty { Text("Made on this iPhone. It can have mistakes. Hindi and Telugu are in Latin letters.").font(.footnote) }
                }
                .foregroundStyle(.primary).textCase(nil).frame(maxWidth: .infinity, alignment: .leading)
            }
            .listRowSeparator(.hidden)
            Section {
                if model.hasLink, link.progress[id]?.place == RecordingState.Place.notInLibrary {
                    Button("Put it in the library of the Mac again", systemImage: "arrow.uturn.backward") { model.importAgain(id) }
                }
                // Older drafts never go out: `AssistantSources.drafts`.
                if !lines.isEmpty, recording.start > .now.addingTimeInterval(-AssistantSources.drafts) {
                    Button("Ask about this recording", systemImage: "bubble.left.and.text.bubble.right") {
                        model.assistant.attach(id, title: LibraryDays.Sound.title, start: recording.start)
                        AssistantStart.shared.open()
                    }
                }
                Button("Share sound", systemImage: "square.and.arrow.up") { Task { await glasses.share(recording, playing: player.file) { model.library.mayShare(id) } } }.disabled(glasses.preparing != nil || !model.library.mayShare(id))
                Button("Delete", systemImage: "trash", role: .destructive) { asksDelete = recording }
            }
            .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .bottom) { PlayBar(player: player, id: id.uuidString) { model.play(recording) } }
    }

    /// Why there is no text, and the way to it.
    @ViewBuilder private var status: some View {
        let status = clips.status(of: id)
        switch status {
        case .done: EmptyView()
        case .waits, .cannot: words(status)
        case .noText:
            VStack(alignment: .leading, spacing: 8) {
                words(status)
                if quick.canMake { Button("Try to make a draft") { clips.make(id) }.buttonStyle(.borderless) }
            }
        case .fileComes: HStack(spacing: 12) { ProgressView(); words(status) }
        case .making:
            HStack {
                ProgressView()
                words(status)
                Spacer()
                Button("Stop") { clips.stop() }.buttonStyle(.borderless)
            }
        case .off, .needsFile:
            VStack(alignment: .leading, spacing: 8) {
                words(status)
                if let problem = quick.downloadProblem { Problem(text: problem) }
                Text("The iPhone can make a quick draft of your recordings. The sound stays on this iPhone."
                    + (quick.language?.mustDownload == true ? " It must first download a language file from Apple." : "")
                    + (quick.language?.isOnlyEnglish == true ? " Drafts on this iPhone are only for English." : ""))
                Button(quick.language?.mustDownload == true ? "Download" : "Turn on drafts") { model.turnOnDrafts() }.buttonStyle(.borderless)
            }
        case .lowPower, .stopped, .problem:
            VStack(alignment: .leading, spacing: 8) {
                words(status)
                Button("Make the draft") { clips.make(id) }.buttonStyle(.borderless)
            }
        }
    }

    private func words(_ status: ClipStatus) -> some View { Text(status.text ?? "").monospacedDigit().foregroundStyle(.secondary) }
}

extension ClipTexts {
    /// The numbers of the check in plain words. Nil when there is nothing to add.
    static func detail(_ check: SoundCheck) -> String? {
        guard !isEmpty(check) else { return "Almost nothing can be heard in this recording. The glasses sent no voice." }
        func whole(_ seconds: TimeInterval) -> Int { Int(seconds.rounded()) }
        let all = whole(check.seconds), speech = [.speech, .quietSpeech].contains(check.result) ? check.speech.map(whole) ?? 0 : 0, silent = whole(check.silent)
        let parts = [speech > 0 ? "Speech in about \(speech) of \(all) seconds." : nil, silent > 0 ? "Silence in about \(silent) of \(all) seconds." : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

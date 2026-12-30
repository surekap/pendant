import Domain
import ChinwaggleUI
import SwiftUI

/// One recording: its sound, its text, the notes and the tasks.
struct RecordingView: View {
    enum Part: String, CaseIterable { case text = "Text", notes = "Notes", tasks = "Tasks" }

    @ObservedObject var model: AppModel
    @ObservedObject var library: LibraryStore
    @ObservedObject var player: Player
    @ObservedObject var quick: QuickTextMaker
    @ObservedObject var clips: ClipTexts
    @ObservedObject var link: SoundLink
    let id: UUID
    @State private var job = QuickPages.looking
    @Environment(\.dismiss) private var dismiss
    @State private var part = Part.text
    @State private var title = ""
    @State private var showsTitle = false
    @State private var asksDelete = false
    @State private var wrong: String?

    var body: some View {
        Group {
            if let recording = library.recording(id) { content(recording) } else {
                ContentUnavailableView("This recording is gone", systemImage: "trash", description: Text("It was deleted."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        #if targetEnvironment(simulator)
        .onAppear { part = MadeUpStart.part ?? part }
        #endif
        .alert("The change was not saved", isPresented: .init(get: { wrong != nil }, set: { if !$0 { wrong = nil } })) { Button("OK") {} } message: { Text(wrong ?? "") }
    }

    private func content(_ recording: LibraryRecording) -> some View {
        LookList {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(recording.title.isEmpty ? "No title" : recording.title).font(.system(.title2, design: .serif).bold()).foregroundStyle(Color.lookInk)
                    Text(facts(recording)).font(.subheadline).foregroundStyle(.secondary)
                    if library.isWaiting(id) { Label("Changes wait for the Mac", systemImage: "arrow.triangle.2.circlepath").font(.footnote).foregroundStyle(.secondary) }
                    if let progress = link.progress[id], progress.waiting + progress.refused > 0 { Text("Not all sound of this recording is on the Mac. All of it is on this iPhone.").font(.footnote).foregroundStyle(.secondary) }
                }
                Picker("Part", selection: $part) { ForEach(Part.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented)
            }
            .listRowSeparator(.hidden)
            switch part {
            case .text: TextPart(model: model, player: player, quick: quick, recording: recording, own: clips.lines(of: id), job: job, save: save)
            case .notes: NotesPart(library: library, assistant: model.assistant, recording: recording, save: save, finish: { wrong = library.saveDraft(id) })
            case .tasks: TasksPart(recording: recording, save: save)
            }
        }
        .listStyle(.plain)
        // New pages matter only while some are missing. Each new page cancels the look before it, so a copy goes first.
        .task(id: "\(QuickRules.waits(recording)?.description ?? "") \(quick.isOn == true) \(job == .missing ? model.storedPages : 0)") {
            if job == .missing { try? await Task.sleep(for: .seconds(5)) }
            if !Task.isCancelled, let found = await model.quickPages(of: recording) { job = found }
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            Menu {
                if !isPrivate(recording) {
                    Button("Ask about this recording", systemImage: "bubble.left.and.text.bubble.right") {
                        model.assistant.attach(id, title: recording.title.isEmpty ? "No title" : recording.title, start: recording.startedAt)
                        AssistantStart.shared.open()
                    }
                }
                if !isPrivate(recording), let text = QuickShare.text(of: recording, drafts: drafts(recording)) {
                    Button("Copy the text", systemImage: "doc.on.doc") { if library.mayShare(id) { UIPasteboard.general.string = text } }
                    ShareLink("Share the text", item: ShareableText(text: text, allowed: { library.mayShare(id) }), preview: SharePreview("Recording"))
                }
                Button("Change the title", systemImage: "pencil") { title = recording.title; showsTitle = true }
                if !isPrivate(recording), let own = model.glasses.recordings.first(where: { $0.id == id }) {
                    Button("Share sound", systemImage: "square.and.arrow.up") { Task { await model.glasses.share(own, playing: player.file) { library.mayShare(id) } } }
                }
                Button("Delete", systemImage: "trash", role: .destructive) { asksDelete = true }
            } label: { Label("More", systemImage: "ellipsis.circle") }
        }
        .alert("Title", isPresented: $showsTitle) {
            TextField("Title", text: $title)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let new = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !new.isEmpty, new != recording.title { save(.title(old: recording.title, new: new)) }
            }
        }
        .confirmationDialog("Delete this recording?", isPresented: $asksDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                wrong = library.delete(recording)
                if wrong == nil {
                    if player.isPlaying(from: id.uuidString) { player.stop() }
                    dismiss()
                }
            }
        } message: {
            Text("The recording, its text and its sound are also deleted from the Mac. This cannot be undone.")
        }
        .safeAreaInset(edge: .bottom) { PlayBar(player: player, id: recording.id.uuidString) { model.play(recording) } }
    }

    /// Also while the mark or its removal waits for the Mac.
    private func isPrivate(_ recording: LibraryRecording) -> Bool { recording.isPrivate || !library.mayShare(id) }

    /// The draft lines that the page shows below the text of the Mac.
    private func drafts(_ recording: LibraryRecording) -> [QuickText.Line] {
        let own = clips.lines(of: id)
        if !own.isEmpty, QuickRules.showsOwnDraft(recording) { return own }
        return switch QuickRules.shown(recording, in: quick.texts) {
        case .draft(let lines, _): lines
        case .rest(let lines, _): lines
        case .none, .restWaits: []
        }
    }

    private func facts(_ recording: LibraryRecording) -> String {
        var all = [recording.startedAt.formatted(.dateTime.weekday().day().month()), ClockTime.clock(recording.startedAt)]
        if let duration = recording.duration { all.append(ClockTime.minutes(duration)) }
        return all.joined(separator: " · ")
    }

    private func save(_ edit: PhoneEdit) {
        guard let recording = library.recording(id) else { return }
        wrong = library.edit(recording, edit)
    }
}

private struct TextPart: View {
    let model: AppModel
    @ObservedObject var player: Player
    @ObservedObject var quick: QuickTextMaker
    let recording: LibraryRecording
    /// The draft of the sound that this iPhone recorded with the glasses.
    let own: [QuickText.Line]
    let job: QuickPages
    let save: (PhoneEdit) -> Void
    @State private var label: String?
    @State private var name = ""

    private var mayShare: Bool { !recording.isPrivate && model.library.mayShare(recording.id) }

    private var isLoaded: Bool { player.id == recording.id.uuidString }

    var body: some View {
        if let summary = recording.latestSummary {
            Section("Summary") {
                if mayShare { Text(summary.text).textSelection(.enabled) } else { Text(summary.text) }
            }
        }
        let shown = QuickRules.shown(recording, in: quick.texts)
        Section {
            if recording.visibleSegments.isEmpty {
                Text(recording.isEmptyTranscript ? "There is no speech in this recording." : recording.processingState == .failed
                    ? "The Mac could not make the text." : "The Mac has not made the text yet.").foregroundStyle(.secondary)
            }
            ForEach(recording.visibleSegments) { line in
                let isNow = isLoaded && player.time >= line.startTime && player.time < line.endTime
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(recording.clockText(atOffset: line.startTime)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if let speaker = line.speaker {
                            Button(recording.speakerName(speaker)) { name = recording.speakerNames[speaker] ?? ""; label = speaker }
                                .font(.caption.bold()).buttonStyle(.borderless).tint(Color.lookSpeaker(SpeakerPlace.of(label: speaker))).accessibilityHint("Changes the name of this speaker")
                        }
                    }
                    Button { model.play(recording, from: line.startTime) } label: {
                        Text(line.text).foregroundStyle(Color.lookInk).fontWeight(isNow ? .semibold : .regular).multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.borderless).accessibilityHint("Plays from here")
                }
                .listRowBackground(isNow ? Color.lookHighlight : Color.lookSurface) // the line that plays
                .contextMenu {
                    if mayShare {
                        Button("Copy", systemImage: "doc.on.doc") { if mayShare { UIPasteboard.general.string = line.text } }
                    }
                }
            }
        }
        .alert("Name of this speaker", isPresented: .init(get: { label != nil }, set: { if !$0 { label = nil } }), presenting: label) { label in
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let new = name.trimmingCharacters(in: .whitespacesAndNewlines), old = recording.speakerNames[label]
                if new != old ?? "" { save(.speakerName(label: label, old: old, new: new.isEmpty ? nil : new)) }
            }
        } message: { Text("Leave it empty for no name. This is \($0) in the text.") }
        if !own.isEmpty, QuickRules.showsOwnDraft(recording) {
            Section {
                ForEach(own) { line in DraftLine(line: line, allowed: { mayShare }) { model.play(recording, from: QuickSound.place(of: line, in: recording.clockAnchors)) } }
                DraftButtons(lines: own, allowed: { mayShare })
            } header: { DraftHeader(isFinal: QuickRules.isFinal(recording)) }
            .listRowSeparator(.hidden)
        }
        switch shown {
        case .none: EmptyView()
        case .restWaits: Section { Text("The Mac is still working on the rest.").foregroundStyle(.secondary) }
        case .draft(let lines, _): draft(lines)
        case .rest(let lines, _):
            if lines.isEmpty, !quick.canMake { Section { Text("The Mac is still working on the rest.").foregroundStyle(.secondary) } } else { draft(lines) }
        }
    }

    private func draft(_ lines: [QuickText.Line]) -> some View {
        QuickTextView(quick: quick, lines: lines, span: QuickRules.waits(recording), isFinal: QuickRules.isFinal(recording), job: job, allowed: { mayShare }) { line in
            model.play(recording, from: QuickRules.place(of: line, in: recording))
        }
    }
}

private struct NotesPart: View {
    @ObservedObject var library: LibraryStore
    @ObservedObject var assistant: Assistant
    let recording: LibraryRecording
    let save: (PhoneEdit) -> Void
    /// What was typed becomes an edit.
    let finish: () -> Void
    @State private var tag = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        Section("Notes") {
            TextField("Notes", text: .init(get: { library.drafts[recording.id]?.text ?? recording.notes }, set: { if $0 != recording.notes || library.drafts[recording.id] != nil { library.type($0, in: recording) } }), axis: .vertical)
                .lineLimit(5...).focused($isTyping)
                .onChange(of: isTyping) { _, now in if !now { finish() } }
                .toolbar { if isTyping { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { isTyping = false } } } }
        }
        .onDisappear(perform: finish)
        Section("Tags") {
            ForEach(recording.visibleTags, id: \.self) { tag in
                HStack {
                    Text(tag)
                    Spacer()
                    Button("Remove the tag \(tag)", systemImage: "xmark.circle.fill") { save(.tags(added: [], removed: [tag])) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            TextField("Add a tag", text: $tag).submitLabel(.done).onSubmit {
                let new = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                if !new.isEmpty, !recording.tags.contains(new) { save(.tags(added: [new], removed: [])) }
                tag = ""
            }
        }
        Section {
            Toggle("Private", isOn: .init(get: { recording.isPrivate }, set: { if $0 != recording.isPrivate { save(.privateMark($0, on: recording)) } }))
            if library.isPrivateMarkWaiting(recording.id) { Label("Waiting for the Mac", systemImage: "arrow.triangle.2.circlepath").font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Sharing") } footer: {
            let companies = assistant.companies(thatGot: recording)
            Text("Private recordings are excluded from the assistant, sharing and external providers. The Mac applies a change when it receives it. Previously shared copies may remain."
                + (companies.isEmpty ? "" : " Text of this recording went to \(companies.joined(separator: " and ")) with a question. It cannot come back."))
        }
    }
}

private struct TasksPart: View {
    let recording: LibraryRecording
    let save: (PhoneEdit) -> Void
    @State private var new = ""
    @State private var edited: ActionItem?
    @State private var text = ""

    var body: some View {
        Section {
            ForEach(recording.actionItems) { task in
                HStack(alignment: .firstTextBaseline) {
                    Button(task.state == .completed ? "Not done" : "Done", systemImage: task.state == .completed ? "checkmark.circle.fill" : "circle") {
                        var changed = task
                        changed.state = task.state == .completed ? .open : .completed
                        save(.task(old: task, new: changed))
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    Button { text = task.text; edited = task } label: {
                        VStack(alignment: .leading) {
                            Text(task.text).strikethrough(task.state == .completed).foregroundStyle(task.state == .completed ? Color.secondary : Color.primary).multilineTextAlignment(.leading)
                            if let owner = task.owner, !owner.isEmpty { Text(owner).font(.caption).foregroundStyle(Color.secondary) }
                        }
                    }
                    .buttonStyle(.borderless).accessibilityHint("Changes the task")
                }
                .swipeActions { Button("Remove", role: .destructive) { save(.task(old: task, new: nil)) } }
            }
            TextField("Add a task", text: $new).submitLabel(.done).onSubmit {
                let text = new.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { save(.task(old: nil, new: ActionItem(text: text, recordingID: recording.id, editedFrom: text))) }
                new = ""
            }
        }
        .alert("Task", isPresented: .init(get: { edited != nil }, set: { if !$0 { edited = nil } }), presenting: edited) { task in
            TextField("Task", text: $text)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, text != task.text else { return }
                var changed = task
                changed.edit(text: text)
                save(.task(old: task, new: changed))
            }
        }
    }
}

/// Play, skip and speed. With `id`, it belongs to this recording; without, to the one that plays.
struct PlayBar: View {
    @ObservedObject var player: Player
    var id: String?
    var play: () -> Void = {}

    private var isMine: Bool { id.map(player.isPlaying) ?? true }

    var body: some View {
        VStack(spacing: 6) {
            if let problem = player.problem {
                HStack {
                    Text(problem).font(.footnote)
                    Spacer()
                    Button("Close", systemImage: "xmark") { player.problem = nil }.labelStyle(.iconOnly)
                }
            }
            if isMine, player.length > 0 {
                Slider(value: .init(get: { player.time }, set: { player.seek(to: $0) }), in: 0...player.length)
                    .accessibilityLabel("Place in the recording").accessibilityValue(ClockTime.place(player.time))
            }
            HStack {
                Text(isMine ? "\(ClockTime.place(player.time)) / \(ClockTime.place(player.length))" : "").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("Back 15 seconds", systemImage: "gobackward.15") { player.skip(-15) }.disabled(!isMine || player.length == 0)
                if isMine, player.isLoading { ProgressView().frame(width: 44, height: 44) } else {
                    Button(isMine && player.isPlaying ? "Pause" : "Play", systemImage: isMine && player.isPlaying ? "pause.circle.fill" : "play.circle.fill") {
                        if isMine, player.isPlaying { player.pause() } else if isMine, player.length > 0 { player.resume() } else { play() }
                    }
                    .font(.system(size: 40)).frame(minWidth: 44, minHeight: 44)
                }
                Button("Forward 15 seconds", systemImage: "goforward.15") { player.skip(15) }.disabled(!isMine || player.length == 0)
                Spacer()
                Menu { Picker("Speed", selection: $player.speed) { ForEach(Player.speeds, id: \.self) { Text("\($0.formatted())×").tag($0) } } } label: {
                    Text("\(player.speed.formatted())×").font(.subheadline.monospacedDigit()).frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Speed \(player.speed.formatted())")
            }
            .labelStyle(.iconOnly).font(.title2)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }
}

import ChinwaggleUI
import AppKit
import Domain
import SwiftUI

struct LibraryDetailView: View {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @Environment(\.dismiss) private var dismiss
    @State private var draft: LibraryRecording
    /// The title, tags and notes as last stored; tells the user's edits apart from library updates.
    @State private var baseline: RecordingEdits
    @State private var confirmingDeleteAudio = false
    @State private var confirmingDelete = false
    /// The recording as it was when the dialog opened: only this may be deleted.
    @State private var shownInDialog: LibraryRecording?
    @State private var showingSuggestions = false
    @State private var showEnglish = false
    @State private var showHidden = false
    /// The selected transcript lines, the one clicked last (where a Shift-click range starts), and lines waiting for the user to confirm deleting them.
    @State private var selectedLines: Set<UUID> = []
    @State private var anchorLine: UUID?
    /// A transcript line to select, scroll to and cue, from a task's "where was this said".
    @State private var jumpTarget: UUID?
    @State private var pendingDelete: Set<UUID> = []
    @State private var editingSummary = false
    @State private var summaryDraft = ""
    @State private var confirmingResummarize = false
    @State private var confirmingTranslate = false
    @FocusState private var titleFocused: Bool
    @FocusState private var tagsFocused: Bool
    /// The field for tags while it is edited.
    @State private var typedTags: String?
    @State private var tab: DetailTab
    @State private var confirmingClean = false
    @State private var editingCleanText = false
    @State private var cleanTextDraft = ""
    @State private var cutNotice: String?
    /// Not observed by this page: the player reports the time four times a second, and redrawing the whole page for
    /// each report made scrolling choppy. `PlayerBar` and `ActiveLineTracker` observe it; the page keeps what it needs.
    @State private var playback = LibraryPlaybackController()
    @State private var playerReady = false
    /// The transcript line being played, so only a change of line redraws the page.
    @State private var activeLine: UUID?

    private var activity: Activity? { library.activity(for: draft.id) }
    private var isWorking: Bool { activity != nil || library.isCuttingConversations }
    /// Why this recording can't be cut or merged, or nil if it can.
    private var cutBlocker: String? { library.cutBlocker(for: draft) }
    /// Why this recording can't be merged with its neighbours, or nil if it can.
    private var mergeBlocker: String? { library.conversationEditBlocker(for: draft) }

    /// The pendant recordings just before and after this one in time.
    private var neighbors: (previous: LibraryRecording?, next: LibraryRecording?) {
        let pendant = library.recordings
            .filter { if case .pendant = $0.source { return true } else { return false } }
            .sorted { $0.startedAt < $1.startedAt }
        guard let index = pendant.firstIndex(where: { $0.id == draft.id }) else { return (nil, nil) }
        return (index > 0 ? pendant[index - 1] : nil, index + 1 < pendant.count ? pendant[index + 1] : nil)
    }

    init(recording: LibraryRecording, jumpTo: UUID? = nil) {
        _draft = State(initialValue: recording)
        _jumpTarget = State(initialValue: jumpTo)
        _tab = State(initialValue: jumpTo != nil || recording.latestSummary == nil ? .transcript : .overview)
        _baseline = State(initialValue: RecordingEdits(recording))
    }

    private enum DetailTab: String, CaseIterable, Identifiable {
        case overview, transcript, cleanText
        var id: Self { self }
        var label: String {
            switch self {
            case .overview: "Overview"
            case .transcript: "Transcript"
            case .cleanText: "Clean text"
            }
        }
    }

    /// The summary and what came out of it: decisions, action items, open questions.
    @ViewBuilder
    private var overviewTab: some View {
        if let summary = draft.latestSummary { summaryCard(summary) }
        if !draft.decisions.isEmpty { listCard(.decisions, draft.decisions) }
        if !draft.actionItems.isEmpty { actionItemsCard }
        if !draft.openQuestions.isEmpty { listCard(.openQuestions, draft.openQuestions) }
        notesCard
        SharingCard(recording: draft)
        if draft.latestSummary == nil {
            Text(draft.transcriptSegments.isEmpty
                 ? "Nothing to summarize until the recording is transcribed."
                 : settings.autoSummarize && settings.waitForSpeakerNames && draft.hasUnnamedSpeakers
                 ? "Waiting for speaker names. Name them in the Transcript tab, then use Summarize in the toolbar."
                 : "No summary yet. Use Summarize in the toolbar.")
                .foregroundStyle(.secondary)
        }
    }

    private var editable: RecordingEdits { RecordingEdits(draft) }

    private var needsTranscript: Bool { draft.mediaRelativePath != nil && draft.transcriptSegments.isEmpty }
    private var needsSummary: Bool { !draft.transcriptSegments.isEmpty && draft.latestSummary == nil }

    var body: some View {
        withLifecycle(withSheetAndDeletes(withConfirmations(page)))
            // Once the clean text arrives, show it.
            .onChange(of: draft.latestCleanText?.id) { old, new in if old == nil, new != nil { tab = .cleanText } }
    }

    private var tabPicker: some View {
        Picker("Section", selection: $tab) {
            ForEach(DetailTab.allCases.filter { $0 != .cleanText || draft.latestCleanText != nil }) { (item: DetailTab) in
                Text(item.label).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .overview:
            overviewTab
        case .transcript:
            if !speakerLabels.isEmpty { speakersCard }
            transcriptBody
        case .cleanText:
            if let clean = draft.latestCleanText { cleanTextCard(clean) }
        }
    }

    private var page: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if let activity { activityBanner(activity) }
                    tabPicker
                    tabContent
                }
                .padding()
            }
            .background(Color.lookGround)
            .task(id: jumpTarget) { await jump(with: proxy) }
        }
        .onDeleteCommand { if !selectedLines.isEmpty { pendingDelete = selectedLines } }
        .onExitCommand { selectedLines = [] }
        .safeAreaInset(edge: .bottom) { if draft.mediaRelativePath != nil { PlayerBar(playback: playback) } }
        .navigationTitle(draft.title)
        .toolbar {
            // Its own item with a button-sized frame, so the spinner sits centred in its capsule instead of
            // being squeezed in beside the Share button.
            ToolbarItem {
                if isWorking { ProgressView().controlSize(.small).frame(width: 28, height: 28) }
            }
            ToolbarItemGroup {
                // Transcription and summaries run by themselves after a sync; these only
                // appear when one is missing (it failed, or there was no model or provider yet).
                if needsTranscript && !canTranscribeHere {
                    Text("Waiting for local transcription").font(.caption)
                } else if needsTranscript {
                    Button("Transcribe") { transcribe() }
                        .disabled(!canTranscribeHere || settings.transcriptionChoice == nil || isWorking)
                }
                if needsSummary {
                    Button("Summarize") { summarize() }
                        .disabled(!canSummarizeHere || settings.summaryBackend == nil || isWorking)
                }
                Menu {
                    ShareLink(item: SharedRecording(row: draft, access: library.access), preview: SharePreview("Recording")) {
                        Label("Share…", systemImage: "square.and.arrow.up")
                    }
                    Button("Copy as Markdown") { copyMarkdown() }
                    Button("Save to File…") { save(nil) }
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(!shareVisible)
                .help(shareVisible ? "Share, copy or save this recording as text" : "Private recordings cannot be shared")
                Menu {
                    Section("Conversations") {
                        Button("Split Recording at Current Position") { splitAtPlayhead() }
                            .disabled(cutBlocker != nil || !playerReady || isWorking)
                            .help("Cuts this recording in two where the audio player is now. Play to the spot first.")
                        Button("Find Conversations…") { showingSuggestions = true }
                            .disabled(cutBlocker != nil || draft.transcriptSegments.isEmpty || !canSummarizeHere || settings.summaryBackend == nil || isWorking)
                        Button("Merge with Previous Conversation") { merge(with: neighbors.previous, isNext: false) }
                            .disabled(mergeBlocker != nil || neighbors.previous == nil || isWorking)
                        Button("Merge with Next Conversation") { merge(with: neighbors.next, isNext: true) }
                            .disabled(mergeBlocker != nil || neighbors.next == nil || isWorking)
                    }
                    Section("Text") {
                        Button("Write Cleanly…") { confirmingClean = true }
                            .disabled(draft.visibleSegments.isEmpty || !canRewriteHere || settings.rewriteBackend == nil || isWorking)
                        Button("Translate to English…") { confirmingTranslate = true }
                            .disabled(!draft.hasLinesToTranslate || !draft.englishSegments.isEmpty
                                      || !canRewriteHere || settings.rewriteBackend == nil || isWorking)
                        Button("Transcribe Again") { transcribe() }
                            .disabled(!canTranscribeHere || settings.transcriptionChoice == nil || draft.mediaRelativePath == nil || isWorking)
                        Button("Summarize Again") { summarize() }
                            .disabled(!canSummarizeHere || settings.summaryBackend == nil || draft.transcriptSegments.isEmpty || isWorking)
                    }
                    Section("Audio") {
                        Button("Show Audio in Finder") { showInFinder() }
                            .disabled(draft.mediaRelativePath == nil)
                        Button("Delete Audio Only…") { shownInDialog = draft; confirmingDeleteAudio = true }
                            .disabled(draft.mediaRelativePath == nil || isWorking)
                        Button("Delete Audio and Text…", role: .destructive) { shownInDialog = draft; confirmingDelete = true }
                    }
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle")
                        .labelStyle(.titleAndIcon)
                }
                .help("Copy, transcribe or summarize again, or delete this recording")
            }
        }
        .focusedSceneValue(\.recordingActions, menuActions)
    }

    // The modifiers are applied in separate groups: one long chain takes the compiler too long to type-check on a slow machine.
    private func withConfirmations<V: View>(_ view: V) -> some View {
        view
        .confirmationDialog(
            "Replace your edited summary with a new one? Your wording is lost. Put corrections in Notes first and they are used.",
            isPresented: $confirmingResummarize,
            titleVisibility: .visible
        ) {
            Button("Summarize Again", role: .destructive) { runSummary() }
        }
        .confirmationDialog(
            "Write the transcript out as clean, readable text? It is added as its own card; the transcript stays as it is. \(settings.rewritePrivacyText)",
            isPresented: $confirmingClean,
            titleVisibility: .visible
        ) {
            Button("Write Cleanly") {
                guard let backend = settings.rewriteBackend else { return }
                Task { await library.writeCleanly(draft, backend: backend) }
            }
        }
        .confirmationDialog(
            "Translate the transcript to English? It is added next to the original, which stays as it is. \(settings.rewritePrivacyText)",
            isPresented: $confirmingTranslate,
            titleVisibility: .visible
        ) {
            Button("Translate to English") {
                guard let backend = settings.rewriteBackend else { return }
                Task {
                    await library.translateToEnglish(draft, backend: backend)
                    showEnglish = true
                }
            }
        }
    }

    private func withSheetAndDeletes<V: View>(_ view: V) -> some View {
        view
        .sheet(isPresented: $showingSuggestions) {
            if let backend = settings.summaryBackend {
                ConversationSuggestionsSheet(recording: draft, backend: library.protectedBackend(backend, for: [draft])) { runCuts($0) }
            }
        }
        .confirmationDialog(
            "Delete \(pendingDelete.count) line(s) from the transcript? The audio stays as it is. This can't be undone.",
            isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } }),
            titleVisibility: .visible
        ) {
            Button("Delete \(pendingDelete.count) Line(s)", role: .destructive) {
                let ids = pendingDelete
                pendingDelete = []
                selectedLines.subtract(ids)
                Task { await library.deleteSegments(ids, in: draft.id) }
            }
        }
        .confirmationDialog(
            "Delete the audio only? The audio is removed permanently. The transcript, summary, tasks and notes stay. This can't be undone.",
            isPresented: $confirmingDeleteAudio,
            titleVisibility: .visible
        ) {
            Button("Delete Audio Only", role: .destructive) {
                guard let shown = shownInDialog else { return }
                playback.stop()
                Task {
                    await library.deleteAudio(
                        shown, encounterGapMilliseconds: settings.encounterGapMilliseconds,
                        job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend
                    )
                }
            }
        }
        .confirmationDialog(
            "Delete the audio and the text? The audio, transcript, summary and tasks are removed permanently. This can't be undone.",
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Audio and Text", role: .destructive) {
                guard let shown = shownInDialog else { return }
                playback.stop()
                Task {
                    await library.deleteRecordings(
                        [shown], encounterGapMilliseconds: settings.encounterGapMilliseconds,
                        job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend
                    )
                    dismiss()
                }
            }
        }
    }

    private func withLifecycle<V: View>(_ view: V) -> some View {
        view
        .task(id: draft.mediaRelativePath) {
            // Also runs again when a cut or merge gives this recording new audio.
            playback.stop()
            if let url = await library.mediaURL(for: draft) { playback.load(url) }
        }
        .task(id: editable) {
            // Debounced autosave: restarts on every keystroke, saves after a quiet second.
            guard editable != baseline else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await library.saveEdits(of: draft.id, title: draft.title, tags: editable.tags, notes: draft.notes)
        }
        .onReceive(playback.$isReady) { playerReady = $0 }
        .onDisappear {
            playback.stop()
            // The debounce is cancelled with the view, so flush any edit it had not saved yet.
            let id = draft.id, edits = editable, library = library
            finishTags()
            if edits != baseline { Task { await library.saveEdits(of: id, title: edits.title, tags: edits.tags, notes: edits.notes) } }
        }
        .onReceive(library.$recordings) { recordings in
            guard let updated = recordings.first(where: { $0.id == draft.id }) else { return }
            let stored = RecordingEdits(updated)
            if editable == baseline || editable == stored {
                // Nothing of yours is pending (or it just landed): follow the library, which
                // also picks up a title the summary generated.
                draft = updated
            } else {
                // You are mid-edit: take everything new except the fields you changed, so a
                // title generated meanwhile survives an edit to the notes.
                draft = editable.applied(to: updated, since: baseline)
            }
            baseline = stored
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Title", text: $draft.title)
                .font(.system(.largeTitle, design: .serif).bold())
                .foregroundStyle(Color.lookInk)
                .textFieldStyle(.plain)
                .focused($titleFocused)
                // The window gives its first text field focus when it opens, which selects the whole title. Give it
                // up on the next turn of the run loop, so the title is only edited when it is clicked.
                .onAppear { DispatchQueue.main.async { titleFocused = false; NSApp.keyWindow?.makeFirstResponder(nil) } }
            Text(metaLine).font(.subheadline).foregroundStyle(.secondary)
            if let cutNotice { Text(cutNotice).font(.caption).foregroundStyle(.secondary) }
            if library.moreSound.contains(draft.id) {
                HStack {
                    Text("More sound arrived after you changed this recording.").font(.caption).foregroundStyle(.secondary)
                    Button("Make the text again") {
                        Task { await library.addMoreSound(to: draft.id, job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend) }
                    }.controlSize(.small)
                }
            }
            if let blocker = cutBlocker, case .pendant = draft.source {
                Text(blocker).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var metaLine: String {
        var parts = [draft.deviceName]
        if let duration = draft.duration { parts.append(duration.formattedDuration) }
        parts.append(draft.startedAt.formatted(date: .abbreviated, time: .shortened))
        if !draft.languages.isEmpty { parts.append(SpokenLanguages.list(draft.languages)) }
        if draft.mediaRelativePath == nil { parts.append("Audio deleted") }
        // No page times (the pendant's clock was never set, or its pages are gone): times of day count from the sync.
        if case .pendant = draft.source, draft.mediaRelativePath != nil, draft.clockAnchors.isEmpty { parts.append("Time of day approximate") }
        return parts.joined(separator: " · ")
    }

    private func activityBanner(_ activity: Activity) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ActivityLine(activity: activity).font(.callout)
            if activity.kind == .transcribing, !draft.transcriptSegments.isEmpty {
                Text("The current transcript stays until the new one is ready.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.lookHighlight, in: RoundedRectangle(cornerRadius: 14))
    }

    private static func tags(in text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The mark counts only when the user is done: "Private equity" begins with it.
    private func finishTags() {
        guard let typed = typedTags else { return }
        typedTags = nil
        guard !draft.isPrivate, Self.tags(in: typed).contains(where: PrivateMark.isMark) else { return }
        let id = draft.id, library = library
        Task { await library.setPrivate(true, of: id) }
    }

    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Notes").lookCardTitle()
                Spacer()
                if draft.has(.notes) { copyButton(.notes) }
            }
            Text("Also given to the summary, so write who is speaking or how names are spelled.").font(.caption).foregroundStyle(.secondary)
            TextField("Tags (comma-separated)", text: Binding(
                get: { typedTags ?? draft.visibleTags.joined(separator: ", ") },
                set: {
                    // Not when the field only gets the focus.
                    guard $0 != draft.visibleTags.joined(separator: ", ") || typedTags != nil else { return }
                    typedTags = $0
                    draft.setTags(Self.tags(in: $0).filter { !PrivateMark.isMark($0) })
                }
            ))
            .focused($tagsFocused)
            .onSubmit { finishTags() }
            .onChange(of: tagsFocused) { if !tagsFocused { finishTags() } }
            .textFieldStyle(.roundedBorder)
            TextEditor(text: $draft.notes)
                .font(.body)
                .frame(minHeight: 70)
                .scrollContentBackground(.hidden)
                .background(Color.lookRaised, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
        }
        .padding()
        .lookCard()
    }

    private func summaryCard(_ summary: LibraryGeneratedArtifact) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Summary").lookCardTitle()
                Spacer()
                if !editingSummary {
                    copyButton(.summary)
                    Button("Edit", systemImage: "pencil") {
                        summaryDraft = summary.text
                        editingSummary = true
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.titleAndIcon)
                    .help("Correct the summary yourself")
                }
            }
            if editingSummary {
                TextEditor(text: $summaryDraft)
                    .font(.body)
                    .frame(minHeight: 120)
                    .scrollContentBackground(.hidden)
                    .background(Color.lookRaised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                HStack {
                    Button("Save") {
                        editingSummary = false
                        Task { await library.editSummary(of: draft.id, text: summaryDraft) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(summaryDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) { editingSummary = false }
                    Spacer()
                    Text("Summarize Again uses your Notes below, so add corrections there too.").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                readable(summary.text)
                Text(summary.isEditedByUser
                     ? "Edited by you"
                     : "Generated \(summary.createdAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .lookCard()
    }

    /// The diarized labels in the transcript, in order of first appearance.
    private var speakerLabels: [String] {
        var seen = Set<String>()
        return draft.transcriptSegments.compactMap(\.speaker).filter { seen.insert($0).inserted }
    }

    /// Hide this speaker's lines (background music), or for a voice split in two, merge it into another speaker.
    private func speakerMenu(for label: String, lines: [TranscriptSegment]) -> some View {
        let allHidden = lines.allSatisfy { draft.hiddenSegmentIDs.contains($0.id) }
        return Menu {
            Button(allHidden ? "Show Lines" : "Hide Lines", systemImage: allHidden ? "eye" : "eye.slash") {
                Task { await library.setHidden(Set(lines.map(\.id)), !allHidden, in: draft.id) }
            }
            if speakerLabels.count > 1 {
                Menu("Merge into…") {
                    ForEach(speakerLabels.filter { $0 != label }, id: \.self) { other in
                        Button(draft.speakerName(other)) { Task { await library.mergeSpeakers(of: draft.id, from: label, into: other) } }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var speakersCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Speakers").lookCardTitle()
            ForEach(speakerLabels, id: \.self) { label in
                let lines = draft.transcriptSegments.filter { $0.speaker == label }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(label).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                    SpeakerNameField(name: draft.speakerNames[label] ?? "") { name in
                        Task { await library.renameSpeaker(of: draft.id, label: label, to: name) }
                    }
                    .frame(width: 180)
                    if draft.guessedSpeakerLabels.contains(label) {
                        Button("Confirm", systemImage: "checkmark.circle") {
                            Task { await library.confirmSpeaker(of: draft.id, label: label) }
                        }
                        .buttonStyle(.borderless)
                        .help("Guessed from the voice, and already in use. Press Confirm if it is right, or type another name.")
                    }
                    speakerMenu(for: label, lines: lines)
                    Text("\(lines.count) lines · “\(lines.first?.text.trimmingCharacters(in: .whitespaces) ?? "")”")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Text("Names show on every line and are used by summaries. Hidden lines are left out of summaries and exports.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .lookCard()
    }

    private func cleanTextCard(_ clean: LibraryGeneratedArtifact) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Clean text").lookCardTitle()
                Spacer()
                if !editingCleanText {
                    Button("Copy", systemImage: "doc.on.doc") {
                        guard library.canShare([draft]) else { return }
                        Exporting.copy(clean.text)
                    }
                    .disabled(!shareVisible)
                    .buttonStyle(.borderless)
                    .labelStyle(.titleAndIcon)
                    Button("Edit", systemImage: "pencil") {
                        cleanTextDraft = clean.text
                        editingCleanText = true
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.titleAndIcon)
                    .help("Edit the text, for example to delete the notes once you have read them")
                }
            }
            if editingCleanText {
                TextEditor(text: $cleanTextDraft)
                    .font(.body)
                    .frame(minHeight: 240)
                    .scrollContentBackground(.hidden)
                    .background(Color.lookRaised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                HStack {
                    Button("Save") {
                        editingCleanText = false
                        Task { await library.editCleanText(of: draft.id, text: cleanTextDraft) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(cleanTextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) { editingCleanText = false }
                }
            } else {
                readable(clean.text)
            }
            Text("Written \(clean.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(clean.kind.replacingOccurrences(of: "clean text · ", with: ""))")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .lookCard()
    }

    private func listCard(_ part: LibraryExportPart, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(part.title).lookCardTitle()
                Spacer()
                copyButton(part)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Label { readable(item) } icon: { Image(systemName: "circle.fill").font(.system(size: 5)) }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .lookCard()
    }

    private var actionItemsCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Action items").lookCardTitle()
                Spacer()
                copyButton(.actionItems)
            }
            ForEach(draft.actionItems) { item in
                let line = draft.visibleSegments.first { $0.id == item.sourceSegmentID }?.id
                TaskRow(task: item, recording: nil, showSource: line.map { id in { tab = .transcript; jumpTarget = id } })
            }
        }
        .padding()
        .lookCard()
    }

    @ViewBuilder
    private var transcriptBody: some View {
        HStack {
            Text("Transcript").lookCardTitle()
            if !draft.englishSegments.isEmpty {
                Picker("Language", selection: $showEnglish) {
                    Text(originalLanguageName).tag(false)
                    Text("English").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if !draft.hiddenSegmentIDs.isEmpty {
                Toggle("Show \(draft.hiddenSegmentIDs.count) hidden", isOn: $showHidden).toggleStyle(.button).controlSize(.small)
            }
            Spacer()
            if !draft.transcriptSegments.isEmpty { copyButton(.transcript) }
        }
        if draft.transcriptSegments.isEmpty {
            Text(transcriptEmptyState).foregroundStyle(.secondary)
        } else {
            ActiveLineTracker(playback: playback, segments: displayedSegments, active: $activeLine)
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(displayedSegments) { segment in
                    segmentRow(segment)
                }
            }
        }
    }

    /// The lines on screen: the original or English text, without hidden lines unless they are being shown.
    private var displayedSegments: [TranscriptSegment] {
        (showEnglish && !draft.englishSegments.isEmpty ? draft.englishSegments : draft.transcriptSegments)
            .filter { showHidden || !draft.hiddenSegmentIDs.contains($0.id) }
    }

    private func jump(with proxy: ScrollViewProxy) async {
        guard let id = jumpTarget, let line = draft.transcriptSegments.first(where: { $0.id == id }) else { return }
        selectedLines = [id]
        anchorLine = id
        // The transcript rows and the audio both appear shortly after the page does.
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if playback.isReady || draft.mediaRelativePath == nil { break }
        }
        playback.seek(to: line.startTime)
        withAnimation { proxy.scrollTo(id, anchor: .center) }
        jumpTarget = nil
    }

    /// A click selects the line (and plays from it). Shift-click selects everything from the last clicked line; Cmd-click adds or removes one.
    private func click(_ segment: TranscriptSegment) {
        let shown = displayedSegments.map(\.id)
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = anchorLine, let a = shown.firstIndex(of: anchor), let b = shown.firstIndex(of: segment.id) {
            selectedLines = Set(shown[min(a, b)...max(a, b)])
            return
        }
        if flags.contains(.command) {
            if selectedLines.contains(segment.id) { selectedLines.remove(segment.id) } else { selectedLines.insert(segment.id) }
        } else {
            selectedLines = [segment.id]
            playback.seek(to: segment.startTime)
        }
        anchorLine = segment.id
    }

    /// Every line (shown or hidden) before or after `segment` in the transcript.
    private func lines(_ side: LineSide, _ segment: TranscriptSegment) -> Set<UUID> {
        let all = draft.transcriptSegments
        guard let index = all.firstIndex(where: { $0.id == segment.id }) else { return [] }
        return Set((side == .before ? all[..<index] : all[(index + 1)...]).map(\.id))
    }

    private enum LineSide { case before, after }

    /// "Swedish" for the original-language side of the transcript switch. "Original" when there are several.
    private var originalLanguageName: String {
        let languages = draft.languages
        return languages.count == 1 ? SpokenLanguages.name(languages[0]) : "Original"
    }

    private var transcriptEmptyState: String {
        switch draft.processingState {
        case .captured: "Not transcribed yet."
        case .queued: "Queued for transcription."
        case .processing: "Transcribing…"
        case .ready: "No transcript."
        case .failed: "Transcription failed."
        }
    }

    private func segmentRow(_ segment: TranscriptSegment) -> some View {
        let isActive = activeLine == segment.id
        let hidden = draft.hiddenSegmentIDs.contains(segment.id)
        let selected = selectedLines.contains(segment.id)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(draft.clockText(atOffset: segment.startTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)
                .help("\(segment.startTime.formattedDuration) into the audio")
            Text("\(Text(segment.speaker.map { draft.speakerName($0) + ": " } ?? "").bold().foregroundStyle(segment.speaker.map { Color.lookSpeaker(SpeakerPlace.of(label: $0)) } ?? Color.lookInk))\(segment.text)")
            Spacer(minLength: 0)
        }
        .opacity(hidden ? 0.45 : 1)
        .padding(6)
        .background(selected ? Color.lookPrimary.opacity(0.28) : (isActive ? Color.lookHighlight : .clear), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { click(segment) }
        .contextMenu {
            // On a selected line the menu acts on the whole selection, otherwise on this line.
            let target = selected ? selectedLines : [segment.id]
            let count = target.count == 1 ? "Line" : "\(target.count) Lines"
            Button(hidden && target.count == 1 ? "Show Line" : "Hide \(count)") {
                if hidden && target.count == 1 { Task { await library.setHidden([segment.id], false, in: draft.id) } } else { hideLines(target) }
            }
            Button("Copy \(count)") { copyLines(target) }.disabled(!shareVisible)
            Button("Delete \(count)…", role: .destructive) { pendingDelete = target }
            Button("Delete All Lines Above…", role: .destructive) { pendingDelete = lines(.before, segment) }
                .disabled(lines(.before, segment).isEmpty)
            Button("Delete All Lines Below…", role: .destructive) { pendingDelete = lines(.after, segment) }
                .disabled(lines(.after, segment).isEmpty)
            Divider()
            if cutBlocker == nil {
                Button("Start a New Conversation Here") { runCuts([ConversationCutRequest(time: segment.startTime, title: nil)]) }
                    .disabled(isWorking)
            }
        }
    }

    private func hideLines(_ ids: Set<UUID>) {
        selectedLines = []
        Task { await library.setHidden(ids, true, in: draft.id) }
    }

    private var shareVisible: Bool { library.shareVisible(draft) }
    private var canTranscribeHere: Bool { shareVisible || settings.transcriptionMode == .local }
    private var canSummarizeHere: Bool { shareVisible || settings.summaryProviderKind == .appleIntelligence }
    private var canRewriteHere: Bool { shareVisible || (settings.rewriteProviderKind ?? settings.summaryProviderKind) == .appleIntelligence }

    @ViewBuilder private func readable(_ text: String) -> some View {
        if shareVisible { Text(text).textSelection(.enabled) } else { Text(text) }
    }

    private func copyLines(_ ids: Set<UUID>) {
        guard library.canShare([draft]) else { return }
        let text = displayedSegments.filter { ids.contains($0.id) }.map(\.text).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var menuActions: RecordingActions {
        let canTranscribe = canTranscribeHere && settings.transcriptionChoice != nil && draft.mediaRelativePath != nil && !isWorking
        let canSummarize = canSummarizeHere && settings.summaryBackend != nil && !draft.transcriptSegments.isEmpty && !isWorking
        return RecordingActions(
            transcribe: canTranscribe ? { transcribe() } : nil,
            summarize: canSummarize ? { summarize() } : nil,
            togglePlayback: playerReady ? { playback.toggle() } : nil,
            skipBack: playerReady ? { playback.skip(by: -15) } : nil,
            skipForward: playerReady ? { playback.skip(by: 15) } : nil,
            splitAtPlayhead: cutBlocker == nil && playerReady && !isWorking ? { splitAtPlayhead() } : nil,
            mergeWithNext: mergeBlocker == nil && neighbors.next != nil && !isWorking ? { merge(with: neighbors.next, isNext: true) } : nil,
            copyMarkdown: shareVisible ? { copyMarkdown() } : nil,
            showInFinder: draft.mediaRelativePath != nil ? { showInFinder() } : nil,
            delete: { shownInDialog = draft; confirmingDelete = true }
        )
    }

    private func splitAtPlayhead() {
        runCuts([ConversationCutRequest(time: playback.currentTime, title: nil)])
    }

    private func runCuts(_ requests: [ConversationCutRequest]) {
        cutNotice = nil
        Task {
            let done = await library.splitPendantRecording(
                draft, at: requests, encounterGapMilliseconds: settings.encounterGapMilliseconds,
                job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend
            )
            cutNotice = done ? "Cut into separate conversations. The new ones are in the Library, in time order." : (library.errorMessage ?? "Could not cut this recording.")
        }
    }

    private func merge(with other: LibraryRecording?, isNext: Bool) {
        guard let other else { return }
        cutNotice = nil
        Task {
            let done = await library.mergePendantRecordings(
                ids: [draft.id, other.id], encounterGapMilliseconds: settings.encounterGapMilliseconds,
                job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend
            )
            guard done else { cutNotice = library.errorMessage ?? "Could not merge these recordings."; return }
            if isNext { cutNotice = "Merged with the next conversation." } else { dismiss() }
        }
    }

    private func copyMarkdown() {
        guard library.canShare([draft]) else { return }
        Exporting.copy(draft.markdown())
    }

    /// One part as plain text, so it reads well pasted into a message.
    private func copy(_ part: LibraryExportPart) {
        guard library.canShare([draft]) else { return }
        Exporting.copy(draft.export(part, plain: true, english: showEnglish))
    }

    private func save(_ part: LibraryExportPart?) {
        guard library.canShare([draft]) else { return }
        Exporting.save(name: part.map { "\(draft.title) - \($0.title)" } ?? draft.title) { plain in
            try library.access.require([draft])
            return draft.export(part, plain: plain, english: showEnglish)
        }
    }

    private func copyButton(_ part: LibraryExportPart) -> some View {
        Button("Copy", systemImage: "doc.on.doc") { copy(part) }
            .disabled(!shareVisible)
            .buttonStyle(.borderless)
            .labelStyle(.titleAndIcon)
            .help("Copy \(part.title.lowercased()) as text")
    }

    private func showInFinder() {
        Task {
            if let url = await library.mediaURL(for: draft) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }

    private func transcribe() {
        guard let template = settings.transcriptionChoice else { return }
        Task { await library.transcribe(draft, job: template) }
    }

    /// Asks first when the current summary is one the user edited, since a new one replaces it.
    private func summarize() {
        if draft.latestSummary?.isEditedByUser == true { confirmingResummarize = true } else { runSummary() }
    }

    private func runSummary() {
        guard let backend = settings.summaryBackend else { return }
        Task { await library.generateSummary(draft, backend: backend) }
    }
}

/// A name field that saves when you press Return or click away, and follows the stored name when it changes elsewhere.
struct SpeakerNameField: View {
    let name: String
    let save: (String) -> Void
    @State private var text: String
    @FocusState private var focused: Bool

    init(name: String, save: @escaping (String) -> Void) {
        self.name = name
        self.save = save
        _text = State(initialValue: name)
    }

    var body: some View {
        TextField("Name", text: $text)
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .onSubmit(commit)
            .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
            .onChange(of: name) { _, stored in if !focused { text = stored } }
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != name { save(trimmed) }
    }
}

/// The play controls and the time. Observes the player, so only this bar is redrawn as the time moves.
private struct PlayerBar: View {
    @ObservedObject var playback: LibraryPlaybackController

    var body: some View {
        HStack(spacing: 12) {
            Button(action: { playback.toggle() }) {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(!playback.isReady)
            Button { playback.skip(by: -15) } label: { Image(systemName: "gobackward.15") }
                .disabled(!playback.isReady)
                .help("Back 15 seconds")
            Button { playback.skip(by: 15) } label: { Image(systemName: "goforward.15") }
                .disabled(!playback.isReady)
                .help("Forward 15 seconds")
            if let duration = playback.duration, duration > 0 {
                Slider(
                    value: Binding(
                        get: { playback.currentTime },
                        set: { playback.seek(to: $0) }
                    ),
                    in: 0...duration
                )
                .disabled(!playback.isReady)
                Text("\(playback.currentTime.formattedDuration) / \(duration.formattedDuration)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let error = playback.errorMessage {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            Menu("\(playback.rate.formatted())×") {
                ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { speed in
                    Button { playback.setRate(speed) } label: {
                        if playback.rate == speed { Label("\(speed.formatted())×", systemImage: "checkmark") } else { Text("\(speed.formatted())×") }
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Playback speed")
            Spacer()
        }
        .padding()
        .background(Color.lookSurface)
        .overlay(alignment: .top) { Color.lookLine.frame(height: 1) }
    }
}

/// Works out which transcript line is playing and tells the page when that changes, which is rarely.
private struct ActiveLineTracker: View {
    @ObservedObject var playback: LibraryPlaybackController
    let segments: [TranscriptSegment]
    @Binding var active: UUID?

    var body: some View {
        let current = playback.isReady ? segments.first { playback.currentTime >= $0.startTime && playback.currentTime < $0.endTime }?.id : nil
        Color.clear.frame(height: 0).onChange(of: current) { _, line in if active != line { active = line } }
    }
}

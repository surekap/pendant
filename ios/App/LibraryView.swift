import ChinwaggleUI
import Domain
import PendantKit
import SwiftUI

/// What the library list shows: the recordings of the Mac and those that only this iPhone has, of all devices, in days, the
/// newest first.
struct LibraryDays {
    /// A recording that this iPhone made with the microphone of a device.
    struct Sound: Equatable {
        static let title = "Personal note"
        let recording: SoundRecording
        /// The name in the tag of the row.
        let device: String
        let lines: [QuickText.Line]
    }

    enum Row: Identifiable {
        /// `file`: an imported file, until the Mac has its recording.
        case recording(LibraryRecording), local(LocalRecording), sound(Sound), file(FileImports.Waiting)

        var id: String {
            switch self {
            case .recording(let one): one.id.uuidString
            case .local(let one): one.id
            case .sound(let one): one.recording.id.uuidString
            case .file(let one): one.id.uuidString
            }
        }
        var start: Date {
            switch self {
            case .recording(let one): one.startedAt
            case .local(let one): one.start
            case .sound(let one): one.recording.start
            case .file(let one): one.plan.start
            }
        }
        var title: String {
            switch self {
            case .recording(let one): one.title.isEmpty ? "No title" : one.title
            case .local: "New recording"
            case .sound: Sound.title
            case .file(let one): one.title
            }
        }
        var device: String {
            switch self {
            case .recording(let one): one.deviceTag
            case .local: "Pendant" // its pages are in the vault of the Pendant
            case .sound(let one): one.device
            case .file(let one): one.plan.device
            }
        }
        var seconds: TimeInterval? {
            switch self {
            case .recording(let one): one.duration
            case .local(let one): one.end.timeIntervalSince(one.start)
            case .sound(let one): one.recording.audio
            case .file(let one): one.plan.seconds
            }
        }
    }
    struct Day: Identifiable { let id: Date; let rows: [Row] }

    /// `hidden`: the IDs of sounds and files that must not show, because the Mac has them. `deleted`: the person deleted these here, and
    /// the library of the Mac still has them.
    static func days(_ recordings: [LibraryRecording], _ local: [LocalRecording], _ sounds: [Sound] = [], files: [FileImports.Waiting] = [], hidden: Set<UUID> = [], deleted: Set<UUID> = [], texts: [QuickText] = [], search: String, calendar: Calendar = .current) -> [Day] {
        let words = search.split(separator: " ").map(String.init)
        // The Mac keeps the ID, and its text is the better one.
        let ofTheMac = hidden.union(recordings.map(\.id)), onlyHere = sounds.filter { !ofTheMac.contains($0.recording.id) }, files = files.filter { !ofTheMac.contains($0.id) }
        let own = Dictionary(sounds.map { ($0.recording.id, $0.lines) }) { first, _ in first }
        let rows = (recordings.filter { !deleted.contains($0.id) }.map(Row.recording) + local.map(Row.local) + onlyHere.map(Row.sound) + files.map(Row.file)).filter { row in
            words.isEmpty || found(row, words, QuickRules.lines(of: row, in: texts, own: UUID(uuidString: row.id).flatMap { own[$0] } ?? []))
        }
        return Dictionary(grouping: rows) { calendar.startOfDay(for: $0.start) }
            .map { Day(id: $0.key, rows: $0.value.sorted { $0.start > $1.start }) }.sorted { $0.id > $1.id }
    }

    /// Each word must be somewhere in the recording.
    static func found(_ row: Row, _ words: [String], _ draft: [QuickText.Line]) -> Bool {
        words.allSatisfy { word in
            func has(_ text: String) -> Bool { text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            if has(row.title) || has(row.device) || draft.contains(where: { has($0.text) }) { return true }
            guard case .recording(let recording) = row else { return false }
            return has(recording.notes) || recording.tags.contains(where: has) || recording.speakerNames.values.contains(where: has)
                || recording.actionItems.contains { has($0.text) } || recording.latestSummary.map { has($0.text) } ?? false
                || recording.visibleSegments.contains { has($0.text) }
        }
    }

    static func name(of day: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }
}

struct LibraryView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: LibraryStore
    @ObservedObject var quick: QuickTextMaker
    @ObservedObject var clips: ClipTexts
    @ObservedObject var soundLink: SoundLink
    @ObservedObject var files: FileImports
    /// Not the whole `Glasses`: during a recording it changes many times in a second.
    @State private var sounds: [SoundRecording] = []
    @State private var preparing: UUID?
    @State private var asksDelete: SoundRecording?
    @State private var search = ""
    @State private var showsState = false
    @State private var showsLink = false
    @State private var showsAssistant = false
    @ObservedObject private var start = AssistantStart.shared
    @State private var path: [Place] = []

    /// `local`: the ID of a recording that the Mac has not imported yet.
    enum Place: Hashable { case recording(UUID), local(String), clip(UUID), glasses }

    var body: some View {
        NavigationStack(path: $path) {
            LookList {
                notices
                if search.isEmpty { GlassesSection(glasses: model.glasses) { NavigationLink("Glasses", value: Place.glasses) } }
                let days = LibraryDays.days(library.recordings, library.local, sounds.map { .init(recording: $0, device: Glasses.device, lines: clips.lines(of: $0.id)) }, files: files.waiting, hidden: library.idsOfTheMac, deleted: soundLink.deletedHere, texts: quick.texts, search: search)
                ForEach(days) { day in
                    Section { ForEach(day.rows) { link($0).listRowBackground(Color.clear).listRowSeparatorTint(Color.lookLine) } } header: { DayTitle(text: LibraryDays.name(of: day.id)) }
                }
                // Also with recordings that only this iPhone has, the person must know why the others are not here.
                if days.isEmpty || (search.isEmpty && !library.hasLibrary && library.local.isEmpty) { empty }
            }
            .onReceive(model.glasses.$recordings) { sounds = $0 }
            .onReceive(model.glasses.$preparing) { preparing = $0 }
            .clipDeletion($asksDelete, model)
            .navigationTitle("Recordings")
            .navigationDestination(for: Place.self) { place in
                switch place {
                // One page: the Mac's recording takes the place of the iPhone's with the same ID, also while it is open.
                case .recording(let id), .clip(let id):
                    if library.recording(id) == nil, place == .clip(id) || sounds.contains(where: { $0.id == id }) {
                        ClipView(model: model, glasses: model.glasses, clips: clips, quick: quick, link: soundLink, player: model.player, id: id)
                    } else {
                        RecordingView(model: model, library: library, player: model.player, quick: quick, clips: clips, link: soundLink, id: id)
                    }
                case .glasses: GlassesPage(app: model)
                case .local(let id): LocalRecordingView(model: model, library: library, player: model.player, quick: quick, id: id)
                }
            }
            .searchable(text: $search, prompt: "Title, text, notes, people")
            .refreshable {
                await model.askTheMac()
                library.refresh()
                while library.isRefreshing { try? await Task.sleep(for: .milliseconds(100)) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { PhoneStatusChip(model: model, library: library) { showsState = true } }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) { AskButton { showsAssistant = true } }
                ToolbarItem(placement: .topBarTrailing) { GoLiveButton(live: model.live) }
            }
            .sheet(isPresented: $showsState) { StateView(model: model, library: library, quick: quick, journal: model.journal) }
            .sheet(isPresented: $showsLink) { LinkView(model: model) }
            .sheet(isPresented: $showsAssistant) { AssistantPage(model: model, assistant: model.assistant) }
            .onChange(of: start.opened) { showsAssistant = true }
            .onChange(of: start.wanted, initial: true) {
                guard start.wanted != nil else { return }
                // The page would take the place of the tour, and the tour ends with a question of the system.
                guard !TourStore.holdsQuestions() else { return _ = start.take() }
                (showsState, showsLink, showsAssistant) = (false, false, true)
            }
            #if targetEnvironment(simulator)
            .task {
                if MadeUpStart.screen == "state" { showsState = true }
                if MadeUpStart.screen == "link" { showsLink = true }
                if MadeUpAssistant.what != nil { showsAssistant = true }
                if MadeUpStart.screen == "glasses" { path = [.glasses] }
                while MadeUpStart.screen == "recording", path.isEmpty {
                    try? await Task.sleep(for: .milliseconds(200))
                    if let one = library.recordings.first(where: { $0.title == MadeUpStart.title }) { path = [.recording(one.id)] }
                }
                while MadeUpStart.screen == "local", path.isEmpty {
                    try? await Task.sleep(for: .milliseconds(200))
                    if let one = library.local.first { path = [.local(one.id)] }
                }
                while MadeUpStart.screen == "clip", path.isEmpty {
                    try? await Task.sleep(for: .milliseconds(200))
                    if let one = model.glasses.recordings.first { path = [.clip(one.id)] }
                }
            }
            #endif
            .safeAreaInset(edge: .bottom) { PlayBarWhenNeeded(player: model.player) }
        }
        .liveBar(model.live)
        .glassesBar(model.glasses)
        .glassesSharing(model.glasses)
    }

    @ViewBuilder private func link(_ row: LibraryDays.Row) -> some View {
        let draft = QuickRules.lines(of: row, in: quick.texts, own: UUID(uuidString: row.id).map(clips.lines) ?? [])
        switch row {
        case .recording(let recording):
            // After a failure, the row says that and not the draft.
            let draft = recording.processingState == .failed ? [] : draft
            NavigationLink(value: Place.recording(recording.id)) {
                RecordingRow(row: row, draft: draft, state: recording.listState, isPrivate: recording.isPrivate, isWaiting: library.isWaiting(recording.id))
            }
        case .local(let local):
            NavigationLink(value: Place.local(local.id)) { RecordingRow(row: row, draft: draft, state: "Waiting for text") }
        case .file(let file):
            Button { files.isShown = true } label: {
                RecordingRow(row: row, draft: [], state: file.text(hasLink: model.hasLink, macTakesSound: soundLink.macTakesSound), isWaiting: model.hasLink && file.isReady && file.progress.map { $0.waiting > 0 } ?? true)
            }
            .foregroundStyle(.primary)
            .accessibilityHint("Shows the imported files")
        case .sound(let sound):
            let id = sound.recording.id
            let state = SoundLink.line(soundLink.progress[id]) ?? ClipTexts.line(clips.check(of: id), clips.status(of: id), hasText: !draft.isEmpty, damaged: sound.recording.damaged, isPreparing: preparing == id)
            NavigationLink(value: Place.clip(id)) { RecordingRow(row: row, draft: state == nil ? draft : [], state: state, isWaiting: model.hasLink && soundLink.progress[id].map { $0.waiting > 0 } ?? false) }
                .swipeActions {
                    Button("Delete", systemImage: "trash") { asksDelete = sound.recording }.tint(.red)
                    share(sound.recording).tint(.blue)
                }
                .contextMenu {
                    share(sound.recording)
                    Button("Delete", systemImage: "trash", role: .destructive) { asksDelete = sound.recording }
                }
        }
    }

    /// Not a `ShareLink`: in a swipe, its sheet does not stay open. See `GlassesSharing`.
    private func share(_ recording: SoundRecording) -> some View {
        Button("Share sound", systemImage: "square.and.arrow.up") { Task { await model.glasses.share(recording, playing: model.player.file) { library.mayShare(recording.id) } } }
            .disabled(preparing != nil || !library.mayShare(recording.id)) // one at a time, or the sheet would open with another recording than the last one
    }

    @ViewBuilder private var notices: some View {
        if model.choseICloud, let cloud = model.cloud { CloudNotice(cloud: cloud, hasLibrary: library.hasLibrary) }
        if !model.hasLink, !model.usesICloud, model.step != .waitForFirstUnlock {
            Section {
                Text("Link this iPhone with the Pendant app on your Mac. Then your recordings go to the Mac, and their text comes back.")
                Button("Link with the Mac") { showsLink = true }
            }
        } else if model.hasLink, model.step == .addPendant, !model.macCollects {
            Section {
                Text("The Mac is linked. Now add the Pendant, and the iPhone collects its recordings by itself.")
                Button("Add Pendant") { model.addPendant() }
            }
        }
        if model.hasLink { QuickQuestion(model: model, quick: quick) }
        let behind = files.behind(library.idsOfTheMac)
        if !behind.isEmpty {
            Section {
                Button { files.isShown = true } label: {
                    Label(behind.count == 1 ? "1 imported file is not completely on the Mac" : "\(behind.count) imported files are not completely on the Mac", systemImage: "square.and.arrow.down")
                }
            }
        }
        if let problem = library.fileProblem { Section { Problem(text: problem) } }
        ForEach(library.needThePerson) { item in
            Section { DecisionRow(library: library, item: item) }
        }
        ForEach(library.changes?.messages ?? []) { message in
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(message.title).font(.headline)
                    Text(message.text)
                    Button("OK") { library.close(message) }
                }
            }
        }
        if library.problem != nil, library.hasLibrary {
            Section {
                Text("The Mac cannot be reached. This is its library from \(library.date.map(ClockTime.text) ?? "before").").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    /// An empty list must say why it is empty.
    @ViewBuilder private var empty: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search).listRowBackground(Color.clear)
        } else if library.hasLibrary {
            WagNote(mood: .listening, saying: .emptyList(fact: "New recordings of the Pendant come here.")).listRowBackground(Color.clear)
        } else if model.choseICloud, model.cloud?.status.canSend != true { // `CloudNotice` says why
        } else if let problem = library.problem ?? model.macProblem {
            ContentUnavailableView("The library is not here yet", systemImage: "wifi.exclamationmark", description: Text(problem.text)).listRowBackground(Color.clear)
        } else if model.hasLink {
            ContentUnavailableView { ProgressView() } description: { Text("The library comes from the Mac.") }.listRowBackground(Color.clear)
        }
    }
}

struct Problem: View {
    let text: String
    var body: some View { Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.primary).symbolRenderingMode(.multicolor) }
}

/// The parts of a row side by side, or one below the other when the text is very large.
struct RowLayout<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @ViewBuilder let content: Content

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        layout { content }
    }
}

/// What recorded it.
struct DeviceTag: View {
    let name: String
    var body: some View {
        Text(name).font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.lookTag, in: Capsule()).foregroundStyle(Color.lookSoftInk).fixedSize()
    }
}

/// One recording in the list. All devices have the same row.
struct RecordingRow: View {
    let row: LibraryDays.Row
    let draft: [QuickText.Line]
    /// The second line, when there is no draft.
    let state: String?
    var isPrivate = false
    var isWaiting = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        RowLayout {
            Text(ClockTime.clock(row.start)).font(.subheadline.monospacedDigit()).foregroundStyle(Color.lookSoftInk)
            VStack(alignment: .leading, spacing: 4) {
                RowLayout {
                    Text(row.title).font(.headline).foregroundStyle(Color.lookInk).lineLimit(2)
                    Spacer(minLength: 0)
                    if let seconds = row.seconds { Text(ClockTime.short(seconds)).font(.subheadline.monospacedDigit()).foregroundStyle(Color.lookSoftInk).fixedSize() }
                }
                if let first = draft.first { line { DraftMark(); Text(first.text).lineLimit(1) } } else if let state { line { Text(state).lineLimit(size.isAccessibilitySize ? 2 : 1) } }
                line {
                    DeviceTag(name: row.device)
                    if isPrivate { Label("Private", systemImage: "lock.fill").labelStyle(.titleAndIcon).font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3).background(Color.lookTag, in: Capsule()).fixedSize() }
                    if isWaiting { Image(systemName: "arrow.triangle.2.circlepath").accessibilityLabel("Waits for the Mac") }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func line(@ViewBuilder _ content: () -> some View) -> some View { HStack(spacing: 6) { content() }.font(.subheadline).foregroundStyle(Color.lookSoftInk) }
}

extension LibraryRecording {
    /// The second line of its row in the list.
    var listState: String? {
        if processingState == .failed { return "The text could not be made" }
        if isEmptyTranscript { return "No speech" }
        return transcriptSegments.isEmpty ? "Waiting for text" : semanticPreview.map { String($0.prefix(160)) }
    }
}

/// An edit that the Mac did not make. The person decides.
struct DecisionRow: View {
    @ObservedObject var library: LibraryStore
    let item: ChangeQueue.Item

    private var isDelete: Bool { if case .delete = item.change.edit { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title).font(.headline)
            if isDelete, item.state == .needsDecision, !library.isOnTheMac(item.change.recordingID) {
                Text(item.message ?? "This recording is not in the library any more.")
                Button("OK") { library.drop(item) }.buttonStyle(.borderless)
            } else if isDelete, item.state == .needsDecision {
                Text(item.message ?? "You deleted this recording here, but it changed on the Mac after you saw it. It was not deleted.")
                HStack {
                    Button("Delete it", role: .destructive) { library.deleteAnyway(item) }
                    Spacer()
                    Button("Keep it") { library.drop(item) }
                }
                .buttonStyle(.borderless)
            } else {
                Text(item.state == .notFound ? "This recording is not on the Mac any more, so your change could not be saved there." : item.message ?? "The Mac could not make this change.")
                Text(item.change.edit.text).textSelection(.enabled).foregroundStyle(.secondary)
                Button("Discard my change", role: .destructive) { library.drop(item) }.buttonStyle(.borderless)
            }
        }
    }
}

/// Times as the person reads them, with 24 hours like the Mac app.
enum ClockTime {
    static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        let part = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", part.hour ?? 0, part.minute ?? 0)
    }

    static func text(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return clock(date) }
        if Calendar.current.isDateInYesterday(date) { return "yesterday \(clock(date))" }
        return "\(date.formatted(.dateTime.day().month())) \(clock(date))"
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes < 1 ? "<1 min" : minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// A glasses recording can be a few seconds long.
    static func short(_ seconds: TimeInterval) -> String { seconds < 59.5 ? "\(Int(seconds.rounded())) s" : minutes(seconds) }

    /// The place in a recording: "1:02:03" or "2:03".
    static func place(_ seconds: TimeInterval) -> String {
        let all = Int(max(0, seconds))
        return all >= 3_600 ? String(format: "%d:%02d:%02d", all / 3_600, all / 60 % 60, all % 60) : String(format: "%d:%02d", all / 60, all % 60)
    }
}

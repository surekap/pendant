import Domain
import SwiftUI

/// What the library list shows: the recordings of the Mac and those that wait for it, in days, the newest first.
struct LibraryDays {
    enum Row: Identifiable {
        case recording(LibraryRecording), local(LocalRecording)
        var id: String { switch self { case .recording(let one): one.id.uuidString; case .local(let one): one.id } }
        var start: Date { switch self { case .recording(let one): one.startedAt; case .local(let one): one.start } }
    }
    struct Day: Identifiable { let id: Date; let rows: [Row] }

    static func days(_ recordings: [LibraryRecording], _ local: [LocalRecording], texts: [QuickText] = [], search: String, calendar: Calendar = .current) -> [Day] {
        let words = search.split(separator: " ").map(String.init)
        let rows = (recordings.map(Row.recording) + local.map(Row.local)).filter { row in
            words.isEmpty || found(row, words, QuickRules.lines(of: row, in: texts))
        }
        return Dictionary(grouping: rows) { calendar.startOfDay(for: $0.start) }
            .map { Day(id: $0.key, rows: $0.value.sorted { $0.start > $1.start }) }.sorted { $0.id > $1.id }
    }

    /// Each word must be somewhere in the recording.
    static func found(_ row: Row, _ words: [String], _ draft: [QuickText.Line]) -> Bool {
        words.allSatisfy { word in
            func has(_ text: String) -> Bool { text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            if draft.contains(where: { has($0.text) }) { return true }
            guard case .recording(let recording) = row else { return false }
            return has(recording.title) || has(recording.notes) || recording.tags.contains(where: has) || recording.speakerNames.values.contains(where: has)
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
    @State private var search = ""
    @State private var showsState = false
    @State private var showsLink = false
    @State private var path: [Place] = []

    /// `local`: the ID of a recording that the Mac has not imported yet.
    enum Place: Hashable { case recording(UUID), local(String), clip(UUID) }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                notices
                if search.isEmpty { GlassesSection(model: model, glasses: model.glasses, clips: model.clips, quick: quick, player: model.player) }
                let days = LibraryDays.days(library.recordings, library.local, texts: quick.texts, search: search)
                ForEach(days) { day in
                    Section(LibraryDays.name(of: day.id)) {
                        ForEach(day.rows) { row in
                            let draft = QuickRules.lines(of: row, in: quick.texts)
                            switch row {
                            case .recording(let recording):
                                NavigationLink(value: Place.recording(recording.id)) { RecordingRow(recording: recording, draft: draft, isWaiting: library.isWaiting(recording.id)) }
                            case .local(let local):
                                NavigationLink(value: Place.local(local.id)) { LocalRow(model: model, player: model.player, recording: local, draft: draft) }
                            }
                        }
                    }
                }
                if days.isEmpty { empty }
            }
            .navigationTitle("Recordings")
            .navigationDestination(for: Place.self) { place in
                switch place {
                case .recording(let id): RecordingView(model: model, library: library, player: model.player, quick: quick, id: id)
                case .local(let id): LocalRecordingView(model: model, library: library, player: model.player, quick: quick, id: id)
                case .clip(let id): ClipView(model: model, glasses: model.glasses, clips: model.clips, quick: quick, player: model.player, id: id)
                }
            }
            .searchable(text: $search, prompt: "Title, text, notes, people")
            .refreshable {
                await model.askTheMac()
                library.refresh()
                while library.isRefreshing { try? await Task.sleep(for: .milliseconds(100)) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { GoLiveButton(model: model, live: model.live) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showsState = true } label: {
                        Label("State", systemImage: model.allProblems.isEmpty ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle.fill")
                    }
                    .tint(model.allProblems.isEmpty ? .accentColor : .orange)
                    .accessibilityLabel(model.allProblems.isEmpty ? "State" : "State: \(model.allProblems.count) problems")
                }
            }
            .sheet(isPresented: $showsState) { StateView(model: model, library: library, quick: quick, journal: model.journal) }
            .sheet(isPresented: $showsLink) { LinkView(model: model) }
            #if targetEnvironment(simulator)
            .task {
                if MadeUpStart.screen == "state" { showsState = true }
                if MadeUpStart.screen == "link" { showsLink = true }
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

    @ViewBuilder private var notices: some View {
        if !model.hasLink, model.step != .waitForFirstUnlock {
            Section {
                Text("Link this iPhone with the Pendant app on your Mac. Then your recordings go to the Mac, and their text comes back.")
                Button("Link with the Mac") { showsLink = true }
            }
        } else if model.step == .addPendant, !model.macCollects {
            Section {
                Text("The Mac is linked. Now add the Pendant, and the iPhone collects its recordings by itself.")
                Button("Add Pendant") { model.addPendant() }
            }
        }
        if model.hasLink { QuickQuestion(model: model, quick: quick) }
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
            ContentUnavailableView("No recordings yet", systemImage: "waveform", description: Text("New recordings of the Pendant come here.")).listRowBackground(Color.clear)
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

struct RecordingRow: View {
    let recording: LibraryRecording
    let draft: [QuickText.Line]
    let isWaiting: Bool

    var body: some View {
        RowLayout {
            Text(ClockTime.clock(recording.startedAt)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(recording.title.isEmpty ? "No title" : recording.title).lineLimit(2)
                HStack(spacing: 6) {
                    if recording.isPrivate { Image(systemName: "lock.fill").accessibilityLabel("Private") }
                    if let first = draft.first {
                        DraftMark()
                        Text(recording.processingState == .failed ? "The text could not be made" : first.text).lineLimit(1)
                    } else if let state { Text(state) } else if let text = recording.semanticPreview { Text(text.prefix(160)).lineLimit(1) }
                    if isWaiting { Image(systemName: "arrow.triangle.2.circlepath").accessibilityLabel("A change waits for the Mac") }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let duration = recording.duration { Text(ClockTime.minutes(duration)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private var state: String? {
        if recording.processingState == .failed { return "The text could not be made" }
        if recording.isEmptyTranscript { return "No speech" }
        return recording.transcriptSegments.isEmpty ? "Waiting for text" : nil
    }
}

/// A recording that the Mac does not have in its library yet. It can be played, but not edited.
struct LocalRow: View {
    let model: AppModel
    @ObservedObject var player: Player
    let recording: LocalRecording
    let draft: [QuickText.Line]

    private var isPlaying: Bool { player.id == recording.id && player.isPlaying }

    var body: some View {
        RowLayout {
            Text(ClockTime.clock(recording.start)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                if let first = draft.first { HStack(alignment: .firstTextBaseline, spacing: 6) { DraftMark(); Text(first.text).lineLimit(2) } } else { Text("Waiting for text") }
                Text("On this iPhone").font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Text(ClockTime.minutes(recording.end.timeIntervalSince(recording.start))).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.circle.fill" : "play.circle") {
                if isPlaying { player.pause() } else { model.play(recording) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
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

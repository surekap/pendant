import ChinwaggleUI
import SwiftUI
import UniformTypeIdentifiers

struct ShareableText: Transferable {
    let text: String
    let allowed: @MainActor @Sendable () -> Bool

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .utf8PlainText) { item in
            guard await item.allowed() else { throw CocoaError(.fileReadNoPermission) }
            return Data(item.text.utf8)
        }
    }
}

/// The mark of a draft in a list.
struct DraftMark: View {
    var body: some View {
        Text("DRAFT").font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 2)
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1, dash: [3, 2])) }
            .foregroundStyle(.secondary).fixedSize().accessibilityLabel("Draft")
    }
}

/// One line of a draft. A tap plays it.
struct DraftLine: View {
    let line: QuickText.Line
    let allowed: @MainActor @Sendable () -> Bool
    let play: () -> Void

    var body: some View {
        Button(action: play) {
            VStack(alignment: .leading, spacing: 4) {
                Text(ClockTime.clock(line.start)).font(.caption.monospacedDigit())
                Text(line.text).multilineTextAlignment(.leading)
            }
            .foregroundStyle(Color.primary.opacity(0.65)) // grey, but easy to read
            .padding(.leading, 12)
            .overlay(alignment: .leading) { DashedLine().stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, dash: [4, 4])).frame(width: 2) }
        }
        .buttonStyle(.borderless).accessibilityHint("Plays from here")
        .contextMenu {
            if allowed() {
                Button("Copy this line as a draft", systemImage: "doc.on.doc") {
                    if allowed() { UIPasteboard.general.string = QuickShare.text([line]) }
                }
            }
        }
    }
}

/// Above a draft that has lines.
struct DraftHeader: View {
    let isFinal: Bool
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("DRAFT").font(.headline).accessibilityLabel("Draft")
            // Very large text would fill the screen, because the header stays at the top.
            if !size.isAccessibilitySize { Text(Self.banner(isFinal: isFinal)).font(.footnote) }
        }
        .foregroundStyle(.primary).textCase(nil).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    static func banner(isFinal: Bool) -> String {
        "Made on this iPhone. It can have mistakes. Hindi and Telugu are in Latin letters. "
            + (isFinal ? "The Mac will not replace this text by itself." : "The text from the Mac replaces it automatically.")
    }
}

struct DraftButtons: View {
    let lines: [QuickText.Line]
    let allowed: @MainActor @Sendable () -> Bool

    var body: some View {
        if allowed(), let text = QuickShare.text(lines) {
            RowLayout {
                Button("Copy draft", systemImage: "doc.on.doc") { if allowed() { UIPasteboard.general.string = text } }
                ShareLink("Share draft", item: ShareableText(text: text, allowed: allowed), preview: SharePreview("Draft"))
            }
            .buttonStyle(.bordered)
        }
    }
}

/// The draft lines of a recording, or how to get them. The text goes out only through `QuickShare`.
struct QuickTextView: View {
    @ObservedObject var quick: QuickTextMaker
    let lines: [QuickText.Line]
    /// The sound that waits for the text of the Mac.
    let span: DateInterval?
    let isFinal: Bool
    let job: QuickPages
    var allowed: @MainActor @Sendable () -> Bool = { true }
    let play: (QuickText.Line) -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        Section {
            if size.isAccessibilitySize, !lines.isEmpty { Text(DraftHeader.banner(isFinal: isFinal)).font(.footnote).foregroundStyle(.secondary) }
            ForEach(lines) { line in
                DraftLine(line: line, allowed: allowed) { play(line) }
            }
            work
            DraftButtons(lines: lines, allowed: allowed)
        } header: {
            if !lines.isEmpty { DraftHeader(isFinal: isFinal) }
        }
        .listRowSeparator(.hidden)
    }

    /// What the iPhone does now, and what the person can do.
    @ViewBuilder private var work: some View {
        if case .there(let job) = job, let working = quick.working, working.id == job.id {
            HStack {
                ProgressView()
                Text("Making the draft… \(Int(working.share * 100))%").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("Stop") { quick.stop() }.buttonStyle(.borderless)
            }
        } else if isCovered {
            if lines.isEmpty { Text(isFinal ? "No draft text." : "No draft text. The Mac makes the final text.").foregroundStyle(.secondary) }
        } else if quick.canMake {
            switch job {
            case .looking: EmptyView()
            case .missing: Text("The sound is not complete on this iPhone.").foregroundStyle(.secondary)
            case .there(let job):
                if quick.isWaiting(job.id) { Text("The draft waits for another one.").foregroundStyle(.secondary) } else {
                    if let problem = quick.problems[job.id] { Text(problem).foregroundStyle(.secondary) }
                    Button(lines.isEmpty ? "Make a draft" : "Make the rest of the draft") { quick.make(job) }.buttonStyle(.borderless)
                }
            }
        }
    }

    private var isCovered: Bool {
        if case .there(let job) = job, quick.isDone(job) { return true }
        return span.map { QuickRules.isCovered($0, by: quick.texts) } ?? false
    }
}

private struct DashedLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}

/// The page of a recording that the Mac has not imported yet. After the import it is the page of the Mac's recording.
struct LocalRecordingView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: LibraryStore
    @ObservedObject var player: Player
    @ObservedObject var quick: QuickTextMaker
    let id: String
    @State private var last: LocalRecording?
    /// The Mac's recording, looked for only when the library changes: the page is drawn again many times while it plays.
    @State private var ofTheMac: UUID?

    var body: some View {
        Group {
            if let recording = library.local.first(where: { $0.id == id }) {
                content(recording)
            } else if let ofTheMac {
                RecordingView(model: model, library: library, player: player, quick: quick, clips: model.clips, link: model.sounds, id: ofTheMac)
            } else {
                ContentUnavailableView("This recording is not in the list any more", systemImage: "waveform", description: Text("The Mac has its sound."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: library.local, initial: true) { look() }
        .onChange(of: library.recordings) { look() }
    }

    private func look() {
        if let recording = library.local.first(where: { $0.id == id }) { (last, ofTheMac) = (recording, nil) } else {
            ofTheMac = last.flatMap { QuickRules.recording(of: $0, in: library.recordings)?.id } ?? ofTheMac
        }
    }

    private func content(_ recording: LocalRecording) -> some View {
        LookList {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Waiting for text").font(.system(.title2, design: .serif).bold()).foregroundStyle(Color.lookInk)
                    Text("\(recording.start.formatted(.dateTime.weekday().day().month())) · \(ClockTime.clock(recording.start)) · \(ClockTime.minutes(recording.end.timeIntervalSince(recording.start)))")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("The Mac does not have this recording in its library yet.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .listRowSeparator(.hidden)
            QuickTextView(quick: quick, lines: QuickRules.lines(in: recording.span, of: quick.texts), span: recording.span, isFinal: false, job: .there(QuickJob(recording))) {
                model.play(recording, from: $0)
            }
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .bottom) { PlayBar(player: player, id: recording.id) { model.play(recording) } }
    }
}

/// The question of the first time, and what happens after "Download".
struct QuickQuestion: View {
    let model: AppModel
    @ObservedObject var quick: QuickTextMaker

    var body: some View {
        if quick.isOn == nil, let language = quick.language, language != .none {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Draft text on this iPhone").font(.headline)
                    Text("The iPhone can make a quick draft while you wait for the Mac. The sound stays on this iPhone.")
                    if language.isOnlyEnglish { Text("Drafts on this iPhone are only for English.") }
                    if language.mustDownload { Text("It must first download a language file from Apple.") }
                    HStack {
                        Button(language.mustDownload ? "Download" : "Turn on") { model.turnOnDrafts() }
                        Spacer()
                        Button("Not now") { quick.turnOff() }
                    }
                    .buttonStyle(.borderless)
                }
            }
        } else if quick.isDownloading {
            Section { HStack(spacing: 12) { ProgressView(); Text("The language file for drafts is coming.") } }
        } else if let problem = quick.downloadProblem {
            Section {
                Problem(text: problem)
                Button("Try again") { model.turnOnDrafts() }
            }
        }
    }
}

/// The switch in the State screen.
struct QuickSettings: View {
    let model: AppModel
    @ObservedObject var quick: QuickTextMaker

    var body: some View {
        if let language = quick.language {
            Section {
                if language == .none { Text("This iPhone cannot make drafts.") } else {
                    Toggle("Draft text on this iPhone", isOn: .init(get: { quick.isOn == true }, set: { if $0 { model.turnOnDrafts() } else { quick.turnOff() } }))
                    if quick.isDownloading { HStack(spacing: 12) { ProgressView(); Text("The language file is coming.") } }
                    if let problem = quick.downloadProblem { Problem(text: problem) }
                    if quick.isOn == true, language.mustDownload, !quick.isDownloading { Button("Download the language file") { model.turnOnDrafts() } }
                }
            } header: { Text("Drafts") } footer: {
                if language != .none {
                    Text("A quick text while you wait for the Mac. The sound stays on this iPhone."
                        + (language.mustDownload ? " It must first download a language file from Apple." : "") + (language.isOnlyEnglish ? " Drafts on this iPhone are only for English." : ""))
                }
            }
        }
    }
}

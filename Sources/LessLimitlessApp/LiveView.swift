import Domain
import PendantKit
import SwiftUI

/// The live text of a session that goes on, and the sessions whose final transcript is not ready.
struct LiveView: View {
    @EnvironmentObject private var live: LiveController
    @EnvironmentObject private var phone: PhoneLinkController
    @EnvironmentObject private var client: PendantClient
    @EnvironmentObject private var library: LibraryController
    @State private var follows = true
    @State private var openedID: UUID?

    private var scribe: LiveScribe { live.scribe }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding()
            Divider()
            if scribe.session == nil { withoutSession } else { text }
        }
        .navigationTitle("Live")
        .onAppear { live.isPageVisible = true }
        .onDisappear { live.isPageVisible = false }
        .sheet(item: Binding(get: { library.recordings.first { $0.id == openedID } }, set: { openedID = $0?.id })) { recording in
            NavigationStack {
                LibraryDetailView(recording: recording)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { openedID = nil } } }
            }
            .frame(minWidth: 760, minHeight: 560)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let session = scribe.session {
                    Circle().fill(scribe.state == .live ? .red : .secondary).frame(width: 10, height: 10).accessibilityHidden(true)
                    Text(stateText).font(.headline)
                    Text(session.start, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("Not live").font(.headline).foregroundStyle(.secondary)
                }
                Spacer()
                languageMenu
                if scribe.session != nil || live.isOnHere {
                    Button("Stop") { live.stop() }.help("Ends only the live view. The Pendant keeps recording.")
                } else if phone.collector == .mac {
                    Button("Go live") { live.goLiveHere() }.disabled(client.state != .ready)
                }
            }
            Text("Live text can have mistakes. The final transcript replaces it."
                + (live.models.keys.contains { $0.locale == "mul-IN" } ? " Indian languages are written in Latin letters here." : ""))
                .font(.caption).foregroundStyle(.secondary)
            if !live.onlyInTheFinalTranscript.isEmpty {
                Label("No live text for \(SpokenLanguages.list(live.onlyInTheFinalTranscript)). It is only in the final transcript.", systemImage: "info.circle").font(.callout)
            }
            if !withoutModel.isEmpty {
                Label("No live text for \(SpokenLanguages.list(withoutModel)) yet: download the model in the language menu.", systemImage: "info.circle").font(.callout)
            }
            if scribe.session != nil, let problem = engineText { Label(problem, systemImage: "exclamationmark.triangle").font(.callout) }
            if scribe.hasStoreProblem {
                Label("The live text could not be saved or deleted on the disk.", systemImage: "exclamationmark.triangle").font(.callout)
            }
        }
    }

    private var stateText: String {
        switch scribe.state {
        case .none, .noNewAudio: "No new audio"
        case .live: "LIVE"
        case .catchingUp(let minutes): "Catching up: about \(minutes) min of older audio"
        case .wrongClock: "The clock of the Pendant is wrong"
        case .noContact: "No contact with the iPhone"
        }
    }

    private var engineText: String? {
        switch scribe.engine {
        case .idle, .writing: nil
        case .stopped: "The live text stopped. The recording goes on."
        case .noModel: "There is no live text in this session."
        }
    }

    private var withoutModel: [String] { live.models.filter { $0.value != .ready }.flatMap(\.key.languages).sorted() }

    private var languageMenu: some View {
        Menu(live.languages.isEmpty ? "English" : SpokenLanguages.list(live.languages)) {
            Section("Languages of this session") {
                ForEach(SpokenLanguages.choices, id: \.self) { code in
                    Toggle(SpokenLanguages.name(code) + (live.onlyInTheFinalTranscript.contains(code) ? " (only in the final transcript)" : ""),
                           isOn: Binding(get: { live.languages.contains(code) }, set: { live.set(code, $0) }))
                }
            }
            Section("Models from Apple") {
                ForEach(live.models.keys.sorted { $0.locale < $1.locale }, id: \.self) { recognizer in
                    let names = SpokenLanguages.list(recognizer.languages)
                    switch live.models[recognizer] {
                    case .ready: Text("\(names): ready")
                    case .downloading: Text("\(names): downloading…")
                    case .failed: Button("\(names): download failed. Try again") { live.download(recognizer) }
                    case .missing, nil: Button("\(names): download") { live.download(recognizer) }
                    }
                }
            }
        }
        .fixedSize()
    }

    // MARK: - Text

    private var text: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(scribe.finished) { LiveLineRow(line: $0, isChanging: false) }
                    ForEach(scribe.changing) { LiveLineRow(line: $0, isChanging: true) }
                    Color.clear.frame(height: 1).id("now")
                }
                .padding()
            }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting { follows = false }
                if phase == .idle, context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - 40 { follows = true }
            }
            .onChange(of: scribe.changing) { if follows { proxy.scrollTo("now", anchor: .bottom) } }
            .onChange(of: scribe.finished.count) { if follows { proxy.scrollTo("now", anchor: .bottom) } }
            .onAppear { proxy.scrollTo("now", anchor: .bottom) }
            .overlay(alignment: .bottom) {
                if !follows {
                    Button("Jump to now", systemImage: "arrow.down") { follows = true; proxy.scrollTo("now", anchor: .bottom) }
                        .buttonStyle(.borderedProminent).padding()
                }
            }
        }
    }

    private var withoutSession: some View {
        List {
            Section {
                Text(phone.collector == .iPhone ? "Press Go live on your iPhone." : "Press Go live to read the text while people speak. The Pendant must be connected.")
                    .foregroundStyle(.secondary)
            }
            if !scribe.earlier.isEmpty || !scribe.replaced.isEmpty {
                Section("Earlier sessions") {
                    ForEach(scribe.earlier.reversed()) { session in
                        DisclosureGroup {
                            ForEach(session.lines) { LiveLineRow(line: $0, isChanging: false) }
                        } label: {
                            HStack {
                                Text(session.start, format: .dateTime.day().month().hour().minute())
                                Text("The final transcript is not ready.").foregroundStyle(.secondary)
                                Spacer()
                                Button("Delete live text", systemImage: "trash") { scribe.delete(session.id) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                                    .help("Deletes only the live text. The recording stays.")
                            }
                        }
                    }
                    ForEach(scribe.replaced.reversed()) { session in
                        HStack {
                            Text(session.start, format: .dateTime.day().month().hour().minute())
                            ForEach(session.recordings, id: \.self) { id in
                                if let title = live.title(of: id) { Button(title) { openedID = id }.buttonStyle(.link) }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct LiveLineRow: View {
    let line: LiveLine
    let isChanging: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(line.start, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            if line.isGap {
                Text("\(max(1, Int(line.end.timeIntervalSince(line.start).rounded()))) seconds are missing here").italic().foregroundStyle(.secondary)
            } else {
                Text(line.text).foregroundStyle(isChanging ? .secondary : .primary).textSelection(.enabled)
                if let language = line.language { Text(SpokenLanguages.name(language)).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

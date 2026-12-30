import ChinwaggleUI
import PendantKit
import SwiftUI
import UIKit

/// What the bar and the page say, in plain words.
struct LiveWords: Equatable {
    /// Why there is no text now.
    enum Trouble: Equatable { case needsDownload, fileComes, cannot, stopped }

    let title: String
    let detail: String?
    var trouble: Trouble?

    init(_ says: LiveSays, _ engine: LiveScribe.Engine, _ language: QuickLanguage?, isDownloading: Bool) {
        // Without the engine, "Live" alone would be wrong.
        trouble = isDownloading ? .fileComes : language == QuickLanguage.none ? .cannot : language?.mustDownload == true ? .needsDownload : engine == .stopped ? .stopped : nil
        switch trouble {
        case .cannot: (title, detail) = ("No live text", "This iPhone cannot write text. Your recording goes on.")
        case .fileComes: (title, detail) = ("The language file is coming", "The live text starts when it is here. Your recording goes on.")
        case .needsDownload: (title, detail) = ("The language file is missing", "The iPhone needs a file from Apple to write text. This needs the internet one time. Your recording goes on.")
        case .stopped: (title, detail) = ("The live text stopped", "Your recording goes on.")
        case nil: (title, detail) = (says.title, says.detail)
        }
    }
}

/// The red bar during a session. A tap opens the page. A sheet covers the screen below it, so each sheet has its own.
private struct LiveBar: ViewModifier {
    @ObservedObject var live: Live
    @Environment(\.liveQuick) private var quick
    @State private var showsPage = false

    func body(content: Content) -> some View {
        // Not `safeAreaInset`: the navigation bar of the content would be under the red bar.
        VStack(spacing: 0) {
            if live.isOn, let quick {
                HStack {
                    Button { showsPage = true } label: { LiveBarText(live: live, quick: quick).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
                        .buttonStyle(.plain).accessibilityHint("Shows the live text")
                    Button("Stop") { live.stop() }.buttonStyle(.bordered).tint(.white)
                }
                .foregroundStyle(.white)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.red.ignoresSafeArea(edges: .top))
            }
            content
        }
        .onChange(of: live.asksPage, initial: true) { if live.asksPage { (showsPage, live.asksPage) = (true, false) } }
        .sheet(isPresented: $showsPage) { if let quick { LivePage(live: live, quick: quick) } }
    }
}

private struct LiveBarText: View {
    @ObservedObject var live: Live
    @ObservedObject var quick: QuickTextMaker

    var body: some View {
        VStack(alignment: .leading) {
            Text(LiveWords(live.says, live.engine, quick.language, isDownloading: quick.isDownloading).title).font(.headline)
            Text("Tap to read. \(live.says.recording)").font(.caption)
        }
        .accessibilityElement(children: .combine)
    }
}

extension EnvironmentValues {
    /// The language file of the live text. `PendantApp` gives it one time, for all bars.
    @Entry var liveQuick: QuickTextMaker?
}

extension View {
    func liveBar(_ live: Live) -> some View { modifier(LiveBar(live: live)) }
}

/// "Go live" on the main screen.
struct GoLiveButton: View {
    @ObservedObject var live: Live

    var body: some View {
        if !live.isOn, !live.there.isEmpty {
            Button { live.start() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                    Text("Go live")
                }
                .font(.subheadline.weight(.semibold))
            }
            .fixedSize() // the navigation bar would show only the icon
            .disabled(live.isEnding)
            .accessibilityLabel("Go live").accessibilityHint("Shows the text on this iPhone while people speak")
        }
    }
}

/// The text while people speak, large and easy to read.
struct LivePage: View {
    @ObservedObject var live: Live
    @ObservedObject var quick: QuickTextMaker
    @Environment(\.dismiss) private var dismiss
    @State private var follows = true

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                text
            }
            .background(Color.lookGround)
            .navigationTitle("Live text").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.accessibilityHint(live.isOn ? "The live text goes on" : "") }
                ToolbarItem(placement: .confirmationAction) {
                    if live.isOn { Button("Stop") { live.stop() }.tint(.red) } else { Button("Go live") { live.start(opensPage: false) }.disabled(live.isEnding || live.there.isEmpty) }
                }
            }
        }
        .onAppear { live.isPageVisible = true }
        .onDisappear { live.isPageVisible = false }
    }

    private var words: LiveWords { LiveWords(live.says, live.engine, quick.language, isDownloading: quick.isDownloading) }

    /// Only with something to choose.
    @ViewBuilder private var choice: some View {
        if live.there.count > 1 {
            VStack(alignment: .leading, spacing: 6) {
                Text("Listen to").font(.footnote).foregroundStyle(Color.lookSoftInk).accessibilityHidden(true)
                Picker("Listen to", selection: .init(get: { live.chosen ?? "" }, set: { live.choose($0) })) { ForEach(live.there) { Text($0.name).tag($0.id) } }
                    .pickerStyle(.segmented).disabled(live.isEnding)
            }
            .padding(.bottom, 6)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            choice
            HStack(spacing: 8) {
                if live.isOn {
                    Circle().fill(live.says.isLive && words.trouble == nil ? Color.red : Color.lookSoftInk).frame(width: 10, height: 10).accessibilityHidden(true)
                    Text(words.title).font(.headline)
                } else if live.isEnding { ProgressView(); Text("Writing the last words").font(.headline) } else { Text("Stopped").font(.headline) }
                Spacer()
                DraftMark()
            }
            if live.isOn {
                if let detail = words.detail { Text(detail).font(.subheadline) }
                if let problem = quick.downloadProblem { Problem(text: problem).font(.subheadline) }
                switch words.trouble {
                case .needsDownload: Button("Download the language file") { Task { await quick.download() } }.buttonStyle(.lookMainCompact)
                case .stopped: Button("Try again") { live.newEngine() }.buttonStyle(.lookMainCompact)
                case .cannot, .fileComes, nil: EmptyView()
                }
                Text("\(live.says.recording) Keep this app open: the text stops while the iPhone is locked, and catches up on the last 10 minutes when you come back.")
                    .font(.footnote).foregroundStyle(Color.lookSoftInk)
            } else {
                if let problem = live.problem { Problem(text: problem).font(.subheadline) }
                Text("\(live.lines.isEmpty ? "There is no live text." : "This draft stays with the recording until the text of the Mac comes.") \(live.after)").font(.subheadline)
            }
        }
        .foregroundStyle(Color.lookInk)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color.lookSurface)
    }

    private var text: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    // One list: a line keeps its ID when it is finished. With two lists, its row kept the old text.
                    ForEach(live.lines + live.changing) { line in LiveRow(line: line, isChanging: live.changing.contains { $0.id == line.id }) }
                    Color.clear.frame(height: 1).id("now")
                }
                .padding()
            }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting { follows = false }
                if phase == .idle, context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - 40 { follows = true }
            }
            .onChange(of: live.changing) { if follows { proxy.scrollTo("now", anchor: .bottom) } }
            .onChange(of: live.lines.count) { if follows { proxy.scrollTo("now", anchor: .bottom) } }
            .onAppear { proxy.scrollTo("now", anchor: .bottom) }
            .overlay(alignment: .bottom) {
                if !follows {
                    Button("Jump to now", systemImage: "arrow.down") {
                        follows = true
                        proxy.scrollTo("now", anchor: .bottom)
                    }
                    .buttonStyle(.lookMainCompact).padding()
                }
            }
        }
    }
}

/// One line. No text selection: a draft goes out only through `QuickShare`.
private struct LiveRow: View {
    let line: LiveLine
    let isChanging: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(ClockTime.clock(line.start)).font(.caption.monospacedDigit()).foregroundStyle(Color.lookSoftInk)
            if line.isGap {
                Text("No live text until \(ClockTime.clock(line.end)). The sound is in the recording.").font(.subheadline).foregroundStyle(Color.lookSoftInk)
            } else {
                Text(line.text).font(.title2).foregroundStyle(isChanging ? Color.lookSoftInk : Color.lookInk)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

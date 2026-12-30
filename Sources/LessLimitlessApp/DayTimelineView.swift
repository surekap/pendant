import ChinwaggleUI
import Domain
import PendantKit
import SwiftUI

private enum DayZoom: String, CaseIterable, Identifiable {
    case fit, four, sixteen
    var id: Self { self }
    var label: String {
        switch self {
        case .fit: "Fit"
        case .four: "4×"
        case .sixteen: "16×"
        }
    }
    var factor: Double {
        switch self {
        case .fit: 1
        case .four: 4
        case .sixteen: 16
        }
    }
}

/// The day as a lane from the first sound to the last: every recording a block, its bursts drawn inside it with their
/// loudness. Drag to pick a stretch, then cut it out as a conversation before anything is transcribed.
struct DayTimelineView: View {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @State private var day = Calendar.current.startOfDay(for: Date())
    @State private var pickedInitialDay = false
    @State private var zoom: DayZoom = .fit
    @State private var selection: DateInterval?
    @State private var openedID: UUID?
    @State private var showingRecap = false
    @State private var title = ""
    @State private var levels: [UUID: [UInt8]] = [:]
    @State private var audioSeconds: [UUID: TimeInterval] = [:]
    @State private var loadedPath: [UUID: String] = [:]
    /// What a cut or a delete of a stretch works on.
    @State private var stretchAudio: [UUID: KnownStretchAudio] = [:]
    @StateObject private var playback = LibraryPlaybackController()
    @State private var playingID: UUID?
    @State private var clickedPlayhead: Date?
    @State private var stopAt: TimeInterval?
    @State private var pendingDelete: DayDelete?
    @State private var deleteError: String?
    @State private var cutError: String?

    private var dayInterval: DateInterval {
        DateInterval(start: day, end: Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400))
    }

    /// The audio that was read for the file that the recording has now.
    private var knownAudio: [UUID: StretchAudio] {
        library.recordings.reduce(into: [:]) { if let known = stretchAudio[$1.id], known.isCurrent(for: $1) { $0[$1.id] = known.audio } }
    }

    /// Also from before the recording grew: the buttons stay on while the audio is read again.
    private func usableAudio(_ blocks: [DayBlock]) -> [UUID: StretchAudio] {
        blocks.reduce(into: [:]) { $0[$1.id] = stretchAudio[$1.id]?.audio(for: $1.recording) }
    }

    private func seconds(of recording: LibraryRecording, in audio: [UUID: StretchAudio]) -> TimeInterval? {
        audio[recording.id].flatMap { $0.problem == nil ? $0.seconds : nil } ?? audioSeconds[recording.id]
    }

    /// Everything that the view needs of the day and the selection. `body` makes it once and hands it on.
    private struct Shown {
        let blocks: [DayBlock]
        let selection: DaySelection?
        let playhead: Date?
    }

    private func makeShown() -> Shown {
        let audio = knownAudio
        let blocks = DayBlock.blocks(of: library.recordings, in: dayInterval) { seconds(of: $0, in: audio) }
        return Shown(blocks: blocks, selection: selection.map { DaySelection($0, blocks: blocks, audio: usableAudio(blocks), transcribing: library.transcribingID) { seconds(of: $0, in: audio) } }, playhead: playhead)
    }

    /// First sound to last sound of the day, with a little room at both ends.
    private func laneRange(_ all: [DayBlock]) -> DateInterval? {
        guard let start = all.map(\.span.start).min(), let end = all.map(\.span.end).max() else { return nil }
        let pad = Swift.max(60, end.timeIntervalSince(start) * 0.02)
        return DateInterval(start: start.addingTimeInterval(-pad), end: end.addingTimeInterval(pad))
    }

    /// Where the playhead is on the clock: the sound being played, else the last place clicked.
    private var playhead: Date? {
        if let playingID, let recording = library.recordings.first(where: { $0.id == playingID }) {
            return recording.wallClock(atOffset: playback.currentTime)
        }
        return clickedPlayhead
    }

    private func loadKey(_ blocks: [DayBlock]) -> String {
        blocks.map { "\($0.id)|\($0.recording.mediaRelativePath ?? "")" }.joined(separator: ",")
    }

    /// Also asks again for a selected recording that could not be read: an import can have been at work then.
    private func stretchKey(_ shown: Shown) -> String {
        let again = shown.selection?.block.map { stretchAudio[$0.id]?.audio.problem != nil ? $0.id.uuidString : "" } ?? ""
        return loadKey(shown.blocks) + "|" + again
    }

    var body: some View {
        let shown = makeShown()
        let request = shown.selection?.delete(whileCutting: library.isCuttingConversations)
        return NavigationStack {
            VStack(spacing: 0) {
                header
                Divider()
                content(shown, request)
            }
            .frame(maxHeight: .infinity, alignment: .top) // a day with recordings has a fixed height, and it stood in the middle
            .navigationTitle("Day")
            .navigationDestination(item: $openedID) { id in
                if let recording = library.recordings.first(where: { $0.id == id }) { LibraryDetailView(recording: recording) }
            }
        }
        .sheet(isPresented: $showingRecap) { DayRecapSheet(day: day) }
        .onDeleteCommand { if let request { pendingDelete = request } }
        .confirmationDialog(
            deleteTitle, isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible, presenting: pendingDelete
        ) { pending in
            Button("Delete", role: .destructive) { confirmDelete(pending) }
        } message: { pending in
            Text(deleteMessage(pending))
        }
        .alert("Could not delete", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("OK") { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
        .alert("Could not cut", isPresented: Binding(get: { cutError != nil }, set: { if !$0 { cutError = nil } })) {
            Button("OK") { cutError = nil }
        } message: {
            Text(cutError ?? "")
        }
        .task { pickInitialDay() }
        .task(id: loadKey(shown.blocks)) { await loadLevels(shown.blocks) }
        .task(id: stretchKey(shown)) { await loadStretchAudio(shown.blocks) }
        .onChange(of: playback.currentTime) { _, time in
            if let stopAt, playback.isPlaying, time >= stopAt { playback.toggle() }
        }
        .onDisappear { stopPlayback() }
    }

    @ViewBuilder
    private func content(_ shown: Shown, _ request: DayDelete?) -> some View {
        if let range = laneRange(shown.blocks) {
            DayLane(blocks: shown.blocks, levels: levels, range: range, zoom: zoom.factor, playhead: shown.playhead, selection: $selection,
                    onOpen: { openedID = $0 }, onPlayhead: { place($0) })
            Divider()
            playerBar(shown.playhead)
            Divider()
            actionBar(shown.selection, request)
        } else {
            ContentUnavailableView("No recordings this day", systemImage: "calendar", description: Text("Pick another day, or sync your pendant."))
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 12) {
            Button { moveDay(by: -1) } label: { Image(systemName: "chevron.left") }
            DatePicker("Day", selection: Binding(get: { day }, set: { day = Calendar.current.startOfDay(for: $0); selection = nil }),
                       displayedComponents: .date)
                .labelsHidden()
            Button { moveDay(by: 1) } label: { Image(systemName: "chevron.right") }
            Button("Today") { day = Calendar.current.startOfDay(for: Date()); selection = nil }
            Button("Recap") { showingRecap = true }.help("Sum up this day from its conversation summaries")
            Spacer()
            legend
            Picker("Zoom", selection: $zoom) {
                ForEach(DayZoom.allCases) { (item: DayZoom) in Text(item.label).tag(item) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(10)
    }

    private var legend: some View {
        HStack(spacing: 10) {
            legendItem("Transcribed", Color.lookPrimary)
            legendItem("Waiting", .orange)
            legendItem("Not transcribed", .gray)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func legendItem(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(text)
        }
    }

    // MARK: playback

    private func block(at time: Date) -> DayBlock? {
        makeShown().blocks.first { $0.span.start <= time && time <= $0.span.end }
    }

    /// A click or the start of a drag puts the playhead there; if sound is playing it jumps along.
    private func place(_ time: Date) {
        clickedPlayhead = time
        if playback.isPlaying { play(from: time) }
    }

    /// Plays the recording under `time` from there to the end of the selection (or of the recording).
    private func play(from start: Date? = nil) {
        guard let time = start ?? playhead ?? selection?.start, let block = block(at: time) else { return }
        let recording = block.recording
        let end = selection.flatMap { $0.contains(time) ? $0.end : nil }
        guard let range = recording.playback(from: time, through: end, audioSeconds: seconds(of: recording, in: knownAudio)) else {
            if playback.isPlaying { playback.toggle() } // no sound from there to the end of the selection
            return
        }
        Task {
            guard let url = await library.mediaURL(for: recording) else { return }
            if playingID != recording.id {
                playback.load(url)
                playingID = recording.id
            }
            stopAt = range.stop
            playback.seek(to: range.start)
            if !playback.isPlaying { playback.toggle() }
        }
    }

    private func stopPlayback() {
        playback.stop()
        playingID = nil
        stopAt = nil
    }

    private func togglePlayback() {
        if playback.isPlaying { playback.toggle() } else { play() }
    }

    private func setSelection(start: Date? = nil, end: Date? = nil) {
        guard let time = start ?? end else { return }
        let current = selection ?? DateInterval(start: time, end: time)
        let newStart = start ?? current.start, newEnd = end ?? current.end
        selection = DateInterval(start: Swift.min(newStart, newEnd), end: Swift.max(newStart, newEnd))
    }

    private func playerBar(_ playhead: Date?) -> some View {
        HStack(spacing: 12) {
            Button { togglePlayback() } label: { Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill") }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(playhead == nil && selection == nil)
                .help("Play from the playhead to the end of the selection")
            Button { playback.skip(by: -15) } label: { Image(systemName: "gobackward.15") }.disabled(!playback.isReady)
            Button { playback.skip(by: 15) } label: { Image(systemName: "goforward.15") }.disabled(!playback.isReady)
            if let playhead {
                Text(Self.time(playhead)).font(.callout.monospacedDigit())
                Button("Start Here") { setSelection(start: playhead) }.help("Make the selection start at the playhead")
                Button("End Here") { setSelection(end: playhead) }.help("Make the selection end at the playhead")
            } else {
                Text("Click the lane to place the playhead, then press Space to listen.").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: actions

    private func actionBar(_ selected: DaySelection?, _ request: DayDelete?) -> some View {
        HStack(spacing: 12) {
            if let selected {
                Text("\(Self.time(selected.interval.start))–\(Self.time(selected.interval.end)) · \(Self.length(selected.interval.duration))")
                    .font(.callout.monospacedDigit())
                if let block = selected.block {
                    DeviceTag(name: block.recording.deviceTag)
                    selectionActions(block, selected)
                } else {
                    Text("Select inside one recording to cut it out.").foregroundStyle(.secondary).lineLimit(1)
                }
                if let note = note(selected) {
                    Text(note).foregroundStyle(.secondary).lineLimit(2)
                }
                // Pinned to the right, so a narrow window squeezes the title field and not the buttons that matter.
                Spacer(minLength: 8)
                deleteButton(selected, request)
                Button("Clear") { selection = nil }
            } else {
                Text("Drag along the lane to select a stretch, or click a recording to select all of it. Then cut it out or delete it.").foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(10)
        .background(Color.lookSurface)
    }

    /// Why the stretch cannot go, or how the sound that goes differs from the selection.
    private func note(_ selected: DaySelection) -> String? {
        if let problem = selected.problem(for: .delete) { return problem }
        guard selected.covered.isEmpty, case .plan(let plan) = selected.outcome else { return nil }
        if plan.isWhole { return "This is the whole recording." }
        return plan.difference.map { "\(Self.time(plan.start))–\(Self.time(plan.end)) goes. \($0)" }
    }

    @ViewBuilder
    private func selectionActions(_ block: DayBlock, _ selected: DaySelection) -> some View {
        let blocker = selected.problem(for: .cut)
        TextField("Title of the conversation", text: $title)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 100, maxWidth: 260)
        Button("Cut Out as Conversation") { if case .plan(let plan) = selected.outcome { cut(block.recording, plan) } }
            .disabled(blocker != nil || library.isCuttingConversations)
            .help(blocker ?? "Makes this stretch its own recording. The rest is kept, but not transcribed.")
        Button("Open") { openedID = block.recording.id }
        if block.recording.processingState != .ready && block.recording.processingState != .processing {
            Button("Transcribe") { transcribe(block.recording) }
                .disabled(settings.transcriptionChoice == nil)
        }
    }

    // MARK: delete

    /// The delete key does the same as this button.
    private func deleteButton(_ selected: DaySelection, _ request: DayDelete?) -> some View {
        let title = switch request {
        case .recordings(let list): list.count == 1 ? "Delete Recording…" : "Delete \(list.count) Recordings…"
        case .stretch, nil: selected.block == nil ? "Delete…" : "Delete Selection…"
        }
        let help = selected.problem(for: .delete) ?? (selected.block == nil && selected.covered.isEmpty
            ? "Select a stretch inside one recording, or a whole recording, to delete it."
            : "Removes the selected sound. What is left on either side stays as its own recording.")
        return Button(title, role: .destructive) { pendingDelete = request }
            .disabled(request == nil)
            .help(help)
    }

    private var deleteTitle: String {
        switch pendingDelete {
        case .recordings(let list)?: list.count == 1 ? "Delete “\(list[0].title)”?" : "Delete \(list.count) recordings?"
        case .stretch(let recording, let plan)?:
            plan.isWhole ? "Delete the whole recording “\(recording.title)”?"
                : "Delete \(Self.time(plan.start))–\(Self.time(plan.end)) from “\(recording.title)”?"
        case nil: ""
        }
    }

    private func deleteMessage(_ pending: DayDelete) -> String {
        switch pending {
        case .recordings(let list):
            "\(list.count == 1 ? "Its" : "Their") audio, transcript, summary, notes and tasks are removed permanently. This can't be undone."
                + (list.count > 1 ? " Recordings only partly inside the selection are kept." : "")
        case .stretch(let recording, let plan): plan.deleteMessage(for: recording)
        }
    }

    private func confirmDelete(_ pending: DayDelete) {
        selection = nil
        stopPlayback()
        Task {
            switch pending {
            case .recordings(let list):
                await library.deleteRecordings(
                    list, encounterGapMilliseconds: settings.encounterGapMilliseconds,
                    job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend
                )
            case .stretch(let recording, let plan):
                let done = await library.deleteRange(
                    of: recording, plan: plan,
                    encounterGapMilliseconds: settings.encounterGapMilliseconds,
                    job: settings.transcriptionChoice,
                    summaryBackend: settings.automaticSummaryBackend
                )
                if !done { deleteError = library.errorMessage ?? "The stretch could not be deleted." }
            }
        }
    }

    private func cut(_ recording: LibraryRecording, _ plan: StretchPlan) {
        let name = title
        Task {
            let done = await library.cutRange(
                of: recording, plan: plan, title: name,
                encounterGapMilliseconds: settings.encounterGapMilliseconds,
                job: settings.transcriptionChoice,
                summaryBackend: settings.automaticSummaryBackend
            )
            if done { self.selection = nil; title = "" } else { cutError = library.errorMessage ?? "The recording could not be cut." }
        }
    }

    private func transcribe(_ recording: LibraryRecording) {
        guard let job = settings.transcriptionChoice else { return }
        Task { await library.transcribe(recording, job: job) }
    }

    // MARK: data

    private func moveDay(by days: Int) {
        stopPlayback()
        clickedPlayhead = nil
        day = Calendar.current.date(byAdding: .day, value: days, to: day) ?? day
        selection = nil
    }

    private func pickInitialDay() {
        guard !pickedInitialDay else { return }
        pickedInitialDay = true
        if let newest = library.recordings.filter({ $0.mediaRelativePath != nil }).map(\.startedAt).max() {
            day = Calendar.current.startOfDay(for: newest)
        }
    }

    /// Reads where the recordings of the day can be cut. One look at the vault does for all of them.
    private func loadStretchAudio(_ blocks: [DayBlock]) async {
        let missing = blocks.map(\.recording).filter { recording in
            stretchAudio[recording.id].map { !$0.isCurrent(for: recording) || $0.audio.problem != nil } ?? true
        }
        guard !missing.isEmpty else { return }
        let found = await library.stretchAudio(of: missing, encounterGapMilliseconds: settings.encounterGapMilliseconds)
        for recording in missing {
            if let audio = found[recording.id] { stretchAudio[recording.id] = KnownStretchAudio(audio, of: recording) }
        }
    }

    private func loadLevels(_ blocks: [DayBlock]) async {
        for block in blocks {
            let recording = block.recording
            guard let path = recording.mediaRelativePath, loadedPath[recording.id] != path else { continue }
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("\(AppIdentity.libraryFolderName)/levels")
            // The cache is looked at first: asking for the audio may mean decoding it from the pendant's pages.
            var profile = await Task.detached(priority: .utility) { AudioLevels.cachedProfile(cacheKey: path, cacheDirectory: caches) }.value
            if profile == nil, let url = await library.mediaURL(for: recording) {
                profile = try? await AudioFiles.withPCMWAV(url) { wav in
                    await Task.detached(priority: .utility) { AudioLevels.profile(of: wav, cacheKey: path, cacheDirectory: caches) }.value
                }
            }
            if let profile {
                audioSeconds[recording.id] = profile.seconds
                levels[recording.id] = profile.levels
            }
            loadedPath[recording.id] = path
        }
    }

    static func time(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    static func length(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d h %02d min", total / 3600, total % 3600 / 60) : String(format: "%d min %02d s", total / 60, total % 60)
    }
}

/// The drawn lane: hour ticks, one block per recording, bursts and loudness inside, and the selection.
private struct DayLane: View {
    let blocks: [DayBlock]
    let levels: [UUID: [UInt8]]
    let range: DateInterval
    let zoom: Double
    let playhead: Date?
    @Binding var selection: DateInterval?
    let onOpen: (UUID) -> Void
    let onPlayhead: (Date) -> Void
    private let height: CGFloat = 170

    var body: some View {
        GeometryReader { proxy in
            ScrollView(.horizontal) {
                let width = Swift.max(proxy.size.width, proxy.size.width * zoom)
                canvas(width: width)
                    .frame(width: width, height: height)
                    .gesture(drag(width: width))
                    .gesture(taps(width: width))
            }
            .frame(height: height + 16)
        }
        .frame(height: height + 16)
    }

    private func canvas(width: CGFloat) -> some View {
        Canvas { context, size in
            drawTicks(&context, size)
            for block in blocks { drawBlock(&context, block, size) }
            drawSelection(&context, size)
            drawPlayhead(&context, size)
        }
    }

    // MARK: time and position

    private func x(_ date: Date, _ width: CGFloat) -> CGFloat {
        CGFloat(date.timeIntervalSince(range.start) / range.duration) * width
    }

    private func date(_ x: CGFloat, _ width: CGFloat) -> Date {
        range.start.addingTimeInterval(Double(Swift.max(0, Swift.min(width, x)) / width) * range.duration)
    }

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4).onChanged { value in
            let a = date(value.startLocation.x, width), b = date(value.location.x, width)
            selection = DateInterval(start: Swift.min(a, b), end: Swift.max(a, b))
        }
        .onEnded { value in onPlayhead(Swift.min(date(value.startLocation.x, width), date(value.location.x, width))) }
    }

    /// A click selects the recording under it; a double click opens it.
    private func taps(width: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2).onEnded { tap in
            if let block = block(at: tap.location.x, width) { onOpen(block.id) }
        }
        .exclusively(before: SpatialTapGesture(count: 1).onEnded { tap in
            selection = block(at: tap.location.x, width)?.span
            onPlayhead(date(tap.location.x, width))
        })
    }

    private func block(at x: CGFloat, _ width: CGFloat) -> DayBlock? {
        let when = date(x, width)
        return blocks.first { $0.span.start <= when && when <= $0.span.end }
    }

    // MARK: drawing

    private func color(for recording: LibraryRecording) -> Color {
        if recording.skipTranscription { return .gray }
        switch recording.processingState {
        case .ready: return recording.transcriptSegments.isEmpty ? .gray : Color.lookPrimary
        case .captured, .queued, .processing: return .orange
        case .failed: return .red
        }
    }

    private func drawTicks(_ context: inout GraphicsContext, _ size: CGSize) {
        let steps: [Double] = [60, 300, 900, 1800, 3600, 7200]
        let perSecond = Double(size.width) / range.duration
        let step = steps.first { $0 * perSecond >= 80 } ?? 7200
        let calendar = Calendar.current
        var tick = calendar.date(bySetting: .second, value: 0, of: range.start) ?? range.start
        tick = Date(timeIntervalSinceReferenceDate: (tick.timeIntervalSinceReferenceDate / step).rounded(.up) * step)
        while tick <= range.end {
            let px = x(tick, size.width)
            var line = Path()
            line.move(to: CGPoint(x: px, y: 16))
            line.addLine(to: CGPoint(x: px, y: size.height))
            context.stroke(line, with: .color(.secondary.opacity(0.25)), lineWidth: 0.5)
            let parts = calendar.dateComponents([.hour, .minute], from: tick)
            let label = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
            context.draw(Text(label).font(.caption2.monospacedDigit()).foregroundStyle(.secondary), at: CGPoint(x: px + 3, y: 1), anchor: .topLeading)
            tick = tick.addingTimeInterval(step)
        }
    }

    private func drawBlock(_ context: inout GraphicsContext, _ block: DayBlock, _ size: CGSize) {
        let tint = color(for: block.recording)
        let left = x(block.span.start, size.width), right = x(block.span.end, size.width)
        let top: CGFloat = 20, bottom = size.height - 4
        let frame = CGRect(x: left, y: top, width: Swift.max(2, right - left), height: bottom - top)
        context.fill(Path(roundedRect: frame, cornerRadius: 6), with: .color(tint.opacity(0.12)))
        context.stroke(Path(roundedRect: frame, cornerRadius: 6), with: .color(tint.opacity(0.7)), lineWidth: 1)
        let values = levels[block.id]
        let scale = Self.scale(of: values)
        for burst in block.bursts {
            drawBurst(&context, burst, values: values, scale: scale, tint: tint, size: size, top: top + 14, bottom: bottom - 2)
        }
        if frame.width > 70 {
            // A small block has only space for the title. The bar below names the device too.
            let name = frame.width > 160 ? "\(block.recording.deviceTag) · \(block.recording.title)" : block.recording.title
            var inside = context
            inside.clip(to: Path(frame))
            inside.draw(Text(name).font(.caption2).foregroundStyle(tint), at: CGPoint(x: frame.minX + 5, y: frame.minY + 2), anchor: .topLeading)
        }
    }

    private func drawBurst(
        _ context: inout GraphicsContext, _ burst: Burst, values: [UInt8]?, scale: ClosedRange<Double>,
        tint: Color, size: CGSize, top: CGFloat, bottom: CGFloat
    ) {
        let left = x(burst.wallStart, size.width), right = x(burst.wallEnd, size.width)
        let columns = Swift.max(1, Int((right - left).rounded(.up)))
        let seconds = burst.audioEnd - burst.audioStart
        var bars = Path()
        for column in 0..<columns {
            let from = burst.audioStart + seconds * Double(column) / Double(columns)
            let to = Swift.max(from + 1, burst.audioStart + seconds * Double(column + 1) / Double(columns))
            let level = Self.peak(values, from: from, to: to, scale: scale)
            let barHeight = Swift.max(1.5, (bottom - top) * CGFloat(level))
            bars.addRect(CGRect(x: left + CGFloat(column), y: bottom - barHeight, width: 1, height: barHeight))
        }
        context.fill(bars, with: .color(tint.opacity(values == nil ? 0.35 : 0.85)))
    }

    private func drawSelection(_ context: inout GraphicsContext, _ size: CGSize) {
        guard let selection else { return }
        let left = x(selection.start, size.width), right = x(selection.end, size.width)
        let frame = CGRect(x: left, y: 16, width: Swift.max(1, right - left), height: size.height - 16)
        context.fill(Path(frame), with: .color(Color.lookPrimary.opacity(0.18)))
        context.stroke(Path(frame), with: .color(Color.lookPrimary), lineWidth: 1.5)
    }

    private func drawPlayhead(_ context: inout GraphicsContext, _ size: CGSize) {
        guard let playhead, range.contains(playhead) else { return }
        let px = x(playhead, size.width)
        var line = Path()
        line.move(to: CGPoint(x: px, y: 14))
        line.addLine(to: CGPoint(x: px, y: size.height))
        context.stroke(line, with: .color(.red), lineWidth: 1.5)
        context.fill(Path(ellipseIn: CGRect(x: px - 4, y: 12, width: 8, height: 8)), with: .color(.red))
    }

    // MARK: levels

    /// The quiet and loud ends of a recording's levels, so bars use the full height whatever the volume.
    private static func scale(of values: [UInt8]?) -> ClosedRange<Double> {
        guard let values, values.count > 10 else { return 0...255 }
        let sorted = values.sorted()
        let low = Double(sorted[sorted.count / 10]), high = Double(sorted[sorted.count * 98 / 100])
        return low...Swift.max(high, low + 1)
    }

    private static func peak(_ values: [UInt8]?, from: Double, to: Double, scale: ClosedRange<Double>) -> Double {
        guard let values, !values.isEmpty else { return 0.4 }
        let start = Swift.max(0, Int(from)), end = Swift.min(values.count, Swift.max(start + 1, Int(to.rounded(.up))))
        guard start < end else { return 0 }
        let loudest = Double(values[start..<end].max() ?? 0)
        return Swift.max(0, Swift.min(1, (loudest - scale.lowerBound) / (scale.upperBound - scale.lowerBound)))
    }
}

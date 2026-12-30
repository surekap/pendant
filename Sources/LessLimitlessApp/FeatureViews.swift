import ChinwaggleUI
import AppKit
import PendantKit
import Domain
import Foundation
import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @State private var query = ""
    @State private var sortOrder: LibrarySortOrder = .newest
    @State private var hideEmpty = false
    @State private var selectedIDs: Set<UUID> = []
    /// Select mode: rows show checkboxes and a click ticks a row. Otherwise a click opens it.
    @State private var isSelecting = false
    @State private var openedID: UUID?
    @State private var showingDeleteSelectionConfirmation = false
    /// The selected recordings as they were when the dialog opened: only these may be deleted.
    @State private var shownInDialog: [LibraryRecording] = []
    @State private var mergeError: String?

    private var recordings: [LibraryRecording] {
        let base = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? library.recordings
            : library.searchResults.map(\.recording)
        let filtered = hideEmpty ? base.filter { !$0.isEmptyTranscript } : base
        return sortOrder.sort(filtered)
    }

    /// Day headers only make sense when the list is in date order.
    private var sections: [LibraryDayGroup] {
        sortOrder == .newest || sortOrder == .oldest
            ? LibraryDayGroup.groups(recordings)
            : [LibraryDayGroup(title: "Recordings", recordings: recordings)]
    }

    var body: some View {
        NavigationStack {
            Group {
                // The list is built once the recordings are loaded: created empty and filled a moment later,
                // its rows were measured too short on first launch (only titles showed, clipped).
                if library.hasLoaded {
                    List {
                        ForEach(sections) { group in
                            Section {
                                ForEach(group.recordings) { recording in
                                    LibraryRecordingRow(recording: recording, selecting: isSelecting, selected: selectedIDs.contains(recording.id))
                                        .contentShape(Rectangle())
                                        .onTapGesture { click(recording.id) }
                                        .contextMenu { rowMenu(for: selectedIDs.contains(recording.id) ? selectedIDs : [recording.id]) }
                                        .listRowSeparatorTint(Color.lookLine)
                                        .listRowBackground(selectedIDs.contains(recording.id) ? Color.lookHighlight : Color.clear)
                                }
                            } header: {
                                Text(group.title).font(.system(.title3, design: .serif).weight(.semibold)).foregroundStyle(Color.lookInk).textCase(nil).padding(.top, Space.s2)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .background(Color.lookGround)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .onDeleteCommand { if !selectedIDs.isEmpty { askToDelete(selectedIDs) } }
            .onExitCommand { if isSelecting { endSelecting() } }
            #if DEBUG
            // -madeUpOpen <title>: the page of one recording, for a picture.
            .task(id: library.hasLoaded) {
                if let title = UserDefaults.standard.string(forKey: "madeUpOpen") { openedID = library.recordings.first { $0.title == title }?.id }
            }
            #endif
            .navigationDestination(item: $openedID) { id in
                if let recording = library.recordings.first(where: { $0.id == id }) {
                    LibraryDetailView(recording: recording)
                }
            }
            .overlay {
                // Wag is for the calm empty list only. A problem with the library, and a search, get the plain text.
                if library.hasLoaded, recordings.isEmpty, query.isEmpty, library.errorMessage == nil {
                    WagNote(mood: .listening, saying: .emptyList(fact: "Sync your pendant to build your local library."))
                } else if library.hasLoaded, recordings.isEmpty {
                    ContentUnavailableView(
                        query.isEmpty ? "No local recordings" : "No matching recordings",
                        systemImage: query.isEmpty ? "waveform" : "magnifyingglass",
                        description: Text(library.errorMessage ?? (query.isEmpty ? "Sync your pendant to build your local library." : "Try other words."))
                    )
                }
            }
            .searchable(text: $query, prompt: "Search transcript, notes, tags, and summaries")
            .onChange(of: query) { _, value in
                selectedIDs.removeAll()
                Task { await library.search(value) }
            }
            .onChange(of: hideEmpty) { _, _ in selectedIDs.removeAll() }
            .task {
                await library.reload()
                await library.prunePendantAudio()
                // The transcription queue is taken up at launch by `BackgroundSync`, not by this window.
            }
            .onChange(of: settings.whisperModelPath) { _, _ in retryAfterSetupChange() }
            .onChange(of: settings.whisperExecutablePath) { _, _ in retryAfterSetupChange() }
            .safeAreaInset(edge: .top) {
                if let problem = settings.transcriptionSetupProblem, settings.downloadingModel == nil {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(problem).font(.callout)
                            Text("Recordings wait until it is fixed. Open Settings, then Advanced under Local transcription.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        SettingsLink { Text("Open Settings") }
                    }
                    .padding()
                    .background(.bar)
                } else if settings.needsModel || settings.downloadingModel != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Choose a transcription model").font(.headline)
                        Text("Recordings wait in the queue until a model is downloaded. You can change it later in Settings (⌘,).")
                            .font(.caption).foregroundStyle(.secondary)
                        WhisperModelPicker()
                    }
                    .padding()
                    .background(.bar)
                }
            }
            .navigationTitle("Library")
            .toolbar {
                if let total = library.transcriptionQueueTotal, total > 1 {
                    ToolbarItem {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Transcribing \(library.transcriptionQueueCompleted + 1) of \(total)")
                        }
                    }
                }
                ToolbarItem {
                    Menu {
                        Picker("Sort by", selection: $sortOrder) {
                            ForEach(LibrarySortOrder.allCases) { order in
                                Label(order.label, systemImage: order.symbol).tag(order)
                            }
                        }
                        Divider()
                        Toggle("Hide Recordings Without Speech", isOn: $hideEmpty)
                        Button("Select Recordings Without Speech") {
                            isSelecting = true
                            selectedIDs = Set(recordings.filter(\.isEmptyTranscript).map(\.id))
                        }
                    } label: {
                        Label("View", systemImage: "line.3.horizontal.decrease.circle")
                    }
                    .help("Sort the list, or hide or select recordings where no speech was found")
                }
                if isSelecting {
                    ToolbarItem {
                        Button("Select All") { selectedIDs = Set(recordings.map(\.id)) }
                    }
                    ToolbarItem {
                        Menu("\(selectedIDs.count) Selected") { rowMenu(for: selectedIDs) }
                            .disabled(selectedIDs.isEmpty)
                    }
                }
                ToolbarItem {
                    Button(isSelecting ? "Done" : "Select") { isSelecting ? endSelecting() : beginSelecting() }
                        .help(isSelecting ? "Stop selecting" : "Tick several recordings to delete, transcribe or merge them")
                }
            }
            .alert("Could not merge", isPresented: Binding(get: { mergeError != nil }, set: { if !$0 { mergeError = nil } })) {
                Button("OK") { mergeError = nil }
            } message: {
                Text(mergeError ?? "")
            }
            .confirmationDialog(
                "Delete \(shownInDialog.count) selected recording(s)? Their audio, stored pendant pages, transcripts, summaries and tasks are removed permanently. This can't be undone.",
                isPresented: $showingDeleteSelectionConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete \(shownInDialog.count) Selected", role: .destructive) {
                    let shown = shownInDialog
                    Task {
                        await library.deleteRecordings(
                            shown, encounterGapMilliseconds: settings.encounterGapMilliseconds,
                            job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend
                        )
                        selectedIDs.removeAll()
                    }
                }
            }
        }
    }

    private func askToDelete(_ ids: Set<UUID>) {
        shownInDialog = library.recordings.filter { ids.contains($0.id) }
        showingDeleteSelectionConfirmation = true
    }

    private func beginSelecting() { isSelecting = true }

    private func endSelecting() {
        isSelecting = false
        selectedIDs.removeAll()
    }

    /// Select mode ticks the row. Otherwise a click opens it, and Cmd- or Shift-click starts selecting with that row.
    private func click(_ id: UUID) {
        if isSelecting {
            if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
        } else if NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift) {
            isSelecting = true
            selectedIDs = [id]
        } else {
            openedID = id
        }
    }

    /// A model or whisper.cpp just became available: retry what failed for lack of it, and drain the queue.
    private func retryAfterSetupChange() {
        guard settings.transcriptionChoice != nil else { return }
        Task {
            await library.retryFailedTranscriptions()
            await library.processPendingTranscriptions(job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend)
        }
    }

    /// Right-click menu for the clicked row, or for the whole selection when it is part of it.
    @ViewBuilder
    private func rowMenu(for ids: Set<UUID>) -> some View {
        let picked = library.recordings.filter { ids.contains($0.id) }
        if let only = picked.first, picked.count == 1 {
            Button("Open") { openedID = only.id }
            Divider()
        }
        if !picked.isEmpty {
            Button("Transcribe Again") {
                guard let job = settings.transcriptionChoice else { return }
                Task {
                    for recording in picked where recording.mediaRelativePath != nil && (job.allowsPrivate || library.shareVisible(recording)) {
                        await library.transcribe(recording, job: job)
                    }
                }
            }
            .disabled(settings.transcriptionChoice == nil || picked.allSatisfy {
                $0.mediaRelativePath == nil || (settings.transcriptionMode == .online && !library.shareVisible($0))
            })
            Button("Summarize Again") {
                guard let backend = settings.summaryBackend else { return }
                Task {
                    for recording in picked where !recording.transcriptSegments.isEmpty && (backend is AppleIntelligenceBackend || library.shareVisible(recording)) {
                        await library.generateSummary(recording, backend: backend)
                    }
                }
            }
            .disabled(settings.summaryBackend == nil || picked.allSatisfy {
                $0.transcriptSegments.isEmpty || (settings.summaryProviderKind != .appleIntelligence && !library.shareVisible($0))
            })
            Button("Copy as Markdown") {
                guard library.canShare(picked) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(picked.map { $0.markdown() }.joined(separator: "\n---\n\n"), forType: .string)
            }
            .disabled(!picked.allSatisfy { library.shareVisible($0) })
            if picked.count >= 2 {
                Button("Merge \(picked.count) Conversations") {
                    Task {
                        let merged = await library.mergePendantRecordings(
                            ids: ids, encounterGapMilliseconds: settings.encounterGapMilliseconds,
                            job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend
                        )
                        if merged { selectedIDs.removeAll() } else { mergeError = library.errorMessage ?? "Could not merge these recordings." }
                    }
                }
                .disabled(library.isCuttingConversations || picked.contains { library.conversationEditBlocker(for: $0) != nil })
            }
            Divider()
            Button("Delete…", role: .destructive) {
                selectedIDs = ids
                askToDelete(ids)
            }
        }
    }
}

/// What recorded it.
struct DeviceTag: View {
    let name: String
    var body: some View { Text(name).font(.caption2.weight(.semibold)).padding(.horizontal, 7).padding(.vertical, 2).background(Color.lookTag, in: Capsule()).foregroundStyle(Color.lookSoftInk).fixedSize() }
}

private struct LibraryRecordingRow: View {
    @EnvironmentObject private var library: LibraryController
    let recording: LibraryRecording
    var selecting = false
    var selected = false

    private var activity: Activity? { library.activity(for: recording.id) }

    var body: some View {
        HStack(spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.lookPrimary : Color.lookSoftInk)
                    .imageScale(.large)
            }
            Image(systemName: sourceSymbol).font(.callout.weight(.medium)).foregroundStyle(Color.lookPrimary)
                .frame(width: 34, height: 34).background(Color.lookTag, in: Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(recording.title).font(.headline).foregroundStyle(Color.lookInk)
                if let activity {
                    ActivityLine(activity: activity).foregroundStyle(Color.lookPrimary)
                } else if let preview = recording.semanticPreview {
                    Text(preview).font(.subheadline).foregroundStyle(Color.lookInk.opacity(0.85)).lineLimit(2)
                } else {
                    Text(statusText)
                        .font(.subheadline).foregroundStyle(Color.lookSoftInk)
                }
                HStack(spacing: 6) {
                    DeviceTag(name: recording.deviceTag)
                    if let detail = recording.source.detail {
                        Text(detail)
                        Text("·")
                    }
                    Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened))
                    if let duration = recording.duration {
                        Text("·")
                        Text(duration.formattedDuration)
                    }
                    if recording.isPrivate { Image(systemName: "lock.fill").accessibilityLabel("Private").help("Other apps cannot get this recording") }
                    ForEach(recording.visibleTags, id: \.self) { Text($0).padding(.horizontal, 6).padding(.vertical, 1).background(Color.lookTag, in: Capsule()) }
                }.font(.caption).monospacedDigit().foregroundStyle(Color.lookSoftInk)
            }
            Spacer()
        }
        .padding(.vertical, 8)
    }

    /// `.ready` with no transcript segments means transcription ran and found no
    /// speech, not that it's still in progress — show that distinctly so it doesn't
    /// read as a stray processing-state word sitting where content would be.
    private var statusText: String {
        switch recording.processingState {
        case .ready: "No speech detected"
        case .captured, .queued:
            recording.mediaRelativePath == nil ? "No audio"
                : (recording.skipTranscription ? "Not transcribed. Open it and choose Transcribe." : "Waiting to be transcribed")
        case .processing: "Transcribing…"
        case .failed: "Transcription failed. Right-click and choose Transcribe Again."
        }
    }

    private var sourceSymbol: String {
        switch recording.source {
        case .pendant: "wave.3.right"
        case .macApplication, .systemAudio: "macwindow"
        case .imported: "arrow.down.doc"
        }
    }
}

struct RecordView: View {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @StateObject private var capture = MacAudioCaptureService()
    @State private var selectedApplication: MacAudioCaptureApplication?
    @State private var captureSystemAudio = true
    @State private var includeMicrophone = false

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                FeatureHeader(
                    symbol: capture.state == .recording ? "record.circle.fill" : "record.circle",
                    title: capture.state == .recording ? "Recording on this Mac" : "Record on this Mac",
                    subtitle: capture.errorMessage ?? statusText
                )
                GroupBox("Capture source") {
                    VStack(alignment: .leading, spacing: 14) {
                        Picker("Source", selection: $captureSystemAudio) {
                            Text("System audio").tag(true)
                            Text("One application").tag(false)
                        }.pickerStyle(.segmented)
                        if !captureSystemAudio {
                            Picker("Application", selection: $selectedApplication) {
                                Text("Choose an application…").tag(MacAudioCaptureApplication?.none)
                                ForEach(capture.eligibleApplications) { application in
                                    Text(application.name).tag(MacAudioCaptureApplication?.some(application))
                                }
                            }
                        }
                        Toggle("Include microphone", isOn: $includeMicrophone)
                        Divider()
                        LevelRow(label: "System audio", value: capture.systemAudioLevel)
                        if includeMicrophone { LevelRow(label: "Microphone", value: capture.microphoneLevel) }
                    }.padding(8)
                }
                HStack {
                    if capture.state == .recording {
                        Button("Stop Recording", systemImage: "stop.circle.fill") { Task { await capture.stop() } }
                            .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                    } else {
                        Button("Start Recording", systemImage: "record.circle.fill") { startCapture() }
                            .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                            .disabled(!captureSystemAudio && selectedApplication == nil)
                        Button("Refresh Applications") { Task { await capture.refreshEligibleApplications() } }
                    }
                }
                Text("Audio stays on this Mac and is saved as you record, so a crash loses little. Recording needs Screen Recording permission; the microphone is only asked for when you turn it on.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: 620)
            .padding(36)
        }
        .navigationTitle("Record")
        .task { await capture.refreshEligibleApplications() }
        .onAppear {
            capture.onRecordingFinished = { directory, request in
                Task {
                    await library.registerCapture(directory: directory, request: request)
                    await library.processPendingTranscriptions(job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend)
                }
            }
        }
    }

    private var statusText: String {
        switch capture.state {
        case .idle: "Preparing capture"
        case .requestingPermission: "Requesting permission"
        case .ready: "Ready to record locally"
        case .recording: "Recording locally"
        case .stopped: "Recording saved locally"
        case .failed: "Capture needs attention"
        }
    }

    private func startCapture() {
        let source: MacAudioCaptureSource = captureSystemAudio
            ? .systemAudio
            : .application(selectedApplication!)
        let request = MacAudioCaptureRequest(source: source, includeMicrophone: includeMicrophone)
        let root = AppIdentity.libraryRoot()
            .appendingPathComponent("MacCapture", isDirectory: true)
        Task { await capture.start(request: request, under: root) }
    }
}

private struct LevelRow: View {
    let label: String
    let value: Float
    var body: some View {
        HStack {
            Text(label).frame(width: 100, alignment: .leading)
            ProgressView(value: Double(value)).tint(Color.lookPrimary)
            Text("\(Int(value * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

struct PendantView: View {
    @State private var savedBytes: Int64?
    @EnvironmentObject private var client: PendantClient
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @EnvironmentObject private var sync: PendantSyncCoordinator
    @EnvironmentObject private var background: BackgroundSync
    @EnvironmentObject private var phone: PhoneLinkController

    var body: some View {
        page
            .task(id: library.recordings.count) { await client.refreshStoredPageCount() }
            .task(id: "\(library.recordings.count) \(sync.isSyncing)") { savedBytes = await library.pendantDataBytes() }
    }

    @ViewBuilder
    private var page: some View {
        if phone.collector == .iPhone { PhoneStateView(savedBytes: savedBytes) } else { content }
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: 24) {
                FeatureHeader(
                    symbol: "wave.3.right.circle",
                    title: client.connectedName ?? title,
                    subtitle: client.lastEvent
                )

                GroupBox {
                    VStack(spacing: 16) {
                        DetailLine(label: "Connection", value: stateLabel)
                        DetailLine(label: "Battery", value: client.batteryPercent.map { "\($0)%" } ?? "—")
                        DetailLine(label: "Saved on this Mac", value: savedBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "—")
                        if let status = client.deviceStatus {
                            if let used = status.usedPages, let total = status.totalPages {
                                DetailLine(label: "Pendant storage", value: "\(used) of \(total) pages used")
                            }
                            if let recording = status.recording {
                                DetailLine(label: "Pendant is", value: recording == .recording ? "Recording" : recording == .listening ? "Listening for speech" : "Not recording")
                            }
                        }
                        if let cleanup = client.lastCleanup {
                            DetailLine(label: "Last cleanup", value: cleanup)
                        }
                        if client.state == .ready {
                            DetailLine(label: "Sync status", value: client.isSyncIdle ? "Looks complete (no new pages recently)" : "Receiving pages…")
                        }
                        Divider()
                        Label(
                            settings.freePendantStorageAfterSync
                                ? "After a sync, the app asks the pendant to free pages safely stored on this Mac."
                                : "Sync only reads from the pendant. Nothing is deleted from it.",
                            systemImage: settings.freePendantStorageAfterSync ? "externaldrive.badge.minus" : "externaldrive.badge.checkmark"
                        )
                            .foregroundStyle(.secondary)
                    }.padding(8)
                } label: {
                    Label("Device", systemImage: "sensor")
                }

                if client.needsPairingReset { PairingResetCallout() }

                if !client.candidates.isEmpty, client.state != .ready {
                    GroupBox("Nearby pendants") {
                        VStack(spacing: 8) {
                            ForEach(client.candidates) { candidate in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(candidate.name).fontWeight(.medium)
                                        Text(candidate.id.uuidString).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(candidate.rssi == 0 ? "Remembered" : "\(candidate.rssi) dBm")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Button("Connect") { client.connect(to: candidate.id) }
                                        .disabled(client.state == .connecting || client.state == .discoveringServices)
                                }
                                .padding(.vertical, 4)
                            }
                        }.padding(8)
                    }
                }

                HStack {
                    if client.state == .disabled {
                        Button("Enable Bluetooth") { client.enable() }.buttonStyle(.borderedProminent)
                    } else if client.state == .ready {
                        Button("Sync") { background.syncNow() }
                        .buttonStyle(.borderedProminent)
                        .disabled(sync.isSyncing)
                        Button("Disconnect") { client.disconnect() }
                    } else {
                        Button("Scan Again") { client.scan() }.buttonStyle(.borderedProminent)
                            .disabled(!client.isWaitingForPendant
                                      && (client.state == .connecting || client.state == .discoveringServices))
                        Button("Stop Using Bluetooth") { client.disable() }
                    }
                }

                if client.state == .scanning || client.state == .connecting || client.state == .discoveringServices {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(client.state == .scanning ? "Looking for your pendant…"
                             : client.isWaitingForPendant ? "Waiting for your pendant to come into range…"
                             : "Connecting to the pendant…")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }

                if client.isRetryPending {
                    Label("Could not reach the Pendant. Trying again soon…", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let syncPhase = sync.phase {
                    VStack(spacing: 6) {
                        switch syncPhase {
                        case .reading:
                            // The pendant's used-page count is the best total available; it may
                            // not match pages received exactly, so the bar is capped at full.
                            if client.checkingLivePages {
                                ProgressView("Checking pages already saved on this Mac…").controlSize(.small)
                            } else if let used = client.deviceStatus?.usedPages, used > 0 {
                                ProgressView(value: Double(min(client.syncPagesReceived + client.syncPagesFlagged, used)), total: Double(used))
                                    .frame(maxWidth: 320)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            if !client.checkingLivePages {
                                Text("Reading pages from the pendant… \(client.syncPagesReceived) received (\(client.syncPagesNew) new)")
                            }
                        case .importing:
                            ProgressView().controlSize(.small)
                            Text("Importing recordings…")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } else if let syncStatusText = sync.statusText {
                    Text(syncStatusText).font(.caption).foregroundStyle(.secondary)
                }

                PendantHelp()

                if let error = client.pageVaultError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 620)
            .padding(36)
        }
        .navigationTitle("Pendant")
    }

    private var title: String {
        switch client.state {
        case .ready: "Pendant connected"
        case .scanning: "Looking for your pendant"
        case .connecting, .discoveringServices: "Connecting"
        default: "No pendant connected"
        }
    }

    private var stateLabel: String {
        switch client.state {
        case .disabled: "Bluetooth not started"
        case .bluetoothUnavailable: "Bluetooth unavailable"
        case .unauthorized: "Bluetooth permission needed"
        case .disconnected: "Not connected"
        case .scanning: "Looking for your pendant"
        case .connecting, .discoveringServices: "Connecting…"
        case .ready: "Connected"
        }
    }
}

/// "This is me" on a person who is not marked, "Me" on the one who is. A click on "Me" removes the mark.
private struct OwnerMarkButton: View {
    let name: String
    let isMe: Bool
    let action: () -> Void

    var body: some View {
        Button(isMe ? "Me" : "This is me", action: action)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(isMe ? .accentColor : nil)
            .help(isMe ? "This is you. Click to remove the mark." : "Mark \(name) as you. Your lines will be exported as \"You\".")
            .accessibilityLabel(isMe ? "\(name) is you. Remove the mark" : "Mark \(name) as you")
    }
}

/// Who is who: recordings that still have unnamed or guessed speakers, and everyone named so far with the voice
/// print that lets the next recording recognise them. Names here gate the automatic summary.
struct SpeakersView: View {
    @EnvironmentObject private var library: LibraryController
    private var needNames: [LibraryRecording] {
        library.recordings
            .filter { $0.hasUnnamedSpeakers || !$0.guessedSpeakerLabels.isEmpty }
            .sorted { $0.startedAt > $1.startedAt }
    }

    private var people: [(name: String, recordings: [LibraryRecording])] {
        var byName: [String: [LibraryRecording]] = [:]
        for recording in library.recordings.sorted(by: { $0.startedAt > $1.startedAt }) {
            for name in Set(recording.speakerNames.values) where !name.isEmpty { byName[name, default: []].append(recording) }
        }
        return byName.map { (name: $0.key, recordings: $0.value) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let known = Set(VoicePrints.people(in: library.recordings).keys)
        // Names are exact, so at most one row is "me".
        let owner = library.ownerProfile
        let orphanOwner = owner.name.flatMap { name in people.contains { owner.isOwner($0.name) } ? nil : name }
        NavigationStack {
            Group {
                if needNames.isEmpty && people.isEmpty && orphanOwner == nil {
                    ContentUnavailableView("No speakers yet", systemImage: "person.2", description: Text("Speakers show up here after a recording with several voices is transcribed."))
                } else {
                    List {
                        if !needNames.isEmpty {
                            Section("Needs names") {
                                ForEach(needNames) { recording in
                                    NavigationLink(value: TaskSource(recordingID: recording.id, segmentID: nil)) {
                                        HStack {
                                            Text(recording.title).lineLimit(1)
                                            Spacer()
                                            Text(status(of: recording)).font(.caption).foregroundStyle(.secondary)
                                            Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                        Section("People") {
                            if let orphanOwner {
                                HStack {
                                    Text("Marked as you: \(orphanOwner). This name is not in any recording.")
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Remove") { library.clearOwner() }
                                        .controlSize(.small)
                                        .accessibilityLabel("Remove the mark from \(orphanOwner)")
                                }
                            }
                            if people.isEmpty { Text("Nobody is named yet.").foregroundStyle(.secondary) }
                            ForEach(people, id: \.name) { person in
                                DisclosureGroup {
                                    ForEach(person.recordings) { recording in
                                        NavigationLink(value: TaskSource(recordingID: recording.id, segmentID: nil)) {
                                            Text(recording.title).lineLimit(1)
                                        }
                                    }
                                } label: {
                                    HStack {
                                        SpeakerNameField(name: person.name) { new in
                                            Task { await library.renamePerson(from: person.name, to: new) }
                                        }
                                        .frame(width: 200)
                                        OwnerMarkButton(name: person.name, isMe: owner.isOwner(person.name)) {
                                            if owner.isOwner(person.name) { library.clearOwner() } else { library.markOwner(person.name) }
                                        }
                                        Text("\(person.recordings.count) recording\(person.recordings.count == 1 ? "" : "s")" + (known.contains(person.name) ? " · voice known" : ""))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Text("Naming a speaker teaches Pendant the voice, on this Mac. Later recordings from the same person get the name by a guess. A guessed name is used at once, also in summaries and in the export, where it is marked as a guess. It teaches nothing until you press Confirm in the recording. Older recordings are learned in the background.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Speakers")
            .navigationDestination(for: TaskSource.self) { source in
                if let recording = library.recordings.first(where: { $0.id == source.recordingID }) {
                    LibraryDetailView(recording: recording, jumpTo: source.segmentID)
                }
            }
            .task { await library.learnVoices() }
        }
    }

    private func status(of recording: LibraryRecording) -> String {
        let guessed = recording.guessedSpeakerLabels.count
        let labels = Set(recording.transcriptSegments.compactMap(\.speaker))
        let unnamed = labels.filter { recording.speakerNames[$0]?.isEmpty ?? true }.count
        return [unnamed > 0 ? "\(unnamed) unnamed" : nil, guessed > 0 ? "\(guessed) guessed" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Where a task was said, for navigating there.
struct TaskSource: Hashable {
    let recordingID: UUID
    let segmentID: UUID?
}

/// One action item: tick it, double-click to edit, jump to its recording, or delete it.
struct TaskRow: View {
    @EnvironmentObject private var library: LibraryController
    let task: ActionItem
    let recording: LibraryRecording?
    /// Set on the recording's own page, where the line is a tab away rather than a navigation.
    var showSource: (() -> Void)?
    @State private var isEditing = false
    @State private var text = ""
    @FocusState private var fieldFocused: Bool
    @State private var remindersProblem: String?

    private var isCompleted: Bool { task.state == .completed }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                Task { await library.toggle(task) }
            } label: {
                Image(systemName: isCompleted ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isCompleted ? Color.green : Color.secondary)
            }.buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 4) {
                if isEditing {
                    TextField("Task", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .onSubmit(commitEdit)
                        .onExitCommand { isEditing = false }
                } else {
                    Text(task.text)
                        .strikethrough(isCompleted)
                        .foregroundStyle(isCompleted ? .secondary : .primary)
                        .onTapGesture(count: 2, perform: beginEdit)
                }
                HStack(spacing: 6) {
                    if let owner = task.owner { Text(owner) }
                    if task.sentToReminders == true { Label("In Reminders", systemImage: "bell") }
                    if let showSource { Button("Show in transcript", action: showSource).buttonStyle(.link) }
                    if let recording {
                        NavigationLink(value: TaskSource(recordingID: recording.id, segmentID: task.sourceSegmentID)) {
                            Text("\(recording.title) · \(recording.startedAt.formatted(date: .abbreviated, time: .shortened))")
                        }.buttonStyle(.plain)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
        .contextMenu {
            Button("Edit", action: beginEdit)
            Button("Add to Reminders") {
                Task {
                    do { try await library.addToReminders(task) }
                    catch { remindersProblem = error.localizedDescription }
                }
            }
            .disabled(task.sentToReminders == true || !library.recordings.contains { $0.id == task.recordingID && library.shareVisible($0) })
            Button("Delete", role: .destructive) { Task { await library.deleteActionItem(task) } }
        }
        .alert("Could not add to Reminders", isPresented: Binding(get: { remindersProblem != nil }, set: { if !$0 { remindersProblem = nil } })) {
        } message: {
            Text(remindersProblem ?? "")
        }
    }

    private func beginEdit() {
        text = task.text
        isEditing = true
        fieldFocused = true
    }

    private func commitEdit() {
        isEditing = false
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != task.text else { return }
        Task { await library.editActionItem(task, text: trimmed) }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var settings: AppSettingsController
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var loginItem: LoginItemController
    @EnvironmentObject private var gateway: GatewayController
    @State private var confirmingRetranscribeAll = false
    @State private var asksToFreeStorage = false

    private var onlineTranscriptionSettings: some View {
        Group {
            TextField("Model", text: $settings.onlineModel)
            SecureField("ElevenLabs API key (Keychain)", text: $settings.onlineKeyDraft)
            Button("Save API Key in Keychain") { settings.saveOnlineKey() }
            Toggle(isOn: Binding(
                get: { settings.onlineAudioAcknowledged },
                set: { settings.onlineAudioAcknowledgedHost = $0 ? settings.onlineHost : "" }
            )) {
                Text("I understand that the audio of my recordings is uploaded to \(settings.onlineHost) for transcription and speaker detection.")
            }
            Text(settings.transcriptionChoice == nil
                 ? "Online transcription is off until the key is saved and the box above is ticked. Nothing is uploaded before that."
                 : "Online transcription is on. Private recordings wait for local transcription. Other recordings are uploaded when you transcribe them, and automatically after a sync. ElevenLabs lists $0.20 per hour of audio.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var spokenLanguagePicker: some View {
        DisclosureGroup {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(SpokenLanguages.choices, id: \.self) { code in
                    Toggle(SpokenLanguages.name(code), isOn: Binding(
                        get: { settings.spokenLanguages.contains(code) },
                        set: { settings.spokenLanguages = SpokenLanguages.setting(code, $0, in: settings.spokenLanguages) }
                    ))
                    .toggleStyle(.checkbox)
                }
            }
            .padding(.top, 6)
            Text("Tick every language you speak. When a part could be more than one language, it is compared in each of these. With one language, an unclear part is written in that language. Every extra language takes more time. Speech that is clearly in another language is still written in that language.")
                .font(.caption).foregroundStyle(.secondary)
        } label: {
            LabeledContent("Languages you speak", value: settings.spokenLanguages.isEmpty ? "Not chosen" : SpokenLanguages.list(settings.spokenLanguages))
        }
    }

    @ViewBuilder
    private func providerFields(_ kind: SummaryProviderKind) -> some View {
        switch kind {
        case .appleIntelligence:
            Text(AppleIntelligenceBackend.availability ?? "Runs on this Mac. Nothing is sent anywhere and nothing is downloaded.")
                .font(.caption).foregroundStyle(.secondary)
            Text("A small model: long recordings are summarized in many parts, and results are rougher than a large model. For better quality, run a bigger one with Ollama through the OpenAI-compatible endpoint.")
                .font(.caption).foregroundStyle(.secondary)
        case .httpEndpoint:
            TextField("OpenAI-compatible endpoint", text: $settings.providerDraft.endpoint)
            TextField("Model", text: $settings.providerDraft.model)
            SecureField("API key (Keychain)", text: $settings.providerDraft.key)
            HStack {
                Button("Apply Provider") { settings.applyProvider() }
                Button("Cancel Changes") { settings.cancelProviderChanges() }
            }
            Text(settings.llmConfiguration.map { "Active endpoint: \($0.endpoint.host ?? "") · \($0.model). Changes take effect when applied." }
                 ?? "Provider inactive. Re-enter any existing API key and apply these settings to confirm the destination.")
                .font(.caption).foregroundStyle(.secondary)
        case .claudeCLI:
            FilePathField(label: "claude executable", text: $settings.claudeExecutablePath,
                          kind: .executable, detected: settings.detectedExecutable(.claude))
        case .codexCLI:
            FilePathField(label: "codex executable", text: $settings.codexExecutablePath,
                          kind: .executable, detected: settings.detectedExecutable(.codex))
        }
    }

    var body: some View {
        Form {
            Section("Transcription") {
                Picker("Transcribe", selection: $settings.transcriptionMode) {
                    ForEach(TranscriptionMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                if settings.transcriptionMode == .online { onlineTranscriptionSettings }
            }
            Section("Local transcription") {
                Picker("Spoken language", selection: $settings.transcriptionLanguage) {
                    ForEach(TranscriptionLanguage.allCases) { language in Text(language.label).tag(language) }
                }
                Text("Transcripts are written in the language spoken. Auto-detect finds the language of every part, also when a recording has several; pick a language if it ever guesses wrong. For an English version of a recording, use Actions > Translate to English.")
                    .font(.caption).foregroundStyle(.secondary)
                if settings.transcriptionLanguage == .auto { spokenLanguagePicker }
                WhisperModelPicker()
                VStack(alignment: .leading, spacing: 6) {
                    Button("Re-transcribe All Recordings…") { confirmingRetranscribeAll = true }
                        .disabled(settings.transcriptionChoice == nil || library.transcribingID != nil)
                    if let total = library.transcriptionQueueTotal {
                        ProgressView(value: Double(library.transcriptionQueueCompleted), total: Double(total)) {
                            Text("Transcribing \(min(library.transcriptionQueueCompleted + 1, total)) of \(total)")
                        }
                    }
                    Text("Use after changing the model or language. Replaces existing transcripts and summaries.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("Advanced") {
                    VStack(alignment: .leading, spacing: 12) {
                        FilePathField(label: "whisper.cpp executable", text: $settings.whisperExecutablePath,
                                      kind: .executable, detected: settings.detectedExecutable(.whisper))
                        FilePathField(label: "Model file", text: $settings.whisperModelPath, kind: .file, detected: nil)
                    }
                    .padding(.top, 6)
                }
            }
            PhoneLinkSection()
            ConnectedAppsSection()
            MCPSettingsSection(root: library.libraryFolder)
            Section("Pendant") {
                Picker("Start a new recording after", selection: $settings.encounterGapMinutes) {
                    Text("30 seconds of silence").tag(0.5)
                    Text("1 minute").tag(1.0)
                    Text("2 minutes (default)").tag(2.0)
                    Text("5 minutes").tag(5.0)
                    Text("10 minutes").tag(10.0)
                }
                Toggle("Sync automatically while connected", isOn: $settings.autoSyncPendant)
                if loginItem.state == .requiresApproval {
                    Button(loginItem.state.title) { loginItem.set(true) }
                } else {
                    Toggle(loginItem.state.title, isOn: Binding(get: { loginItem.state.isOn }, set: { loginItem.set($0) }))
                }
                if let error = loginItem.errorText {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Stepper(value: $settings.staleSyncLimitHours, in: 0...168, step: 1) {
                    Text(settings.staleSyncLimitHours > 0
                         ? "Alert after \(Int(settings.staleSyncLimitHours)) hours without a sync"
                         : "No alert when syncing stops")
                }
                Toggle("Free pendant storage after syncing", isOn: Binding(
                    get: { settings.freePendantStorageAfterSync },
                    set: { if $0 { asksToFreeStorage = true } else { settings.freePendantStorageAfterSync = false } }
                ))
                .alert("Free Pendant storage after syncing?", isPresented: $asksToFreeStorage) {
                    Button("Turn On", role: .destructive) { settings.freePendantStorageAfterSync = true }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The Pendant then deletes recordings after they are saved on this Mac. This cannot be undone.")
                }
                Text("Deletes pages from the pendant once they're safely stored here. Can't be undone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Summary provider") {
                Picker("Provider", selection: $settings.summaryProviderKind) {
                    ForEach(SummaryProviderKind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                providerFields(settings.summaryProviderKind)
                Picker("Write Cleanly and Translate", selection: $settings.rewriteProviderKind) {
                    Text("Same as summary").tag(SummaryProviderKind?.none)
                    ForEach(SummaryProviderKind.allCases) { kind in Text(kind.title).tag(SummaryProviderKind?.some(kind)) }
                }
                if let rewrite = settings.rewriteProviderKind, rewrite != settings.summaryProviderKind {
                    providerFields(rewrite)
                }
                if (settings.rewriteProviderKind ?? settings.summaryProviderKind) == .appleIntelligence {
                    Text("Write Cleanly and Translate rewrite every line, and the small model on this Mac does that badly: it leaves filler in and can change what was said. Use Claude or a larger model for them.")
                        .font(.caption).foregroundStyle(.orange)
                }
                Toggle("Auto-summarize after transcription", isOn: $settings.autoSummarize)
                Toggle("Wait until speakers have names", isOn: $settings.waitForSpeakerNames)
                    .disabled(!settings.autoSummarize)
                Text("While any speaker is still called Speaker 1, Speaker 2…, the summary waits. Name them on the Speakers page or in the Transcript tab, then press Summarize.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Storage") {
                LabeledContent("Library", value: "Application Support/\(AppIdentity.libraryFolderName)")
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([library.libraryFolder]) }
            }
            Section("Mac audio") {
                Toggle("Show Mac audio recording", isOn: $settings.showMacRecording)
            }
            LookSettingsSection()
            Section("About") {
                let info = Bundle.main.infoDictionary
                LabeledContent("Version", value: "\(info?["CFBundleShortVersionString"] as? String ?? "dev") (\(info?["CFBundleVersion"] as? String ?? "0"))")
            }
            if let status = settings.statusMessage {
                Section { Text(status).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Color.lookGround)
        .tint(Color.lookPrimary)
        // Here and not on its section, which does not exist while it is scrolled away.
        .sheet(isPresented: $gateway.showsRequest) { if let request = gateway.request { ConsentSheet(request: request, apps: gateway.apps).id(request.id) } }
        .navigationTitle("Settings")
        .confirmationDialog(
            "Re-transcribe all \(library.recordings.count(where: { $0.mediaRelativePath != nil })) recording(s) with the current model and language setting? This replaces existing transcripts and summaries.\(settings.transcriptionMode == .online ? " Private recordings are skipped. Other audio is uploaded to \(settings.onlineHost)." : "")",
            isPresented: $confirmingRetranscribeAll,
            titleVisibility: .visible
        ) {
            Button("Re-transcribe All", role: .destructive) {
                Task {
                    await library.retranscribeAll(job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend)
                }
            }
        }
    }
}

/// A path setting: a label, the path in a full-width field, a Choose… button that opens a file picker,
/// and Use Detected when the app can find the file by itself. Says plainly when the file is not usable.
private struct FilePathField: View {
    enum Kind { case executable, file }

    let label: String
    @Binding var text: String
    let kind: Kind
    /// Where the app finds this file without being told, if it can.
    let detected: String?

    private var problem: String? {
        let path = text.trimmingCharacters(in: .whitespaces)
        if path.isEmpty { return detected == nil ? "Not set. Choose the file." : "Not set. Use the detected one, or choose the file." }
        if !FileManager.default.fileExists(atPath: path) { return "No file at this path." }
        if kind == .executable, !FileManager.default.isExecutableFile(atPath: path) { return "This file can't be run." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField(label, text: $text)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .truncationMode(.head)
                Button("Choose…") { choose() }
            }
            HStack(spacing: 8) {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                }
                if let detected, detected != text {
                    Button("Use Detected") { text = detected }
                        .buttonStyle(.link).font(.caption)
                        .help(detected)
                }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose \(label)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // Tools usually live in hidden folders such as ~/.local/bin.
        panel.showsHiddenFiles = true
        let current = URL(fileURLWithPath: text)
        panel.directoryURL = FileManager.default.fileExists(atPath: current.path) ? current.deletingLastPathComponent() : nil
        if panel.runModal() == .OK, let url = panel.url { text = url.path }
    }
}

struct FeatureHeader: View {
    let symbol: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 34, weight: .medium)).foregroundStyle(Color.lookPrimary)
                .frame(width: 76, height: 76).background(Color.lookTag, in: Circle())
            Text(title).font(.system(.title, design: .serif).bold()).foregroundStyle(Color.lookInk)
            Text(subtitle).multilineTextAlignment(.center).foregroundStyle(Color.lookSoftInk)
        }
    }
}

private struct DetailLine: View {
    let label: String
    let value: String
    var body: some View {
        HStack { Text(label); Spacer(); Text(value).foregroundStyle(.secondary) }
    }
}

extension TimeInterval {
    var formattedDuration: String {
        let totalSeconds = max(0, Int(self))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
}

/// Lists the downloadable whisper models with their size/quality trade-off.
/// Shared by the first-run prompt and Settings.
struct WhisperModelPicker: View {
    @EnvironmentObject private var settings: AppSettingsController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(WhisperModel.allCases) { model in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(model.title) (\(model.sizeLabel))").fontWeight(.medium)
                        Text(model.summary).font(.caption).foregroundStyle(.secondary)
                        if settings.isSelected(model), settings.isInstalled(model), !settings.isEncoderInstalled(model) {
                            Text("Speed Up downloads a \(model.encoderSizeLabel) encoder that runs the first step on the Neural Engine instead of the GPU, about twice as fast.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if settings.downloadingModel == model {
                        HStack(spacing: 6) {
                            ProgressView(value: settings.downloadProgress).frame(width: 90)
                            Text(settings.downloadProgress.formatted(.percent.precision(.fractionLength(0))))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }
                    } else if settings.isSelected(model) {
                        HStack(spacing: 10) {
                            if settings.isInstalled(model), !settings.isEncoderInstalled(model) {
                                Button("Speed Up (\(model.encoderSizeLabel))") { Task { await settings.downloadEncoder(model) } }
                                    .disabled(settings.downloadingModel != nil)
                                    .help("Download the Neural Engine encoder: transcription gets about twice as fast")
                            }
                            Label("In use", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                        }
                    } else {
                        Button(settings.isInstalled(model) ? "Use" : "Download") {
                            Task { await settings.useModel(model) }
                        }
                        .disabled(settings.downloadingModel != nil)
                    }
                }
            }
        }
    }
}

/// Shown when the Mac and the pendant disagree about their pairing (the pendant was reset or unpaired, so it has
/// forgotten this Mac, which still remembers it). Only System Settings can remove the old pairing.
private struct PairingResetCallout: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("This Mac still has the pendant's old pairing", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
            Text("A blue light means the pendant is ready to pair, but it was reset or unpaired, and it no longer knows this Mac. Remove the old pairing, then connect again:")
                .font(.callout)
            VStack(alignment: .leading, spacing: 4) {
                step(1, "Open Bluetooth settings.")
                step(2, "Find the pendant in the list, press its (i) button and choose Forget This Device.")
                step(3, "Come back here, press Scan Again, then Connect. Accept the pairing prompt.")
            }
            Button("Open Bluetooth Settings") { openBluetoothSettings() }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).").font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary).frame(width: 18, alignment: .trailing)
            Text(text).font(.callout)
        }
    }

    private func openBluetoothSettings() {
        // The pane's address differs between macOS versions; try the current one, then the older one.
        for address in ["x-apple.systempreferences:com.apple.Bluetooth-Settings.extension", "x-apple.systempreferences:com.apple.preference.bluetooth"] {
            if let url = URL(string: address), NSWorkspace.shared.open(url) { return }
        }
    }
}

/// Pendant hardware help, in short sections: pairing, reset, light colors, listening. From Limitless's own help
/// articles (see docs/PENDANT_HARDWARE.md) and community guides; not tested on every firmware. This app only
/// reads the pendant (and frees pages if you turn that on), so it cannot reset or pair it for you.
private struct PendantHelp: View {
    var body: some View {
        DisclosureGroup("Pendant help") {
            VStack(alignment: .leading, spacing: 18) {
                section("Pair this pendant", symbol: "link") {
                    steps([
                        "Unplug it from the charger.",
                        "The light should be blue.",
                        "Turn on Bluetooth above, press Scan Again, then Connect on your pendant. macOS may ask to pair.",
                        "If it does not appear, remove the Pendant in System Settings > Bluetooth, then press Scan Again."
                    ])
                }
                section("Pair with a different device", symbol: "arrow.left.arrow.right") {
                    note("A pendant keeps one pairing. Forget it in the old Limitless app (Forget This Device) and remove it under System Settings > Bluetooth on this Mac, then connect again.")
                }
                section("Reset the pendant", symbol: "arrow.counterclockwise") {
                    note("A reset erases every recording that is still on the Pendant. Sync first. Use it only if nothing else works.", warning: true)
                    steps([
                        "Make sure there is no red light. If there is, hold the button 10 seconds or more until it goes out.",
                        "Press and release the button, then immediately press and hold it.",
                        "Keep holding through the purple light. Release when it goes out.",
                        "A blue light means it is ready to pair."
                    ])
                    note("After a reset, also remove the pendant under System Settings > Bluetooth on this Mac. Otherwise connecting fails with \"Peer removed pairing information\".")
                }
                section("Light colors", symbol: "lightbulb") {
                    VStack(alignment: .leading, spacing: 6) {
                        light(.blue, "Blue", "Ready to pair.")
                        light(.purple, "Purple", "Resetting.")
                        light(.red, "Solid red", "Recovery mode. Hold the button until it goes out.")
                        light(.red, "Blinking red", "3 blinks, then a pause: its clock needs to sync. Other counts reported by users: 4 means too hot or cold, 10 means out of memory; a slow pulse means a microphone failed to start.")
                        light(.orange, "Orange", "Charging.")
                        light(.gray, "White or green", "Recording or charging states. Limitless does not say exactly which.")
                    }
                }
                section("Start or stop listening", symbol: "ear") {
                    note("Long-press the pendant's button to turn listening off or on. The Pendant page above shows whether it is listening. This app cannot start or stop it.")
                }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section<Content: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            content()
        }
    }

    private func steps(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(index + 1).").font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 18, alignment: .trailing)
                    Text(item).font(.caption)
                }
            }
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Label {
            Text(text).font(.caption).foregroundStyle(warning ? .primary : .secondary)
        } icon: {
            if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption) }
        }
        .labelStyle(.titleAndIcon)
    }

    private func light(_ color: Color, _ name: String, _ meaning: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(color).frame(width: 9, height: 9)
                .overlay(Circle().stroke(.secondary.opacity(0.4), lineWidth: 0.5))
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            Text(name).font(.caption.weight(.medium)).frame(width: 92, alignment: .leading)
            Text(meaning).font(.caption).foregroundStyle(.secondary)
        }
    }
}

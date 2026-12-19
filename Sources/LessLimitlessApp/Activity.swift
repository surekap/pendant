import Foundation

/// Something the app is doing that takes a while, so the interface can say so: shown on the recording it
/// concerns, and in the sidebar from any page.
struct Activity: Identifiable, Equatable {
    enum Kind { case transcribing, summarizing, translating, cleaning, cutting, deleting, saving, learningVoices, preparingAudio }

    let id = UUID()
    let kind: Kind
    /// The recording it concerns, if one.
    let recordingID: UUID?
    let started = Date()
    /// 0...1 when the work reports it (transcription does); nil shows a plain spinner.
    var progress: Double?
    /// A step before the main work ("Detecting the language"), shown instead of the usual label.
    var stage: String?

    /// "Transcribing…", with the percentage when known.
    var label: String {
        if let stage { return stage + "…" }
        let base: String
        switch kind {
        case .transcribing: base = "Transcribing"
        case .summarizing: base = "Summarizing"
        case .translating: base = "Translating to English"
        case .cleaning: base = "Writing cleanly"
        case .cutting: base = "Cutting the recording"
        case .deleting: base = "Deleting"
        case .saving: base = "Saving the recording"
        case .learningVoices: base = "Learning voices"
        case .preparingAudio: base = "Preparing the audio"
        }
        guard let progress else { return base + "…" }
        return base + " " + progress.formatted(.percent.precision(.fractionLength(0)))
    }
}

import PendantKit
import SwiftUI

/// A spinner or progress bar, what is happening, and how long it has been going.
struct ActivityLine: View {
    let activity: Activity
    var showsElapsed = true
    /// Label and time on one line with the bar full width beneath, for narrow places such as the sidebar.
    var stacked = false

    var body: some View {
        if stacked {
            VStack(alignment: .leading, spacing: 3) {
                if let progress = activity.progress {
                    Text(activity.label).lineLimit(1)
                    HStack(spacing: 6) {
                        ProgressView(value: progress)
                        elapsed
                    }
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(activity.label).lineLimit(1)
                        Spacer(minLength: 4)
                        elapsed
                    }
                }
            }
            .font(.caption)
        } else {
            inline
        }
    }

    @ViewBuilder
    private var elapsed: some View {
        if showsElapsed {
            TimelineView(.periodic(from: activity.started, by: 1)) { context in
                Text(Self.clock(context.date.timeIntervalSince(activity.started))).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var inline: some View {
        HStack(spacing: 8) {
            if let progress = activity.progress {
                ProgressView(value: progress).frame(width: 80)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(activity.label)
            elapsed
        }
        .font(.caption)
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// What the app is doing, from any page: the recordings it is working on, a sync, a model download,
/// and looking for or connecting to the pendant.
struct SidebarActivity: View {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @EnvironmentObject private var client: PendantClient
    @EnvironmentObject private var sync: PendantSyncCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(library.activities) { activity in
                VStack(alignment: .leading, spacing: 1) {
                    ActivityLine(activity: activity, stacked: true)
                    if activity.kind == .transcribing, let total = library.transcriptionQueueTotal, total > 1 {
                        Text("Recording \(min(library.transcriptionQueueCompleted + 1, total)) of \(total)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let phase = sync.phase {
                simple(phase == .reading ? "Reading the pendant… \(client.syncPagesReceived) pages" : "Importing recordings…")
            }
            if settings.preparingModel { simple("Preparing the speech model…") }
            if let model = settings.downloadingModel {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Downloading \(model.title) \(settings.downloadingEncoder ? "encoder" : "model") \(settings.downloadProgress.formatted(.percent.precision(.fractionLength(0))))").lineLimit(1)
                    ProgressView(value: settings.downloadProgress)
                }.font(.caption)
            }
            if client.state == .scanning { simple("Looking for the pendant…") }
            if client.state == .connecting || client.state == .discoveringServices { simple(client.isWaitingForPendant ? "Waiting for your pendant to come into range…" : "Connecting to the pendant…") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.default, value: library.activities)
    }

    private func simple(_ text: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text) }.font(.caption)
    }
}

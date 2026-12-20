import Domain
import PendantKit
import SwiftUI

/// Asks the summary provider where one conversation ends and the next begins, and lets the user
/// pick which cuts to make. Nothing is sent until the user presses Find.
struct ConversationSuggestionsSheet: View {
    private struct Row: Identifiable {
        let suggestion: ConversationSuggestion
        var isOn = true
        var title: String
        var id: Int { suggestion.id }
    }

    private enum Phase {
        case ready, searching
        case found(disposition: String)
        case failed(String)
    }

    let recording: LibraryRecording
    let backend: any SummaryBackend
    let onApply: ([ConversationCutRequest]) -> Void

    @EnvironmentObject private var settings: AppSettingsController
    @Environment(\.dismiss) private var dismiss
    @State private var phase = Phase.ready
    @State private var rows: [Row] = []

    private var chosen: [Row] { rows.filter(\.isOn) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Find conversations").font(.title2.bold())
            switch phase {
            case .ready:
                Text("Your summary provider reads this transcript and proposes where a new conversation starts. You choose which cuts to make; the audio is only cut from the pendant's stored pages.")
                Label(settings.summaryPrivacyStatus.text, systemImage: settings.summaryPrivacyStatus.symbol)
                    .font(.caption).foregroundStyle(.secondary)
            case .searching:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading the transcript…") }
            case .found(let disposition):
                if rows.isEmpty {
                    Text("No clear change of conversation found. This looks like one conversation.")
                } else {
                    Text("\(rows.count) possible cut(s). Uncheck any you don't want, and rename the new conversations.")
                    Text(disposition).font(.caption).foregroundStyle(.secondary)
                    List($rows) { $row in
                        HStack(alignment: .top, spacing: 10) {
                            Toggle("", isOn: $row.isOn).labelsHidden()
                            VStack(alignment: .leading, spacing: 4) {
                                Text(recording.clockText(atOffset: row.suggestion.time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                TextField("Title", text: $row.title)
                                Text("…\(row.suggestion.lineBefore)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                Text("→ \(row.suggestion.lineAfter)").font(.caption).lineLimit(2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 220)
                }
            case .failed(let message):
                Text(message).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                switch phase {
                case .ready, .failed:
                    Button("Find Conversations") { Task { await find() } }.keyboardShortcut(.defaultAction)
                case .searching:
                    EmptyView()
                case .found:
                    if !rows.isEmpty {
                        Button("Cut at \(chosen.count) Point(s)") {
                            onApply(chosen.map {
                                ConversationCutRequest(time: $0.suggestion.time, title: $0.title.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.title)
                            })
                            dismiss()
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(chosen.isEmpty)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    private func find() async {
        phase = .searching
        do {
            let result = try await ConversationSplitter(backend: backend).suggest(segments: recording.transcriptSegments, languages: recording.languages(of: recording.transcriptSegments))
            rows = result.suggestions.map { Row(suggestion: $0, title: $0.title ?? "") }
            phase = .found(disposition: result.disposition)
        } catch {
            phase = .failed("Could not get suggestions from the summary provider.")
        }
    }
}

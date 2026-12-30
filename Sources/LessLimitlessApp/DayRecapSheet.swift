import Domain
import PendantKit
import SwiftUI

/// The day's recap: shows the saved one, and writes a new one on request.
struct DayRecapSheet: View {
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var settings: AppSettingsController
    @Environment(\.dismiss) private var dismiss
    let day: Date
    @State private var recap: DayRecap?
    @State private var recordings: [LibraryRecording] = []
    @State private var isWriting = false
    @State private var failed = false

    private var summarized: Int { recordings.count { $0.latestSummary != nil } }

    /// What is worth knowing before writing, or about the recap on screen.
    private var status: String {
        if summarized == 0 { return "There are no shareable summaries for this day." }
        var parts = ["Written from the summaries of \(summarized) of \(recordings.count) conversation(s)."]
        if let recap, summarized > recap.sources.count { parts.append("There are newer summaries than this recap.") }
        let destination = settings.summaryPrivacyStatus.text
        parts.append(destination == "Local only" ? "The text stays on this Mac." : "The summary text is sent to your summary provider (\(destination)).")
        return parts.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recap for \(day.formatted(date: .complete, time: .omitted))").font(.headline)
            ScrollView {
                if let recap {
                    Text(recap.text).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("No recap yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if failed { Text("Writing the recap failed.").foregroundStyle(.red) }
            Text(status).font(.caption).foregroundStyle(.secondary)
            HStack {
                if let recap {
                    Button("Copy") {
                        guard library.dayRecap(for: day) == recap else { self.recap = nil; return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(recap.text, forType: .string)
                    }
                }
                Spacer()
                if isWriting { ProgressView().controlSize(.small) }
                Button(recap == nil ? "Write Recap" : "Write Again") { write() }
                    .disabled(summarized == 0 || settings.summaryBackend == nil || isWriting)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 520, height: 460)
        .task(id: library.recordings) {
            recordings = await library.recordings(on: day)
            recap = library.dayRecap(for: day)
        }
    }

    private func write() {
        guard let backend = settings.summaryBackend else { return }
        isWriting = true
        failed = false
        Task {
            do { recap = try await library.writeDayRecap(for: day, backend: backend) }
            catch { failed = true }
            isWriting = false
        }
    }
}

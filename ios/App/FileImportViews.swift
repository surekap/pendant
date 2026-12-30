import ChinwaggleUI
import Domain
import PendantKit
import SwiftUI

extension View {
    /// The import screen. The files that wait are in the list of recordings, and a tap there opens this screen.
    func fileImports(_ files: FileImports, _ link: SoundLink) -> some View { modifier(FileImportScreen(files: files, link: link)) }
}

private struct FileImportScreen: ViewModifier {
    @ObservedObject var files: FileImports
    let link: SoundLink

    func body(content: Content) -> some View {
        content.sheet(isPresented: $files.isShown) { FileImportSheet(files: files, list: files.list, link: link) }
    }
}

private struct FileImportSheet: View {
    @ObservedObject var files: FileImports
    @ObservedObject var list: ImportDrafts
    @ObservedObject var link: SoundLink
    @Environment(\.dismiss) private var dismiss

    private var isOpen: Bool { list.isReading || !list.all.isEmpty }

    var body: some View {
        NavigationStack {
            LookForm {
                ForEach(list.all) { draft in FileImportRow(draft: list.binding(draft)) { list.remove(draft) } }
                if list.isReading { HStack { ProgressView(); Text("Reading…").foregroundStyle(.secondary) } }
                if !files.waiting.isEmpty {
                    Section {
                        ForEach(files.waiting) { item in
                            WaitingRow(files: files, item: item, text: item.text(hasLink: files.link() != nil, macTakesSound: link.macTakesSound)) {
                                dismiss() // a problem shows on the screen below
                                files.importAgain(item.id)
                            }
                        }
                    } header: { Text("On this iPhone") } footer: {
                        Text("A file goes to the Mac after the recordings of the Pendant. The text comes from there. Then the copy here goes away.")
                    }
                }
                if !isOpen, files.waiting.isEmpty { Text("No file waits.").foregroundStyle(.secondary) }
            }
            .disabled(list.isImporting)
            .navigationTitle("Import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isOpen ? "Cancel" : "Done") {
                        list.cancel()
                        dismiss()
                    }.disabled(list.isImporting)
                }
                if !list.all.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        if list.isImporting { ProgressView() } else { Button("Import") { Task { await files.importAll() } }.disabled(list.ready == 0 || list.isReading) }
                    }
                }
            }
        }
        .interactiveDismissDisabled(isOpen)
    }
}

private struct FileImportRow: View {
    @Binding var draft: ImportDraft
    let remove: () -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(draft.url.lastPathComponent).font(.headline).foregroundStyle(Color.lookInk)
                if let seconds = draft.file?.seconds { Text(Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond))).foregroundStyle(.secondary).monospacedDigit() }
            }
            if let problem = draft.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                Button("Remove", role: .destructive, action: remove)
            } else if draft.before != .new {
                switch draft.before {
                case .here: Label("You imported this file already.", systemImage: "checkmark.circle")
                case .textOnly: Text("On the Mac, you deleted the audio of this recording and kept its text.")
                default: Text("You deleted this recording on the Mac. To import it again, drop the file on the Mac.")
                }
                Button("Remove from this list", action: remove)
            } else {
                if let failure = draft.failure { Label(failure, systemImage: "exclamationmark.triangle") }
                if let start = draft.start {
                    DatePicker("Recorded", selection: Binding(get: { start }, set: { draft.start = $0 }), in: ...Date.now)
                } else {
                    Text("The file does not say when it was recorded.")
                    if let date = draft.file?.suggestedStart {
                        Button { draft.start = date } label: { LabeledContent("Use the file's date", value: date.formatted(date: .abbreviated, time: .shortened)) }
                    }
                    Button("Set another time") { draft.start = draft.file?.suggestedStart ?? .now }
                }
                Toggle("From a Plaud recorder", isOn: $draft.isPlaud)
            }
        }
    }
}

private struct WaitingRow: View {
    let files: FileImports
    let item: FileImports.Waiting
    let text: String
    let importAgain: () -> Void
    @State private var asks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.plan.name)
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        if item.progress?.place == RecordingState.Place.notInLibrary { Button("Put it in the library of the Mac again", action: importAgain) }
        Button("Remove from this iPhone", role: .destructive) { asks = true }
            .confirmationDialog("Remove this file from the iPhone? What the Mac has stays there.", isPresented: $asks, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { Task { await files.removeWaiting(item.id) } }
            }
    }
}

import AppKit
import PendantKit
import SwiftUI
import UniformTypeIdentifiers

/// Sound files that a person drops on the window or chooses. The rules are in `ImportDraft` and `ImportPlan`.
@MainActor
final class FileImportController {
    let list = ImportDrafts()
    private let library: LibraryController
    private let inbox: InboxController

    init(library: LibraryController, inbox: InboxController) {
        (self.library, self.inbox) = (library, inbox)
        list.before = { try await library.before($0) }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.title = "Import Audio"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .mpeg4Movie, .quickTimeMovie]
        if panel.runModal() == .OK { list.open(panel.urls) }
    }

    func importAll() {
        Task {
            await list.importAll { [library] draft, plan in try await library.takeFile(draft.url, plan: plan, again: draft.again) }
            await inbox.run()
        }
    }
}

/// Takes files that are dropped anywhere on the window, and asks what a file does not say.
struct FileImportScreen: ViewModifier {
    let files: FileImportController
    @ObservedObject private var list: ImportDrafts
    @State private var isTarget = false

    init(files: FileImportController) { (self.files, list) = (files, files.list) }

    func body(content: Content) -> some View {
        content
            .dropDestination(for: URL.self) { urls, _ in
                let found = urls.filter(\.isFileURL)
                list.open(found)
                return !found.isEmpty
            } isTargeted: { isTarget = $0 }
            .overlay {
                if isTarget {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3)
                        .overlay { Label("Drop to import", systemImage: "square.and.arrow.down").font(.title2).padding().background(.regularMaterial, in: .rect(cornerRadius: 12)) }
                        .padding(8).allowsHitTesting(false)
                }
            }
            .sheet(isPresented: Binding(get: { list.isReading || !list.all.isEmpty }, set: { if !$0 { list.cancel() } })) { FileImportSheet(files: files, list: list) }
    }
}

private struct FileImportSheet: View {
    let files: FileImportController
    @ObservedObject var list: ImportDrafts

    private var ready: Int { list.ready }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Import Audio").font(.headline).padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(list.all) { draft in
                        FileImportRow(draft: list.binding(draft)) { list.remove(draft) }
                        Divider()
                    }
                    if list.isReading { ProgressView("Reading…").controlSize(.small) }
                }
                .padding()
            }
            .disabled(list.isImporting)
            Divider()
            HStack {
                if list.isImporting { ProgressView().controlSize(.small); Text("Importing…").foregroundStyle(.secondary) }
                else if list.all.contains(where: \.waitsForThePerson) { Text("Set the missing start times.").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { list.cancel() }.keyboardShortcut(.cancelAction).disabled(list.isImporting)
                Button(ready > 1 ? "Import \(ready) Files" : "Import") { files.importAll() }
                    .keyboardShortcut(.defaultAction).disabled(ready == 0 || list.isImporting || list.isReading)
            }
            .padding()
        }
        .frame(width: 520, height: 400)
        .interactiveDismissDisabled(list.isImporting)
    }
}

private struct FileImportRow: View {
    @Binding var draft: ImportDraft
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(draft.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if let seconds = draft.file?.seconds { Text(Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond))).foregroundStyle(.secondary).monospacedDigit() }
                Spacer()
                Button("Remove", systemImage: "xmark.circle.fill", action: remove).labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
            if let problem = draft.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                if let failure = draft.failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                switch draft.before {
                case .here: Label("Already in your library", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                case .textOnly: Label("You deleted the audio of this recording and kept its text. To import it again, delete the recording first.", systemImage: "text.badge.minus").foregroundStyle(.secondary)
                case .deleted:
                    Toggle("You deleted this recording. Import it again", isOn: $draft.again)
                    if draft.again { details }
                case .new: details
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var details: some View {
        if let start = draft.start {
            DatePicker("Recorded", selection: Binding(get: { start }, set: { draft.start = $0 }), in: ...Date.now)
                .fixedSize()
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("The file does not say when it was recorded.")
                HStack {
                    if let date = draft.file?.suggestedStart {
                        Button("Use the File's Date") { draft.start = date }
                        Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    }
                    Button("Set Another Time") { draft.start = draft.file?.suggestedStart ?? .now }
                }
            }
        }
        Toggle("From a Plaud recorder", isOn: $draft.isPlaud)
    }
}

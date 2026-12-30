import AppKit
import Domain
import PendantKit
import SwiftUI

/// Settings: which apps on this Mac can read the library.
struct ConnectedAppsSection: View {
    @EnvironmentObject private var gateway: GatewayController
    @State private var addsByHand = false
    @State private var removes: GatewayClient?

    var body: some View {
        Section("Connected Apps") {
            Toggle("Let other apps on this Mac ask for access", isOn: Binding(get: { gateway.isOn }, set: { gateway.turn(on: $0) }))
            Text("You decide for each app. An app that you allow gets all your recordings, except those marked Private.")
                .font(.caption).foregroundStyle(.secondary)
            if gateway.isOn { LabeledContent("Address", value: state) }
            if let request = gateway.request {
                LabeledContent("“\(request.name)” waits for your answer") { Button("Review…") { gateway.showsRequest = true } }
            }
            if gateway.isDamaged {
                Text("The list of apps cannot be read, so no app has access. When you start again, all apps must ask again.").font(.caption).foregroundStyle(.red)
                Button("Start Again") { gateway.startAgain() }
            } else {
                ForEach(gateway.apps) { app in row(app) }
                Button("Add an App by Hand…") { addsByHand = true }
            }
            if let problem = gateway.problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .confirmationDialog("Remove “\(removes?.name ?? "")”?", isPresented: Binding(get: { removes != nil }, set: { if !$0 { removes = nil } }), presenting: removes) { app in
            Button("Remove App", role: .destructive) { gateway.remove(app) }
        } message: { _ in
            Text("Its access ends at once. It keeps what it already has.")
        }
        .sheet(isPresented: $addsByHand) { ConsentSheet(request: nil) }
    }

    private var state: String {
        switch gateway.state {
        case .listening(let host, let port): "http://\(host):\(port)"
        case .failed(let reason): "\(reason). Trying again."
        case .waitingForAddress, .stopped: "Starting"
        }
    }

    private func row(_ app: GatewayClient) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(app.name)
                Spacer()
                Menu("Reads \(app.scopes.count) of \(GatewayScope.allCases.count)") {
                    Section("Select one to take it away") {
                        ForEach(GatewayScope.allCases.filter(app.scopes.contains), id: \.self) { scope in
                            Button(scope.title) { gateway.take(scope, from: app) }.disabled(scope == .items)
                        }
                    }
                }.fixedSize()
                Button("Remove…", role: .destructive) { removes = app }
            }
            TimelineView(.everyMinute) { context in
                Text("Last contact: \(app.lastContact.map { MenuTime.text($0, now: context.date) } ?? "Not yet")").font(.caption).foregroundStyle(.secondary)
            }
            Text(GatewayScope.allCases.filter(app.scopes.contains).map(\.title).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private extension GatewayScope {
    var title: String {
        switch self {
        case .items: "Conversations"
        case .transcripts: "Transcripts"
        case .summaries: "Summaries"
        case .notes: "Notes"
        case .media: "Audio"
        case .devices: "Devices"
        }
    }

    var question: String {
        switch self {
        case .items: "Conversations: title, time, tags, device"
        case .transcripts: "Transcripts: what was said, and who said it"
        case .summaries: "Summaries, decisions and tasks"
        case .notes: "Your notes"
        case .media: "Audio, also of lines that you hid"
        case .devices: "Devices: name and last contact"
        }
    }
}

/// The owner decides what an app can read. Without a request: an app that cannot ask.
struct ConsentSheet: View {
    let request: GatewayRequest?
    @EnvironmentObject private var gateway: GatewayController
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var chosen: Set<GatewayScope>
    @State private var token: String?
    @State private var ended = false

    init(request: GatewayRequest?, apps: [GatewayClient] = []) {
        self.request = request
        _chosen = State(initialValue: request?.preselected(apps) ?? Set(GatewayScope.allCases).subtracting([.notes, .media]))
    }

    private var offered: [GatewayScope] { GatewayScope.allCases.filter { request?.scopes.contains($0) ?? true } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let token {
                shown(token)
            } else {
                question
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    @ViewBuilder
    private var question: some View {
        if let request {
            Text(request.client == nil ? "“\(request.name)” wants to read your conversations" : "“\(request.name)” wants to read more").font(.headline)
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text("Code: \(GatewayController.shown(code: request.code))").font(.title3.monospacedDigit().bold())
                Text("Check that the app shows the same code.").foregroundStyle(.secondary)
            }
        } else {
            Text("Add an app that cannot ask by itself").font(.headline)
            TextField("Name of the app", text: $name)
        }
        VStack(alignment: .leading, spacing: 6) {
            ForEach(offered, id: \.self) { scope in
                Toggle(scope.question, isOn: Binding(get: { chosen.contains(scope) }, set: { if $0 { chosen.insert(scope) } else { chosen.remove(scope) } }))
                    .disabled(scope == .items)
            }
        }
        .toggleStyle(.checkbox)
        Text("It gets all your recordings, old and new, except those marked Private. After that, this app can send the text anywhere, also to an online AI service. Chinwaggle cannot see or stop that. If you remove the app later, it keeps what it already has.")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        if ended { Text("This request ended. Ask again in the app.").foregroundStyle(.red) }
        if let problem = gateway.problem, request == nil { Text(problem).foregroundStyle(.red) }
        HStack {
            Spacer()
            if let request {
                Button("Do Not Allow") { if ended || !gateway.decide(request, allow: nil) { gateway.showsRequest = false } }
                Button("Allow") { ended = !gateway.decide(request, allow: chosen) }.disabled(ended)
            } else {
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Allow") { token = gateway.add(name: name, scopes: chosen) }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func shown(_ token: String) -> some View {
        Text("The token of this app").font(.headline)
        Text(token).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        Text("Copy it to the app now. Chinwaggle does not show it again. Anybody on this Mac who has it can read your recordings.")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Copy Token") { NSPasteboard.general.copyConcealed(token) }
            Button("Done") { dismiss() }
        }
    }
}

extension NSPasteboard {
    /// Programs that keep a history of the clipboard leave this out.
    func copyConcealed(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: PasteboardType("org.nspasteboard.ConcealedType"))
        clearContents()
        writeObjects([item])
    }
}

/// On the page of a recording: the Private switch, and which apps have a copy.
struct SharingCard: View {
    let recording: LibraryRecording
    @EnvironmentObject private var library: LibraryController
    @EnvironmentObject private var gateway: GatewayController
    @State private var readers: [GatewayReader] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sharing").font(.headline)
            Toggle("Private", isOn: Binding(get: { recording.isPrivate }, set: { on in Task { await library.setPrivate(on, of: recording.id) } }))
                .toggleStyle(.switch)
            Text("Private recordings stay available on your devices. They are excluded from online transcription, external providers, sharing, exports and day recaps. Previously shared copies may remain.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(readers.enumerated()), id: \.offset) { _, reader in
                Text(line(reader)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
        .task(id: recording.isPrivate) {
            // An app can come back at any time while the page is open.
            while !Task.isCancelled {
                readers = await gateway.readers(of: recording.id)
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func line(_ reader: GatewayReader) -> String {
        let read = "\(reader.name) read this on \(reader.at.formatted(.dateTime.day().month(.abbreviated).hour().minute()))."
        guard recording.isPrivate else { return read }
        switch reader.request {
        case .got: return read + " It got the request to remove its copy."
        case .notYet: return read + " It did not get the request yet."
        case .cannot: return read + " This app cannot get the request. Remove the text there yourself."
        }
    }
}

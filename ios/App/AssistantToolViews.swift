import ChinwaggleUI
import PendantKit
import SwiftUI
import UniformTypeIdentifiers

/// The yes for one action, with exactly what goes to the server. Only a tap counts. Give it the ID of the approval: nothing
/// of the card before may count for this one.
struct ApprovalCard: View {
    let approval: Assistant.Approval
    /// The card comes where another button was. A tap that was meant for that one must not say yes.
    @State private var isReady = false
    /// The end of the arguments was on the screen.
    @State private var isRead = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            Text("Do this?").font(.lookTitle(.section)).fixedSize(horizontal: false, vertical: true)
            // All of it scrolls, also the tool and the server: with large text, a fixed line would be cut off.
            ScrollView {
                VStack(alignment: .leading, spacing: Space.s2) {
                    Text(verbatim: approval.title).font(.headline)
                    Text(verbatim: approval.server)
                    if approval.lines.isEmpty { Text("It gets no other facts.").foregroundStyle(Color.lookSoftInk) }
                    ForEach(Array(approval.lines.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading) {
                            if !line.name.isEmpty { Text(line.name).font(.footnote).foregroundStyle(Color.lookSoftInk) }
                            Text(verbatim: line.value)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // No hyphen of the system: in an address, it would look like a part of it.
                .typesettingLanguage(.init(identifier: "zxx"))
            }
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height > 0 && $0.contentOffset.y + $0.containerSize.height >= $0.contentSize.height - 8 } action: { if $1 { isRead = true } }
            .frame(maxHeight: size.isAccessibilitySize ? 220 : 360)
            .fixedSize(horizontal: false, vertical: true)
            Text(isRead ? "The AI wrote this. Read it before you say yes." : size.isAccessibilitySize ? "Scroll to the end first." : "There is more. Scroll to the end, and read it before you say yes.")
                .font(.footnote).foregroundStyle(Color.lookSoftInk).fixedSize(horizontal: false, vertical: true)
            if size.isAccessibilitySize { VStack(spacing: Space.s2) { buttons } } else { HStack(spacing: Space.s3) { buttons } }
        }
        .padding()
        .background(Color.lookSurface)
        .task {
            try? await Task.sleep(for: .seconds(1))
            isReady = !Task.isCancelled
        }
    }

    @ViewBuilder private var buttons: some View {
        Button { approval.answer(false) } label: { Text("Don't").frame(maxWidth: size.isAccessibilitySize ? .infinity : nil) }.buttonStyle(.bordered).controlSize(.large)
        Button("Do it") { approval.answer(true) }.buttonStyle(.lookMain).disabled(!isReady || !isRead)
    }
}

/// All servers and skills.
struct AssistantToolsView: View {
    @ObservedObject var tools: AssistantTools
    let company: String
    @State private var isAdding = false
    @State private var isImporting = false
    @State private var problem: String?
    @State private var fromMac: String?
    @State private var isAsking = false

    var body: some View {
        LookForm {
            if let text = tools.fileProblem { Section { Problem(text: text) } }
            Section {
                ForEach(tools.servers) { server in
                    NavigationLink(value: AssistantPage.Place.server(server.id)) {
                        LabeledContent(server.name, value: !server.isOn ? "Off" : tools.needSignIn.contains(server.id) ? "Sign in" : "\(server.tools.count { $0.use != .off }) tools")
                    }
                }
                Button("Add a server") { isAdding = true }
            } header: { Text("Servers with tools") } footer: { Text("A remote MCP server gives the AI more tools, such as your calendar. You must say yes to each call of a tool, until you say that the tool only looks.") }
            Section {
                ForEach(tools.skills) { skill in
                    Toggle(isOn: .init(get: { skill.isOn }, set: { tools.turnSkill(skill.id, on: $0) })) {
                        VStack(alignment: .leading) {
                            Text(skill.name)
                            Text(skill.needsProgram ? "Some steps need a program and work only on the Mac." : skill.description).font(.footnote).foregroundStyle(Color.lookSoftInk).lineLimit(2)
                        }
                    }
                    .swipeActions { Button("Delete", role: .destructive) { tools.removeSkill(skill.id) } }
                }
                Button("Add a skill from a file") { isImporting = true }
                if let problem { Problem(text: problem) }
            } header: { Text("Skills") } footer: { Text("A skill is a text that says how to do a task, such as a SKILL.md file. The AI follows it, so add only texts that you trust. Skills that are on go to \(company).") }
            if tools.askMac != nil {
                Section {
                    Button("Get from the Mac") {
                        isAsking = true
                        Task {
                            fromMac = await tools.getFromMac()
                            isAsking = false
                        }
                    }
                    .disabled(isAsking)
                    if isAsking { ProgressView() } else if let fromMac { Text(fromMac) }
                } footer: { Text("Choose them on the Mac first: Settings, iPhone. Sign in at each server here.") }
            }
        }
        .navigationTitle("Tools and skills")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isAdding) { AddServerPage(tools: tools, company: company) }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.plainText, UTType(filenameExtension: "md") ?? .text]) { result in
            guard case .success(let file) = result else { return }
            let isOpen = file.startAccessingSecurityScopedResource()
            defer { if isOpen { file.stopAccessingSecurityScopedResource() } }
            let isKnown = ["skill"].contains(file.deletingPathExtension().lastPathComponent.lowercased())
            let name = isKnown ? file.deletingLastPathComponent().lastPathComponent : file.deletingPathExtension().lastPathComponent
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            problem = if size <= 1_000_000, let text = try? String(contentsOf: file, encoding: .utf8), tools.addSkill(text, name: name) { nil } else { "This file has no text that can be a skill, or it is too long." }
        }
    }
}

private struct AddServerPage: View {
    @ObservedObject var tools: AssistantTools
    let company: String
    @State private var name = ""
    @State private var address = ""
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LookForm {
                Section {
                    TextField("Name", text: $name)
                    TextField("https://", text: $address).keyboardType(.URL).textContentType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                    if let problem { Problem(text: problem) }
                } footer: {
                    Text("Add only a server that you trust. It gets what the AI writes into its tools. These can be words from your questions, and from your recordings if the AI may look in them. The results of the tools go to \(company).")
                }
            }
            .navigationTitle("Add a server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        do {
                            let id = try tools.add(name: name, address: address)
                            Task { await tools.look(at: id) }
                            dismiss()
                        } catch { problem = (error as? AssistantTools.Wrong)?.text }
                    }
                    .disabled(name.isEmpty || address.isEmpty)
                }
            }
        }
    }
}

struct ToolServerView: View {
    @ObservedObject var tools: AssistantTools
    let id: UUID
    /// The AI may look in the recordings, so their words can be in what it writes into a tool.
    let looksInRecordings: Bool
    @State private var token = ""
    @State private var isWrong = false
    @State private var asksRemove = false
    @Environment(\.dismiss) private var dismiss

    private var server: ToolServer? { tools.servers.first { $0.id == id } }

    var body: some View {
        LookForm {
            if let server {
                Section {
                    Toggle("Use this server", isOn: .init(get: { server.isOn }, set: { tools.turn(id, on: $0) }))
                    LabeledContent("Address", value: server.address.absoluteString)
                    if tools.working.contains(id) { ProgressView() }
                    if let problem = tools.problems[id] { Problem(text: problem) }
                }
                account
                if !server.tools.isEmpty { list(server) }
                Section {
                    Button("Look for new tools") { Task { await tools.look(at: id) } }.disabled(tools.working.contains(id))
                    Button("Remove this server", role: .destructive) { asksRemove = true }
                        .confirmationDialog("Remove this server?", isPresented: $asksRemove, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) { if (try? tools.remove(id)) != nil { dismiss() } }
                        } message: { Text("Its token goes from this iPhone. To end the sign-in completely, disconnect Chinwaggle in the settings of the service too.") }
                }
            }
        }
        .navigationTitle(server?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { tools.closed(id) }
        .sheet(item: .init(get: { tools.page?.server == id ? tools.page : nil }, set: { if $0 == nil { tools.page = nil } }), onDismiss: { tools.closed(id) }) { SignInPage(url: $0.url).ignoresSafeArea() }
    }

    @ViewBuilder private var account: some View {
        let hasToken = tools.hasToken(id), mustSignIn = tools.needSignIn.contains(id)
        if mustSignIn || hasToken {
            Section {
                if hasToken, !mustSignIn { LabeledContent("Account", value: "Signed in") }
                Button(hasToken ? "Sign in again" : "Sign in") { tools.signIn(id) }.disabled(tools.working.contains(id))
                if mustSignIn {
                    SecureField("Or a token of the server", text: $token).autocorrectionDisabled().textInputAutocapitalization(.never)
                    if !token.isEmpty {
                        Button("Save the token") {
                            isWrong = !tools.setToken(token, for: id)
                            if !isWrong {
                                token = ""
                                Task { await tools.look(at: id) }
                            }
                        }
                    }
                    if isWrong { Problem(text: "That is not a token.") }
                }
            } header: { Text("Account") } footer: { Text("The sign-in is only for this server. It is in the Keychain of this iPhone, and the AI never sees it.") }
        }
    }

    @ViewBuilder private func list(_ server: ToolServer) -> some View {
        let believed = server.tools.count { $0.tool.saysItLooks && $0.use == .asks }
        Section {
            ForEach(server.tools) { one in
                VStack(alignment: .leading) {
                    Picker(one.title, selection: .init(get: { one.use }, set: { tools.choose($0, for: one.id, of: id) })) {
                        Text("Ask me").tag(ToolServer.Tool.Use.asks)
                        Text("Only looks").tag(ToolServer.Tool.Use.looks)
                        Text("Off").tag(ToolServer.Tool.Use.off)
                    }
                    ToolText(text: AssistantApproval.name(one.tool.description), isChanged: one.chosen == .looks && one.use == .asks)
                }
            }
            if believed > 0 { Button(believed == 1 ? "Let 1 tool look without asking" : "Let \(believed) tools look without asking") { tools.believe(id) } }
        } header: { Text("Tools") } footer: { Text("“Only looks” means that the AI can use the tool without your yes. What the AI writes into it goes to the server. These can be words from your \(looksInRecordings ? "recordings" : "questions"). \(believed > 0 ? "The server says that \(believed) of these tools \(believed == 1 ? "changes" : "change") nothing. It can be wrong. " : "")When a tool changes, you are asked again. The AI gets \(AssistantTools.mostOfOne) tools of one server at most, and \(AssistantTools.most) in all.") }
    }
}

/// What the server says about a tool. The AI gets all of it, so the person can see all of it.
private struct ToolText: View {
    let text: String
    let isChanged: Bool
    @State private var isOpen = false

    var body: some View {
        if isChanged { Text("This tool changed. Read it, and choose again.").font(.footnote.weight(.semibold)) }
        Text(verbatim: text).font(.footnote).foregroundStyle(Color.lookSoftInk).lineLimit(isOpen || isChanged ? nil : 3)
        if text.count > 120, !isChanged { Button(isOpen ? "Show less" : "Show all") { isOpen.toggle() }.font(.footnote).buttonStyle(.borderless) }
    }
}

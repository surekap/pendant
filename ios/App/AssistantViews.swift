import ChinwaggleUI
import PendantKit
import SwiftUI

/// Opens the assistant, on the main screen.
struct AskButton: View {
    let open: () -> Void
    var body: some View {
        Button("Ask", systemImage: "bubble.left.and.text.bubble.right", action: open)
            .labelStyle(.iconOnly)
            .accessibilityHint("Asks ChatGPT or Claude")
    }
}

/// Questions and answers.
struct AssistantPage: View {
    @ObservedObject var model: AppModel
    @ObservedObject var assistant: Assistant
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Place] = []
    @ObservedObject private var start = AssistantStart.shared

    enum Place: Hashable { case settings, earlier, session(UUID), tools, server(UUID), voices }

    var body: some View {
        NavigationStack(path: $path) {
            talk
                .navigationTitle("Ask")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button("Settings", systemImage: "gearshape") { path = [.settings] }
                        if !assistant.sessions.isEmpty { Button("Earlier questions", systemImage: "clock") { path = [.earlier] } }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        if assistant.session != nil { Button("New questions", systemImage: "square.and.pencil") { assistant.newSession() }.disabled(assistant.isBusy) }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
                .navigationDestination(for: Place.self) { place in
                    switch place {
                    case .settings: AssistantSettingsView(assistant: assistant, chatGPT: model.chatGPT)
                    case .voices: AssistantVoicesView(assistant: assistant)
                    case .earlier: EarlierQuestions(assistant: assistant)
                    case .session(let id): EarlierQuestion(assistant: assistant, id: id)
                    case .tools: if let tools = assistant.extras { AssistantToolsView(tools: tools, company: assistant.settings.provider?.company ?? "the AI service") }
                    case .server(let id): if let tools = assistant.extras { ToolServerView(tools: tools, id: id, looksInRecordings: assistant.attached != nil || assistant.settings.provider.map(assistant.settings.looks) ?? false) }
                    }
                }
        }
        .onDisappear { assistant.leave() }
        .liveBar(model.live)
        .glassesBar(model.glasses)
        .onChange(of: start.wanted, initial: true) {
            guard let time = start.take() else { return }
            path = []
            assistant.askFromOutside(at: time)
        }
        #if targetEnvironment(simulator)
        .task {
            switch MadeUpAssistant.what {
            case "settings", "consent", "look", "reach": path = [.settings]
            case "earlier": path = [.earlier]
            case "voices": path = [.settings, .voices]
            case "tools":
                while assistant.extras?.servers.first?.tools.isEmpty != false { try? await Task.sleep(for: .milliseconds(100)) }
                path = [.settings, .tools, .server(assistant.extras!.servers[0].id)]
            case "skills": path = [.settings, .tools]
            default: break
            }
        }
        #endif
    }

    private var talk: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.s6) {
                if let session = assistant.session {
                    ForEach(session.turns) { turn in
                        TurnView(turn: turn, company: session.provider.company, isLast: turn.id == session.turns.last?.id, assistant: assistant)
                    }
                } else if !assistant.isListening { intro }
                if assistant.isListening {
                    Text(assistant.heard.isEmpty ? (assistant.state == .starting ? "Starting the microphone" : "Speak now") : assistant.heard)
                        .font(.title3).foregroundStyle(assistant.heard.isEmpty ? Color.lookSoftInk : Color.lookInk)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .background(Color.lookGround)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let asked = assistant.asked { ApprovalCard(approval: asked).id(asked.id) } else if let one = assistant.attached, let provider = assistant.settings.provider, one.agreed != provider, assistant.connected.contains(provider), assistant.settings.hasAgreed(to: provider), !assistant.isBusy {
                AttachCard(one: one, provider: provider, assistant: assistant)
            } else { AskBar(assistant: assistant) { path = [.settings] } }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            Text("Ask a question").font(.lookTitle(.section))
            Text("Speak or type. The answer comes from ChatGPT or Claude, with your own account. The sound of your question stays on this iPhone.").foregroundStyle(Color.lookSoftInk)
            if assistant.connected.isEmpty { Button("Connect ChatGPT or Claude") { path = [.settings] }.buttonStyle(.lookMain) }
        }
    }
}

private struct TurnView: View {
    let turn: AssistantSession.Turn
    let company: String
    let isLast: Bool
    @ObservedObject var assistant: Assistant

    /// For a person, not the name for the AI.
    static func line(_ tool: AssistantSession.Tool) -> String {
        let arguments = try? JSONValue(parsing: tool.arguments)
        switch tool.name {
        case AssistantLookups.search:
            let words = arguments?["words"]?.string ?? ""
            return words.isEmpty ? "Looked at the list of recordings" : "Searched the recordings: \(words)"
        case AssistantLookups.read: return "Read a recording"
        case AssistantLookups.live: return "Read the live text"
        default: return "\(tool.name): \(tool.arguments)"
        }
    }

    /// The addresses are at the end.
    static func copy(_ answer: String) -> String {
        let all = AnswerLinks(Diagram.asText(answer))
        return ([all.text] + (all.links.isEmpty ? [] : [""]) + all.links.map(\.url.absoluteString)).joined(separator: "\n")
    }

    private var asksFirst: Bool {
        let session = assistant.sessions.first { $0.turns.contains { $0.id == turn.id } }
        return session?.turns.contains { $0.sources?.isEmpty == false || $0.tools.contains { $0.name != Assistant.webSearch } } ?? true
    }

    /// Several passages of one time are one line.
    static func lines(_ sources: [AssistantSession.Source]) -> [String] {
        sources.reduce(into: []) { all, one in
            let line = "\(one.title.isEmpty ? "No title" : one.title), \(ClockTime.text(one.start))\(one.isDraft ? ", draft" : "")"
            if !all.contains(line) { all.append(line) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            Text(turn.question).font(.headline).accessibilityLabel("Question: \(turn.question)")
            ForEach(Array(turn.tools.enumerated()), id: \.offset) { _, tool in
                Label(Self.line(tool), systemImage: "magnifyingglass").font(.footnote).foregroundStyle(Color.lookSoftInk)
            }
            if !turn.answer.isEmpty { AnswerView(text: turn.answer, isComplete: turn.ended != nil, asksFirst: asksFirst, sharing: assistant.sharing(of: turn)) }
            if turn.ended != nil, let unread = turn.unread { ForEach(unread, id: \.self) { Label($0, systemImage: "exclamationmark.circle").font(.footnote) } }
            if turn.ended != nil, !turn.answer.isEmpty {
                Button("Copy the answer", systemImage: "doc.on.doc") { UIPasteboard.general.string = Self.copy(turn.answer) + (assistant.sharing(of: turn).usedDraft ? "\n(From a draft.)" : "") }
                    .font(.footnote).buttonStyle(.borderless)
            }
            if let sources = turn.sources, !sources.isEmpty {
                VStack(alignment: .leading) {
                    Text("Sent to \(company) from:")
                    ForEach(Self.lines(sources), id: \.self) { Text($0) }
                }
                .font(.footnote).foregroundStyle(Color.lookSoftInk)
            }
            if isLast, turn.ended == nil, assistant.state == .thinking, assistant.asked == nil { Label("Waiting for the answer", systemImage: "ellipsis").foregroundStyle(Color.lookSoftInk) }
            if turn.ended != nil, let actions = turn.actions { ForEach(actions) { Text(Assistant.line($0)).font(.footnote).foregroundStyle(Color.lookSoftInk) } }
            if let problem = turn.problem {
                HStack {
                    Text(Assistant.line(problem)).font(.footnote).foregroundStyle(Color.lookSoftInk)
                    if isLast, problem != AssistantEnd.refused.rawValue, turn.sent.isEmpty { Button("Ask again") { assistant.askAgain(turn) }.font(.footnote.weight(.semibold)).disabled(assistant.isBusy) }
                }
            }
        }
    }
}

/// Before the text of one recording goes out. It has the place of the field, so nothing can be asked before it.
private struct AttachCard: View {
    let one: Assistant.Attachment
    let provider: AssistantProvider
    let assistant: Assistant

    /// With large text it scrolls, and the buttons are at its end: nobody agrees to words that were cut off.
    var body: some View {
        ViewThatFits(in: .vertical) {
            card
            ScrollView { card }
        }
        .background(Color.lookSurface)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            Text("Ask about this recording?").font(.headline).accessibilityAddTraits(.isHeader)
            Text("“\(one.title)”, \(ClockTime.text(one.start))").bold()
            Text("Its text goes to \(provider.company) when you ask: up to all of it, with the title, the times and the names of the speakers. These are also the words of other people. No other recording goes out in this session. \(provider.keeps)")
            if assistant.isUnknown(one) { Text("This recording is from a time that this iPhone does not know well. If another device recorded the same talk, and you deleted that recording because it was Private, then do not send this one.") }
            ViewThatFits(in: .horizontal) {
                HStack { buttons.lineLimit(1) }
                VStack { buttons }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }

    @ViewBuilder private var buttons: some View {
        Button("Send it with my questions") { assistant.agreeToAttach(one, to: provider) }.buttonStyle(.lookMain)
        Button("Cancel") { assistant.detach() }.padding(.horizontal, Space.s2)
    }
}

/// The field and the button below the questions.
private struct AskBar: View {
    @ObservedObject var assistant: Assistant
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            if let trouble = assistant.trouble {
                HStack(alignment: .top) {
                    Problem(text: trouble.text)
                    Spacer(minLength: 0)
                    switch trouble {
                    case .notConnected, .notAgreed: Button("Open settings", action: openSettings).font(.subheadline.weight(.semibold))
                    case .text: Button("Close", systemImage: "xmark") { assistant.trouble = nil }.labelStyle(.iconOnly)
                    }
                }
            }
            if let one = assistant.attached {
                HStack {
                    Label { Text("Only “\(one.title)”, \(ClockTime.text(one.start))").lineLimit(2) } icon: { Image(systemName: "paperclip") }.font(.subheadline)
                    Spacer(minLength: 0)
                    Button("Remove the recording", systemImage: "xmark.circle.fill") { assistant.detach() }.labelStyle(.iconOnly).foregroundStyle(Color.lookSoftInk).disabled(assistant.isBusy)
                }
            }
            HStack(alignment: .bottom, spacing: Space.s3) {
                TextField("Type a question", text: $assistant.draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.horizontal, Space.s3).padding(.vertical, Space.s2)
                    .background(Color.lookRaised, in: RoundedRectangle(cornerRadius: Radius.card))
                    .disabled(assistant.isListening)
                button
            }
        }
        .padding()
        .background(Color.lookSurface)
    }

    private var canSend: Bool { !assistant.isBusy && !assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    @ViewBuilder private var button: some View {
        if canSend {
            round("Send", "arrow.up") { assistant.sendDraft() }
        } else {
            switch assistant.state {
            case .idle where assistant.isSpeaking: round("Stop the voice", "stop.fill") { assistant.stopSpeaking() }
            case .idle: round("Speak", "mic.fill") { assistant.press() }
            case .starting: round("Cancel", "xmark") { assistant.press() }
            case .listening: round("Send the question", "arrow.up") { assistant.press() }
            case .thinking, .answering: round("Stop", "stop.fill") { assistant.press() }
            }
        }
    }

    private func round(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title3.weight(.semibold)).dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width: 44, height: 44)
                .foregroundStyle(Color.lookOnPrimary).background(Color.lookPrimary, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

private struct EarlierQuestions: View {
    @ObservedObject var assistant: Assistant
    @State private var asked: AssistantSession?

    var body: some View {
        LookList {
            ForEach(assistant.sessions) { session in
                NavigationLink(value: AssistantPage.Place.session(session.id)) {
                    VStack(alignment: .leading) {
                        Text(session.title)
                        Text("\(ClockTime.text(session.start)), \(session.provider.name)").font(.footnote).foregroundStyle(Color.lookSoftInk)
                    }
                }
                .swipeActions { Button("Delete", systemImage: "trash") { asked = session }.tint(.red) }
            }
        }
        .navigationTitle("Earlier questions")
        .sessionDeletion($asked, assistant)
    }
}

private struct EarlierQuestion: View {
    @ObservedObject var assistant: Assistant
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var asked: AssistantSession?

    var body: some View {
        let session = assistant.sessions.first { $0.id == id }
        ScrollView {
            VStack(alignment: .leading, spacing: Space.s6) {
                ForEach(session?.turns ?? []) { TurnView(turn: $0, company: session?.provider.company ?? "", isLast: false, assistant: assistant) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .background(Color.lookGround)
        .navigationTitle(session.map { ClockTime.text($0.start) } ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Delete", systemImage: "trash") { asked = session } }
        .sessionDeletion($asked, assistant)
        .onChange(of: session == nil) { if $1 { dismiss() } }
    }
}

private extension View {
    func sessionDeletion(_ asked: Binding<AssistantSession?>, _ assistant: Assistant) -> some View {
        alert("Delete these questions and answers?", isPresented: .init(get: { asked.wrappedValue != nil }, set: { if !$0 { asked.wrappedValue = nil } }), presenting: asked.wrappedValue) { session in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { assistant.delete(session.id) }
        } message: { session in Text("They are deleted on this iPhone and on your Mac. \(session.provider.company) can still have them for some time.") }
    }
}

/// The service, the account and the choices.
struct AssistantSettingsView: View {
    @ObservedObject var assistant: Assistant
    @ObservedObject var chatGPT: ChatGPTConnection
    @State private var key = ""
    @State private var isWrongKey = false
    @State private var asksConsent = false
    @State private var asksToLook = false
    @State private var asksSignOut = false
    @State private var asksReach: ReachQuestion?

    /// The page shows exactly what the yes is for.
    private struct ReachQuestion: Identifiable { let id = UUID(), provider: AssistantProvider, reach: AssistantReach, unknown: Date? }

    var body: some View {
        LookForm {
            Section {
                Picker("Service", selection: Binding(get: { assistant.settings.provider }, set: { if let new = $0 { assistant.use(new) } })) {
                    if assistant.settings.provider == nil { Text("None").tag(AssistantProvider?.none) }
                    ForEach(AssistantProvider.offered, id: \.self) { Text($0.name).tag(Optional($0)) }
                }
                .disabled(assistant.isBusy)
            } footer: { Text("You use your own account. Chinwaggle has no server between this iPhone and the service.") }
            switch assistant.settings.provider {
            case .chatGPT?: chatGPTAccount
            case .claude?: claudeAccount
            case nil: EmptyView()
            }
            if let provider = assistant.settings.provider, assistant.connected.contains(provider) { questions(provider) }
        }
        .navigationTitle("Assistant")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $chatGPT.page, onDismiss: chatGPT.closed) { SignInPage(url: $0.url).ignoresSafeArea() }
        .sheet(isPresented: $asksConsent) { if let provider = assistant.settings.provider { ConsentPage(provider: provider) { assistant.agree(to: provider) } } }
        .sheet(isPresented: $asksToLook) { if let provider = assistant.settings.provider { ConsentPage(provider: provider, about: .recordings) { assistant.letLook(provider, true) } } }
        .sheet(item: $asksReach) { one in
            ConsentPage(provider: one.provider, about: .reach(one.reach, unknown: one.unknown)) { assistant.reach(one.reach, for: one.provider, yes: true, unknown: one.unknown) }
        }
        .task { if chatGPT.models.isEmpty, assistant.settings.provider == .chatGPT { await chatGPT.loadModels() } }
        #if targetEnvironment(simulator)
        .task {
            if MadeUpAssistant.what == "consent" { asksConsent = true }
            if MadeUpAssistant.what == "look" { asksToLook = true }
            if MadeUpAssistant.what == "reach" { ask(.month, .claude) }
        }
        #endif
    }

    @ViewBuilder private var chatGPTAccount: some View {
        Section {
            if assistant.connected.contains(.chatGPT) {
                LabeledContent("Account", value: "Using ChatGPT plan")
                Link("Manage usage", destination: AssistantProvider.chatGPT.usage)
                if !assistant.settings.knowsPlan {
                    HStack {
                        Text("You're using your ChatGPT plan")
                        Spacer()
                        Button("Got it") { assistant.settings.knowsPlan = true }.buttonStyle(.borderless)
                    }
                }
                Button("Sign out", role: .destructive) { asksSignOut = true }.disabled(assistant.isBusy || chatGPT.isWorking)
                    .confirmationDialog("Sign out of ChatGPT?", isPresented: $asksSignOut, titleVisibility: .visible) {
                        Button("Sign out", role: .destructive) { Task { await chatGPT.signOut() } }
                    } message: { Text("Your earlier questions stay on this iPhone.") }
            } else {
                Button("Continue with ChatGPT") { chatGPT.begin() }.disabled(chatGPT.isWorking)
            }
            if chatGPT.isWorking { ProgressView() }
            if let problem = chatGPT.problem { Problem(text: problem) }
        } header: { Text("ChatGPT") } footer: { if !assistant.connected.contains(.chatGPT) { Text("A page of OpenAI opens. Your questions then count for the limits of your ChatGPT plan.") } }
    }

    @ViewBuilder private var claudeAccount: some View {
        Section {
            if assistant.connected.contains(.claude) {
                LabeledContent("Account", value: "Your API key is saved")
                Link("Manage usage", destination: AssistantProvider.claude.usage)
                Button("Remove the key", role: .destructive) { asksSignOut = true }.disabled(assistant.isBusy)
                    .confirmationDialog("Remove the key?", isPresented: $asksSignOut, titleVisibility: .visible) {
                        Button("Remove", role: .destructive) { do { try assistant.removeKey(.claude) } catch { assistant.trouble = .text("The key could not be removed. Try again.") } }
                    } message: { Text("It is removed from this iPhone. To end it completely, delete it in the Claude Console.") }
            } else {
                SecureField("API key", text: $key).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Save") {
                    isWrongKey = !assistant.saveClaudeKey(key)
                    if !isWrongKey { key = "" }
                }
                .disabled(key.isEmpty)
                if isWrongKey { Problem(text: "That is not an API key of Anthropic. It begins with sk-ant-.") }
                Link("Make a key in the Claude Console", destination: URL(string: "https://platform.claude.com/settings/keys")!)
            }
        } header: { Text("Claude") } footer: {
            Text("The key is only in the Keychain of this iPhone. Each question costs a little, on your Anthropic account. The Max, Ultra and Team plans have credits for this, which you get on claude.ai.")
        }
    }

    @ViewBuilder private func questions(_ provider: AssistantProvider) -> some View {
        Section {
            Toggle("Answer questions", isOn: .init(get: { assistant.settings.hasAgreed(to: provider) }, set: { if $0 { asksConsent = true } else { assistant.agree(to: provider, false) } }))
            Button("What goes out") { asksConsent = true }
        } footer: { Text("Your questions go to \(provider.company) only while this is on.") }
        if assistant.settings.hasAgreed(to: provider) {
            Section {
                Toggle("Look in my recordings", isOn: .init(get: { assistant.settings.looks(provider) }, set: { if $0 { asksToLook = true } else { assistant.letLook(provider, false) } }))
                if assistant.settings.looks(provider) {
                    Picker("How far back", selection: .init(get: { assistant.settings.reach(provider) }, set: { if $0 > assistant.settings.reach(provider) { ask($0, provider) } else { assistant.reach($0, for: provider) } })) {
                        ForEach(AssistantReach.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                    .disabled(assistant.isBusy)
                    if let closed = assistant.unknown(before: assistant.settings.reach(provider), for: provider) {
                        Button("Open the time before \(ClockTime.text(closed))") { ask(assistant.settings.reach(provider), provider) }
                    }
                }
            } footer: {
                Text("For questions about recordings \(assistant.settings.reach(provider).words), and the live text. Drafts of this iPhone go out for 48 hours only. Recordings marked Private never go out. For one older recording, use “Ask about this recording” on its page.")
            }
        }
        if assistant.extras != nil { Section { NavigationLink("Tools and skills", value: AssistantPage.Place.tools) } }
        Section {
            Picker("Model", selection: Binding(get: { assistant.settings.model(for: provider) ?? "" }, set: { assistant.settings.models[provider.rawValue] = $0 })) {
                switch provider {
                case .claude: ForEach(ClaudeService.models, id: \.id) { Text($0.name).tag($0.id) }
                case .chatGPT:
                    if chatGPT.models.isEmpty { Text(assistant.settings.model(for: provider) ?? "None").tag(assistant.settings.model(for: provider) ?? "") }
                    ForEach(chatGPT.models, id: \.id) { Text($0.name).tag($0.id) }
                }
            }
            Toggle("Search the web", isOn: $assistant.settings.searchesWeb)
            Picker("Speak the answers", selection: .init(get: { assistant.settings.speaking }, set: { assistant.settings.speech = $0 })) {
                ForEach(AssistantSpeech.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.navigationLink)
            NavigationLink("Voice", value: AssistantPage.Place.voices)
        } header: { Text("Answers") } footer: { Text("The web search is done by \(provider.company). A spoken answer is short, and the screen has all of it. A typed question gets no speech. A change begins with the next question.") }
        .disabled(assistant.isBusy)
    }
}

private extension AssistantSettingsView {
    func ask(_ reach: AssistantReach, _ provider: AssistantProvider) { asksReach = ReachQuestion(provider: provider, reach: reach, unknown: assistant.gap(before: reach)) }
}

/// What goes to which company, before the first question.
struct ConsentPage: View {
    enum About { case questions, recordings, reach(AssistantReach, unknown: Date?) }
    let provider: AssistantProvider
    var about = About.questions
    let agree: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.s4) {
                    Text("What goes to \(provider.company)").font(.lookTitle(.section))
                    switch about {
                    case .questions: questions
                    case .recordings: recordings(.twoDays, nil)
                    case .reach(let reach, let unknown): recordings(reach, unknown)
                    }
                    Link("Privacy rules of \(provider.company)", destination: provider.rules)
                    Button("Agree") {
                        agree()
                        dismiss()
                    }
                    .buttonStyle(.lookMain)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .background(Color.lookGround)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    @ViewBuilder private func recordings(_ reach: AssistantReach, _ unknown: Date?) -> some View {
        line("text.magnifyingglass", "When you ask about them: parts of the texts of your recordings \(reach.words), with their titles, times and the names of the speakers. It can be the whole text of a meeting.")
        line("dot.radiowaves.left.and.right", "Live text and drafts of this iPhone of the last 48 hours, also when they have mistakes.")
        if let unknown {
            line("questionmark.circle", "Before \(ClockTime.text(unknown)), this iPhone does not know if you deleted a recording that was Private. When another device recorded the same talk, its text is still in your library, and it can go out. Look for such recordings first, and mark them as Private. With “Agree”, you open this time too.")
        }
        if reach > .twoDays {
            line("exclamationmark.circle", "This iPhone sees a Private mark only when it gets your library with the mark. If you marked a recording on the Mac and deleted it soon after, mark the recording of the other device too.")
        }
        line("person.2", "These are also the words of other people. Ask them first where you must.")
        Text("What never goes out").font(.lookTitle(.section)).padding(.top, Space.s2)
        line("lock", "Recordings that are marked Private, and all other text of their time.")
        line("waveform", "Sound.")
        Text("Mark a recording as Private before you ask: text that went out cannot come back. You can mark it when your Mac has it. When two devices recorded the same talk, one mark is enough: the text of the other one stays here too, for that time. A mark that you make on the Mac counts here after the iPhone gets the next library. Each answer shows what was sent. \(provider.keeps)").foregroundStyle(Color.lookSoftInk)
    }

    @ViewBuilder private var questions: some View {
        line("text.bubble", "The text of your questions, and the answers in the same talk.")
        line("clock", "The time and the time zone of this iPhone.")
        line("magnifyingglass", "If the web search is on, \(provider.company) searches with words that it takes from your question.")
        line("wrench.and.screwdriver", "The names of the tools and skills that you add, the texts of the skills, and what the tools answer.")
        Text("What never goes out").font(.lookTitle(.section)).padding(.top, Space.s2)
        line("waveform", "The sound of your voice. This iPhone makes the text.")
        line("lock", "Your recordings and their texts, until you turn on “Look in my recordings” or attach one recording.")
        Text("\(provider.keeps) The questions and answers also stay on this iPhone and go to your own Mac, marked Private.").foregroundStyle(Color.lookSoftInk)
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: symbol).foregroundStyle(Color.lookPrimary) }
    }
}

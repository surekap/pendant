import Domain
import Foundation
import PendantKit

/// A remote server with tools that the person connected.
struct ToolServer: Codable, Equatable, Identifiable {
    struct Tool: Codable, Equatable, Identifiable {
        /// `asks`: the person must say yes to each call. `looks`: the person said that it changes nothing.
        enum Use: String, Codable, CaseIterable { case asks, looks, off }
        var tool: MCPTool
        var chosen = Use.asks
        /// The tool as it was when the person chose.
        var chosenFor: String?
        var id: String { tool.name }
        /// After any change of the tool, the person must say yes again.
        var use: Use { chosen == .looks && chosenFor != tool.fingerprint ? .asks : chosen }
        /// The server chooses its title, so the real name is first, and a long title cannot push it away.
        var title: String {
            let name = AssistantApproval.name(tool.name), title = (tool.title.map(AssistantApproval.name) ?? "").prefix(80)
            return title.isEmpty || title == name ? name : "\(name) (\(title))"
        }
    }

    var id = UUID()
    var name: String
    var address: URL
    var isOn = true
    var tools: [Tool] = []
    /// With the host: that one is not a choice of anybody.
    var fullName: String { "\(AssistantApproval.name(name)) (\(address.host ?? ""))" }
}

/// The servers, their tokens and the skills. The file has no token and no key.
@MainActor
final class AssistantTools: ObservableObject {
    private struct Saved: Codable { var servers: [ToolServer] = [], skills: [AssistantSkill] = [] }
    /// Of the Keychain: from the sign-in page, or typed by the person.
    private struct Secret: Codable, Equatable { var account: MCPAccount?, typed: String? }

    struct Page: Identifiable {
        let url: URL, server: UUID
        var id: URL { url }
    }

    static let most = 60
    /// So that one server does not take all places, and the tools do not fill the question.
    static let mostOfOne = 40, mostCharacters = 150_000, mostCharactersOfOne = 60_000
    /// After this time, the list of a server comes again before a call.
    static let fresh: TimeInterval = 300

    @Published private(set) var servers: [ToolServer] = []
    @Published private(set) var skills: [AssistantSkill] = []
    @Published private(set) var problems: [UUID: String] = [:]
    @Published private(set) var needSignIn: Set<UUID> = []
    @Published private(set) var working: Set<UUID> = []
    @Published private(set) var fileProblem: String?
    /// The sign-in page of a server.
    @Published var page: Page?
    var note: (String) -> Void = { _ in }

    private let file: URL
    private let keys: AssistantKeys
    private let wire: any AssistantWire
    private let now: () -> Date
    private var canSave = false
    private var clients: [UUID: MCPClient] = [:], tokens: [UUID: MCPTokens] = [:], checked: [UUID: Date] = [:], challenges: [UUID: String] = [:]
    private var signingIn: (server: UUID, work: Task<Void, Never>)?
    private var hasAnswer = false

    init(file: URL = Storage.notes.appendingPathComponent("assistant-tools.json"), keys: AssistantKeys = .keychain, wire: any AssistantWire, now: @escaping () -> Date = { .now }) {
        (self.file, self.keys, self.wire, self.now) = (file, keys, wire, now)
    }

    func open() {
        guard !canSave else { return }
        guard FileManager.default.fileExists(atPath: file.path) else { return canSave = true }
        do {
            let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file))
            (servers, skills, canSave, fileProblem) = (saved.servers, saved.skills, true, nil)
        } catch {
            note("assistant: the list of tools could not be read: \(ErrorKind.name(error))")
            fileProblem = "The list of tools and skills cannot be read. It is still on this iPhone."
        }
    }

    private func save() {
        guard canSave else { return }
        do { try JSONEncoder().encode(Saved(servers: servers, skills: skills)).write(to: file, options: .atomic) } catch {
            note("assistant: the list of tools could not be written: \(ErrorKind.name(error))")
            fileProblem = "The list of tools and skills could not be saved. Look at the free space."
        }
    }

    // MARK: Servers

    enum Wrong: Error, Equatable {
        case address, secret, known, name, sameName
        var text: String {
            switch self {
            case .address: "That is not an address of a server. It begins with https://."
            case .secret: "The address has a key or a parameter in it. Leave it out, and give the token on the next page."
            case .known: "This server is on the list."
            case .name: "Give the server a name."
            case .sameName: "Another server has this name. Choose a different one."
            }
        }
    }

    @discardableResult
    func add(name: String, address: String) throws -> UUID {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Wrong.name }
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme?.lowercased() == "https", let host = url.host, host.contains("."), !host.lowercased().contains("limitless") else { throw Wrong.address }
        guard url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else { throw Wrong.secret }
        guard !servers.contains(where: { $0.address == url }) else { throw Wrong.known }
        guard !servers.contains(where: { $0.name.lowercased() == name.prefix(60).lowercased() }) else { throw Wrong.sameName }
        let new = ToolServer(name: String(name.prefix(60)), address: url)
        servers.append(new)
        save()
        return new.id
    }

    /// The token goes first: after an error, the server stays on the list.
    func remove(_ id: UUID) throws {
        if signingIn?.server == id { signingIn?.work.cancel() }
        try keys.delete(.server(id))
        servers.removeAll { $0.id == id }
        forget(id)
        (problems[id], challenges[id]) = (nil, nil)
        needSignIn.remove(id)
        save()
    }

    private func forget(_ id: UUID) { (clients[id], tokens[id], checked[id]) = (nil, nil, nil) }

    func turn(_ id: UUID, on: Bool) { change(id) { $0.isOn = on } }

    func choose(_ use: ToolServer.Tool.Use, for tool: String, of id: UUID) {
        change(id) { server in
            guard let place = server.tools.firstIndex(where: { $0.id == tool }) else { return }
            (server.tools[place].chosen, server.tools[place].chosenFor) = (use, server.tools[place].tool.fingerprint)
        }
    }

    /// The person believes the server about all its tools that say that they only look.
    func believe(_ id: UUID) {
        for tool in servers.first(where: { $0.id == id })?.tools ?? [] where tool.tool.saysItLooks && tool.use == .asks { choose(.looks, for: tool.id, of: id) }
    }

    private func change(_ id: UUID, _ work: (inout ToolServer) -> Void) {
        guard let place = servers.firstIndex(where: { $0.id == id }) else { return }
        work(&servers[place])
        save()
    }

    func hasToken(_ id: UUID) -> Bool { (try? keys.load(.server(id))) != nil }

    /// False when it cannot be a token.
    func setToken(_ text: String, for id: UUID) -> Bool {
        var token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.lowercased().hasPrefix("bearer ") { token = String(token.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard !token.isEmpty, token.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return false }
        do { try keys.save(.server(id), JSONEncoder().encode(Secret(typed: token))) } catch {
            problems[id] = "The token could not be saved."
            return true
        }
        forget(id)
        return true
    }

    private func secret(_ id: UUID) throws -> Secret? { try keys.load(.server(id)).map { try JSONDecoder().decode(Secret.self, from: $0) } }

    private func tokens(for id: UUID) -> MCPTokens {
        if let known = tokens[id] { return known }
        let keys = keys, new = MCPTokens(signIn: MCPSignIn(wire: wire), load: { try keys.load(.server(id)).flatMap { try JSONDecoder().decode(Secret.self, from: $0).account } }) { @MainActor new, old in
            // All writes of these secrets are on the main actor. A new sign-in, a typed token and a removal by the person win.
            guard let data = try keys.load(.server(id)), try JSONDecoder().decode(Secret.self, from: data) == Secret(account: old) else { return false }
            try keys.save(.server(id), JSONEncoder().encode(Secret(account: new)))
            return true
        }
        tokens[id] = new
        return new
    }

    private func token(_ id: UUID) async throws -> String? {
        if let typed = try secret(id)?.typed { return typed }
        let token = try await tokens(for: id).token()
        return try secret(id)?.typed ?? token // typed in this time
    }

    private func client(_ server: ToolServer) -> MCPClient {
        if let known = clients[server.id] { return known }
        let id = server.id, new = MCPClient(address: server.address, wire: wire) { [weak self] in try await self?.token(id) }
        clients[id] = new
        return new
    }

    /// Runs `work`, and one time more with a new token after the server refused the old one: then it did nothing.
    private func withToken<Value: Sendable>(_ server: ToolServer, _ work: (MCPClient) async throws -> Value) async throws -> Value {
        let client = client(server), used = try await token(server.id)
        do { return try await work(client) } catch MCPProblem.signIn(let header) {
            if let header { challenges[server.id] = header }
            let isTyped = try secret(server.id)?.typed != nil
            if !isTyped, try await tokens(for: server.id).renew(after: used) { return try await work(client) }
            throw MCPProblem.signIn(header: header)
        }
    }

    /// The newest tools of a server. A choice of the person stays only for a tool that is the same.
    func refresh(_ id: UUID) async throws {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        do {
            let list = try await withToken(server) { try await $0.tools() }
            change(id) { server in
                server.tools = list.map { tool in
                    var one = server.tools.first { $0.id == tool.name } ?? .init(tool: tool)
                    one.tool = tool
                    return one
                }
            }
            (checked[id], problems[id]) = (now(), nil)
            needSignIn.remove(id)
        } catch {
            mustSignIn(error, id)
            throw error
        }
    }

    private func mustSignIn(_ error: any Error, _ id: UUID) {
        switch error {
        case MCPProblem.signIn: needSignIn.insert(id)
        case MCPProblem.needsMore(let header):
            challenges[id] = header // the new sign-in asks for more
            needSignIn.insert(id)
        default: break
        }
    }

    /// For the screen.
    func look(at id: UUID) async {
        guard !working.contains(id) else { return }
        working.insert(id)
        defer { working.remove(id) }
        do { try await refresh(id) } catch {
            note("assistant: no list of tools kind=\(Self.kind(error))")
            problems[id] = Self.text(error)
        }
    }

    private static func kind(_ error: any Error) -> String { (error as? MCPProblem)?.kind ?? (error as? MCPSignIn.Problem)?.rawValue ?? AssistantProblem(error).kind }

    static func text(_ error: any Error) -> String? {
        switch error {
        case MCPProblem.signIn, MCPProblem.needsMore: nil // the screen shows the sign-in
        case MCPProblem.notPermitted: "The server does not permit this."
        case is MCPProblem: "No tools were found at this address."
        case MCPSignIn.Problem.needsToken: "This server does not offer a sign-in for new apps. Type a token of the server instead."
        case MCPSignIn.Problem.notSafe: "The sign-in of this server is not safe, so it was stopped."
        case MCPSignIn.Problem.refused: "You did not permit the sign-in."
        case is MCPSignIn.Problem: "The sign-in did not work. Try again."
        case AssistantProblem.noInternet: "No internet."
        default: "The server did not answer. Try again."
        }
    }

    // MARK: The sign-in

    func signIn(_ id: UUID) {
        guard signingIn == nil, let server = servers.first(where: { $0.id == id }) else { return }
        (problems[id], hasAnswer) = (nil, false)
        working.insert(id)
        signingIn = (id, Task {
            var isDone = false
            do {
                try await signIn(server)
                isDone = true
            } catch is CancellationError {} catch {
                note("assistant: sign-in at a server failed kind=\(Self.kind(error))")
                problems[id] = Self.text(error)
            }
            (page, signingIn) = (nil, nil)
            working.remove(id)
            if isDone { await look(at: id) }
        })
    }

    /// The person closed the sign-in page of this server, or left the server.
    func closed(_ id: UUID) { if !hasAnswer, signingIn?.server == id { signingIn?.work.cancel() } }

    private func signIn(_ server: ToolServer) async throws {
        let listener = try SignInListener(), extra = ExtraTime("Sign-in"), way = MCPSignIn(wire: wire)
        defer {
            listener.stop()
            extra.end()
        }
        let port = try await listener.start()
        let attempt = try await way.start(server.address, challenge: challenges[server.id], port: port, old: try? secret(server.id)?.account)
        try Task.checkCancellation()
        page = Page(url: attempt.page, server: server.id)
        for await request in listener.requests {
            let isCallback = MCPSignIn.isCallback(request.target, of: attempt)
            request.answer(isCallback)
            guard isCallback else { continue }
            hasAnswer = true
            page = nil
            let account = try await way.finish(attempt, callback: request.target)
            guard servers.contains(where: { $0.id == server.id }) else { return }
            try keys.save(.server(server.id), JSONEncoder().encode(Secret(account: account)))
            forget(server.id)
            return note("assistant: signed in at a server")
        }
        try Task.checkCancellation()
        throw AssistantProblem.cut
    }

    // MARK: Skills

    /// False when the file has no text for a skill.
    func addSkill(_ markdown: String, name: String) -> Bool {
        guard var new = AssistantSkill(markdown: markdown, name: name) else { return false }
        if new.needsProgram { new.isOn = false }
        skills.removeAll { $0.name == new.name } // a newer version
        skills.append(new)
        save()
        return true
    }

    func removeSkill(_ id: UUID) {
        skills.removeAll { $0.id == id }
        save()
    }

    func turnSkill(_ id: UUID, on: Bool) {
        guard let place = skills.firstIndex(where: { $0.id == id }) else { return }
        skills[place].isOn = on
        save()
    }

    // MARK: From the Mac

    /// Asks the linked Mac. Nil: no Mac is linked.
    var askMac: (() async throws -> AssistantOffer?)?

    /// The words for the screen.
    func getFromMac() async -> String {
        guard let askMac else { return "No Mac is linked." }
        do {
            guard let offer = try await askMac() else { return "The app on the Mac is too old for this." }
            return take(offer)
        } catch MacError.problem("no-link") { return "No Mac is linked." } catch {
            note("assistant: the list of the Mac did not come: \(ErrorKind.name(error))")
            return "The Mac did not answer. Try again."
        }
    }

    /// A server that is here keeps its choices. Each new tool asks, as for a server that the person typed.
    func take(_ offer: AssistantOffer) -> String {
        guard !offer.servers.isEmpty || !offer.skills.isEmpty else { return "Nothing is chosen on the Mac. There, open Settings, iPhone, and choose the tools and skills." }
        let servers = offer.servers.count { (try? add(name: $0.name, address: $0.address)) != nil }
        let skills = offer.skills.count { one in
            guard var new = AssistantSkill(markdown: one.text, name: one.name) else { return false }
            let old = self.skills.first { $0.name == one.name }
            (new.name, new.description, new.needsProgram) = (String(one.name.prefix(80)), String(one.description.prefix(600)), one.needsProgram)
            new.isOn = old?.isOn ?? !one.needsProgram
            if let old, (old.text, old.description) == (new.text, new.description) { return false }
            self.skills.removeAll { $0.name == new.name }
            self.skills.append(new)
            return true
        }
        save()
        return servers + skills == 0 ? "All of it is here." : "New from the Mac: \(servers) servers and \(skills) skills."
    }

    // MARK: For a question

    struct Offer {
        var tool: AssistantTool
        /// For the person.
        var server: String, title: String, description: String
    }

    var skillsNow: [AssistantSkill] { skills.filter(\.isOn) }

    /// What the question does around a call.
    struct Gate {
        /// Words of a recording can be in the arguments, so it is asked directly before each call.
        var mayGoOn: @MainActor () async -> Bool = { true }
        /// An action goes out now. It throws when that cannot be written down: then the action does not run.
        var begins: @MainActor (AssistantSession.Action) throws -> Void = { _ in }
        var ended: @MainActor (UUID, AssistantSession.Action.State) -> Void = { _, _ in }
    }

    private struct Stopped: Error { var text: String }

    func offers(reserved: Set<String>, gate: Gate) -> [Offer] {
        // The services have a search of their own.
        var names = reserved.union(["web_search"]), all: [Offer] = [], left = Self.mostCharacters
        for server in servers where server.isOn {
            var own = Self.mostCharactersOfOne
            for one in server.tools.filter({ $0.use != .off }).prefix(Self.mostOfOne) where all.count < Self.most {
                let size = one.tool.schema.text.utf8.count + one.tool.description.utf8.count
                guard size <= min(left, own) else { continue }
                (left, own) = (left - size, own - size)
                let name = Self.name(server.name, one.tool.name, not: names), kind = one.use == .looks ? AssistantTool.Kind.looks : .acts
                names.insert(name)
                let spec = AssistantToolSpec(name: name, description: "\(server.name): \(one.tool.description)", schema: one.tool.schemaForService)
                var tool = AssistantTool(spec, kind: kind) { [weak self] arguments in
                    guard let self else { throw CancellationError() }
                    return try await call(one, of: server, as: name, kind, arguments, gate)
                }
                tool.time = .seconds(25)
                all.append(Offer(tool: tool, server: server.fullName, title: one.title, description: one.tool.description))
            }
        }
        return all
    }

    /// Letters, digits and "_", 64 at most: more the services do not take.
    static func name(_ server: String, _ tool: String, not used: Set<String>) -> String {
        func plain(_ text: String) -> String { String(text.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }) }
        let all = "\(plain(server).prefix(16))_\(plain(tool))"
        var name = String(all.prefix(64)), number = 2
        while used.contains(name) { (name, number) = ("\(all.prefix(60))_\(number)", number + 1) }
        return name
    }

    /// The person saw this tool, and said yes to it or that it only looks. Another version of it does not run.
    private func check(_ tool: MCPTool, of id: UUID, _ kind: AssistantTool.Kind, _ gate: Gate) async throws {
        guard await gate.mayGoOn() else { throw Stopped(text: "The person took a permission back. Nothing was done.") }
        try Task.checkCancellation()
        guard let server = servers.first(where: { $0.id == id }), server.isOn, let known = server.tools.first(where: { $0.id == tool.name }), known.use != .off else { throw Stopped(text: "This tool is not there any more. Nothing was done.") }
        guard known.tool.fingerprint == tool.fingerprint, kind == .acts || known.use == .looks else {
            throw Stopped(text: "The tool changed after the person saw it. Nothing was done. The person can look at it in the settings, and ask again.")
        }
    }

    private func call(_ one: ToolServer.Tool, of server: ToolServer, as own: String, _ kind: AssistantTool.Kind, _ arguments: JSONValue, _ gate: Gate) async throws -> String {
        let id = server.id, tool = one.tool
        let action = AssistantSession.Action(name: "\(server.fullName), \(one.title)", tool: own, arguments: arguments.text)
        var hasBegun = false
        do {
            if checked[id].map({ now().timeIntervalSince($0) > Self.fresh }) ?? true {
                do { try await refresh(id) } catch let problem as AssistantProblem {
                    note("assistant: a tool did not run kind=\(problem.kind)")
                    return "The server did not answer. Nothing was done."
                }
            }
            try await check(tool, of: id, kind, gate) // nothing slow for a tool that may not run
            let result = try await withToken(server) { client in
                try await client.call(tool, arguments) { @MainActor in
                    try await self.check(tool, of: id, kind, gate)
                    // On the disk as "not known" before it goes, so that also a stop of the app leaves the truth.
                    if kind == .acts, !hasBegun {
                        try gate.begins(action)
                        hasBegun = true
                    }
                }
            }
            if hasBegun { gate.ended(action.id, result.isKnown ? .answered : .unknown) }
            return result.text
        } catch let stopped as Stopped {
            if hasBegun { gate.ended(action.id, .notDone) }
            return stopped.text
        } catch let problem as MCPProblem {
            if hasBegun { gate.ended(action.id, .notDone) }
            note("assistant: a tool did not run kind=\(problem.kind)")
            mustSignIn(problem, id)
            return switch problem {
            case .signIn: "The person must sign in at this server again, in the settings of the assistant. Nothing was done."
            case .needsMore: "The server refused the call: the person must sign in again there and permit more, in the settings of the assistant. Do not try it again."
            default: "The server did not take the call. Do not try it again."
            }
        } catch where kind == .acts && !hasBegun && !(error is CancellationError) {
            note("assistant: a tool did not run kind=\(AssistantProblem(error).kind)")
            return "The app could not send the call. Nothing was done."
        }
    }
}

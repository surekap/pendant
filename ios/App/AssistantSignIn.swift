import Foundation
import Network
import PendantKit
import SafariServices
import SwiftUI

/// Waits on this iPhone for the answer of the sign-in page. Only this iPhone can reach it, and only while the page is open.
final class SignInListener: Sendable {
    /// `answer`: true when this was the callback.
    typealias Request = (target: String, answer: @Sendable (Bool) -> Void)
    let requests: AsyncStream<Request>
    private let output: AsyncStream<Request>.Continuation
    private let listener: NWListener
    private static let queue = DispatchQueue(label: "Assistant.signIn")

    init() throws {
        let rules = NWParameters.tcp
        rules.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: rules)
        (requests, output) = AsyncStream.makeStream()
    }

    /// The port, after it is ready: the page must not open before.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [output] connection in
            connection.start(queue: Self.queue)
            Self.read(connection, Data(), output)
        }
        let states = AsyncThrowingStream<UInt16, any Error> { states in
            listener.stateUpdateHandler = { [listener, output] state in
                switch state {
                case .ready: if let port = listener.port?.rawValue { states.yield(port) }
                case .failed(let error):
                    states.finish(throwing: error)
                    output.finish() // iOS can take the socket back later too
                case .cancelled: states.finish(throwing: CancellationError())
                default: break
                }
            }
        }
        listener.start(queue: Self.queue)
        for try await port in states { return port }
        throw CancellationError()
    }

    func stop() {
        listener.cancel()
        output.finish()
    }

    private static func read(_ connection: NWConnection, _ before: Data, _ output: AsyncStream<Request>.Continuation) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isOver, error in
            let all = before + (data ?? Data())
            if let target = target(all) {
                output.yield((target, { isCallback in reply(connection, isCallback) }))
            } else if isOver || error != nil || all.count > 16_384 { connection.cancel() } else { read(connection, all, output) }
        }
    }

    /// Of the first line, "GET /auth/callback?… HTTP/1.1". Nil until the line is complete.
    static func target(_ data: Data) -> String? {
        guard let end = data.firstRange(of: Data("\r\n".utf8)) else { return nil }
        let words = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self).split(separator: " ")
        return words.count == 3 && words[0] == "GET" ? String(words[1]) : nil
    }

    private static func reply(_ connection: NWConnection, _ isCallback: Bool) {
        let page = isCallback ? "<!doctype html><meta name=viewport content=\"width=device-width\"><p style=\"font:18px system-ui;margin:2em\">You can go back to Chinwaggle." : ""
        let head = "HTTP/1.1 \(isCallback ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + page).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// The ChatGPT account: the sign-in, the models and the sign-out.
@MainActor
final class ChatGPTConnection: ObservableObject {
    @Published var page: Page?
    @Published private(set) var isWorking = false
    @Published private(set) var problem: String?
    @Published private(set) var models: [ChatGPTService.Model] = []
    var note: (String) -> Void = { _ in }

    struct Page: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private static let hostKey = "Assistant.host"
    private let assistant: Assistant
    private let wire: any AssistantWire
    private let signIn: ChatGPTSignIn
    private let tokens: ChatGPTTokens
    private var work: Task<Void, Never>?
    /// The page closes by itself then.
    private var hasAnswer = false

    init(assistant: Assistant, wire: any AssistantWire, tokens: ChatGPTTokens) {
        (self.assistant, self.wire, self.tokens) = (assistant, wire, tokens)
        signIn = ChatGPTSignIn(wire: wire)
    }

    /// The new account of a refresh is stored only for the account that is still here: a sign-out must not come back.
    static func tokens(_ keys: AssistantKeys, _ wire: any AssistantWire) -> ChatGPTTokens {
        ChatGPTTokens(signIn: ChatGPTSignIn(wire: wire), load: { try keys.account() }, save: { new in
            guard try keys.account()?.subject == new.subject else { return }
            try keys.save(new)
        })
    }

    private var host: UUID {
        if let saved = UserDefaults.standard.string(forKey: Self.hostKey).flatMap(UUID.init) { return saved }
        let new = UUID()
        UserDefaults.standard.set(new.uuidString, forKey: Self.hostKey)
        return new
    }

    func begin() {
        guard work == nil else { return }
        (isWorking, problem, hasAnswer) = (true, nil, false)
        work = Task {
            do { try await run() } catch is CancellationError {} catch {
                note("assistant: sign-in failed kind=\((error as? ChatGPTSignIn.Problem).map { "\($0)" } ?? (error as? AssistantProblem)?.kind ?? ErrorKind.name(error))")
                problem = switch error {
                case ChatGPTSignIn.Problem.refused: "You did not permit the sign-in."
                case ChatGPTSignIn.Problem.noPlanUse: "ChatGPT did not permit the use of your plan. Try again, and permit it on the page."
                case ChatGPTSignIn.Problem.otherAccount: "That was another ChatGPT account. Sign out here first."
                case AssistantProblem.noInternet: "No internet."
                default: "The sign-in did not work. Try again."
                }
            }
            (page, isWorking, work) = (nil, false, nil)
        }
    }

    /// The page is closed. `page` does not tell who did it: SwiftUI sets it to nil first.
    func closed() { if !hasAnswer { work?.cancel() } }

    private func run() async throws {
        let listener = try SignInListener()
        // The person can go to another app for a code.
        let extra = ExtraTime("Sign-in")
        defer {
            listener.stop()
            extra.end()
        }
        let port = try await listener.start(), attempt = ChatGPTSignIn.start(host: host, port: port, account: try? assistant.keys.account())
        page = Page(url: attempt.page)
        for await request in listener.requests {
            let isCallback = ChatGPTSignIn.isCallback(request.target, of: attempt)
            request.answer(isCallback)
            guard isCallback else { continue }
            hasAnswer = true
            page = nil
            let account = try await signIn.finish(attempt, callback: request.target)
            try assistant.keys.save(account)
            await tokens.forget()
            note("assistant: signed in service=chatGPT")
            assistant.came(.chatGPT)
            await loadModels()
            return
        }
        try Task.checkCancellation()
        throw AssistantProblem.cut
    }

    func loadModels() async {
        guard assistant.connected.contains(.chatGPT) else { return }
        do {
            models = try await ChatGPTService(wire: wire, token: { [tokens] in try await tokens.token() }).models()
            let chosen = assistant.settings.model(for: .chatGPT)
            if !models.contains(where: { $0.id == chosen }), let first = models.first { assistant.settings.models[AssistantProvider.chatGPT.rawValue] = first.id }
            problem = models.isEmpty ? "ChatGPT offers no model for this account." : nil
        } catch {
            note("assistant: no list of models kind=\(AssistantProblem(error).kind)")
            problem = AssistantProblem(error) == .notSignedIn ? "Sign in again." : "The list of models did not come. Try again."
        }
    }

    /// The tokens go from this iPhone in every case.
    func signOut() async {
        isWorking = true
        defer { isWorking = false }
        let account = try? assistant.keys.account()
        do { try assistant.removeKey(.chatGPT) } catch { return problem = "The sign-out did not work. Try again." }
        await tokens.forget()
        (models, problem) = ([], nil)
        guard let account else { return }
        for wait in [0, 1, 3] {
            try? await Task.sleep(for: .seconds(wait))
            do {
                try await signIn.signOut(account)
                return note("assistant: signed out service=chatGPT")
            } catch let error where [.busy, .noInternet, .cut].contains(AssistantProblem(error)) { continue } catch { break }
        }
        note("assistant: signed out here, not confirmed by OpenAI")
        problem = "You are signed out on this iPhone, but OpenAI did not confirm it. To be sure, disconnect Chinwaggle in the settings of ChatGPT."
    }
}

/// The sign-in page. Not the Safari app: iOS would stop this app, and the answer could not come.
struct SignInPage: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

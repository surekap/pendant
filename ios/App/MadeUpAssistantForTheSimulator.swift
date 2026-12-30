#if targetEnvironment(simulator)
import Domain
import Foundation
import PendantKit
import Synchronization

/// The simulator has no account and no speech engine. `-madeUpAssistant start|answer|sources|listening|problem|earlier|settings|consent|look|reach|voices|attach|formatted|yes|long|tools|skills|map|steps|broken|drawing`
/// opens the assistant with a made-up service. Nothing goes out.
enum MadeUpAssistant {
    static let what = UserDefaults.standard.string(forKey: "madeUpAssistant")
    private static let asksForAYes = what == "yes" || what == "long"

    private static var diagram: String? {
        let map = """
        Here is the mind map.

        ```diagram
        {"kind": "mindmap", "title": "Tea house", "boxes": [{"id": "a", "text": "Tea house"}, {"id": "b", "text": "Shop"}, {"id": "c", "text": "Money"}, {"id": "d", "text": "चाय और नाश्ता"}, {"id": "e", "text": "Opens in April, when the new kitchen is ready and all papers are here"}, {"id": "f", "text": "కొత్త వంటగది"}, {"id": "g", "text": "Rent"}, {"id": "h", "text": "Loan of the bank"}, {"id": "i", "text": "मसाला चाय"}, {"id": "j", "text": "అల్లం టీ"}],
         "lines": [{"from": "a", "to": "b"}, {"from": "a", "to": "c"}, {"from": "a", "to": "d"}, {"from": "b", "to": "e"}, {"from": "b", "to": "f"}, {"from": "c", "to": "g"}, {"from": "c", "to": "h"}, {"from": "d", "to": "i"}, {"from": "d", "to": "j"}]}
        """
        return switch what {
        case "map": map + "\n```\n\nThe kitchen decides the day of the opening."
        case "broken": map.replacingOccurrences(of: "{\"from\": \"d\", \"to\": \"j\"}", with: "{\"from\": \"j\", \"to\": \"a\"}, {\"from\": \"d\", \"to\": \"j\"}") + "\n```\n\nThe kitchen decides the day of the opening."
        case "drawing": String(map.prefix(400))
        case "steps": """
            These are the steps.

            ```diagram
            {"kind": "steps", "title": "How we decide", "boxes": [{"id": "1", "text": "Asha asks the bank for a loan"}, {"id": "2", "text": "Is the loan agreed?"}, {"id": "3", "text": "Sign the papers for the shop"}, {"id": "4", "text": "Look for a smaller shop"}, {"id": "5", "text": "దుకాణం తెరవండి"}],
             "lines": [{"from": "1", "to": "2"}, {"from": "2", "to": "3", "text": "yes"}, {"from": "2", "to": "4", "text": "no"}, {"from": "4", "to": "1"}, {"from": "3", "to": "5"}]}
            ```
            """
        default: nil
        }
    }

    /// Keys only in memory.
    static func keys(_ all: [AssistantKeys.Name: Data] = [:]) -> AssistantKeys {
        final class Box: Sendable { let all = Mutex<[AssistantKeys.Name: Data]>([:]) }
        let box = Box()
        box.all.withLock { $0 = all }
        return AssistantKeys(load: { name in box.all.withLock { $0[name] } }, save: { name, data in box.all.withLock { $0[name] = data } }, delete: { name in box.all.withLock { $0[name] = nil } })
    }

    @MainActor
    static func make() -> Assistant {
        let defaults = UserDefaults(suiteName: "MadeUpAssistant")!
        defaults.removePersistentDomain(forName: "MadeUpAssistant")
        var settings = AssistantSettings(provider: .claude)
        if what != "consent" { settings.agreed = [AssistantProvider.claude.rawValue] }
        defaults.set(try? JSONEncoder().encode(settings), forKey: Assistant.settingsKey)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("made-up-assistant", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        let assistant = Assistant(ear: Ear(), mouth: Mouth(), keys: what == "start" ? keys() : keys([.claude: Data("made-up".utf8)]), store: AssistantStore(folder: folder), defaults: defaults,
                                  askPermission: { true }, service: { _ in Service() })
        if ["yes", "long", "tools", "skills"].contains(what) { assistant.extras = tools() }
        if what == "reach" { assistant.knownSince = { .now.addingTimeInterval(-48 * 3_600) } }
        Task {
            while !assistant.isReady { try? await Task.sleep(for: .milliseconds(100)) }
            if ["yes", "long", "tools", "skills"].contains(what), let tools = assistant.extras {
                _ = tools.addSkill("---\nname: tea-letters\ndescription: How to write to the tea club.\n---\nWrite short letters.", name: "")
                _ = tools.addSkill("---\nname: tea-table\ndescription: Makes a table.\n---\nRun scripts/table.py.", name: "")
                guard let id = try? tools.add(name: "Calendar", address: "https://calendar.example.com/mcp") else { return }
                await tools.look(at: id)
                guard asksForAYes else { return }
                assistant.draft = "Plan tea with Asha tomorrow at four."
                return assistant.sendDraft()
            }
            if what == "settings" || what == "reach" { assistant.letLook(.claude, true) }
            guard ["answer", "formatted", "attach", "sources", "problem", "earlier", "listening", "map", "steps", "broken", "drawing"].contains(what) else { return }
            if what == "attach" {
                let start = Date.now.addingTimeInterval(-7 * 86_400), id = UUID()
                let one = LibraryRecording(id: id, title: "Tea house, plan for the spring", source: .imported, startedAt: start, endedAt: start.addingTimeInterval(9_000), transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 9, text: "We open in April.")])
                assistant.sources = { AssistantSources(library: [one], changes: [], shown: [one]) }
                return assistant.attach(id, title: one.title, start: start)
            }
            if what == "listening" { return assistant.press() }
            if what == "sources" || what == "steps" {
                assistant.letLook(.claude, true)
                assistant.sources = {
                    var one = AssistantSources(library: [], changes: [])
                    let start = Date.now.addingTimeInterval(-3_600)
                    one.texts = [QuickText(id: "one", pages: [], start: start, through: start.addingTimeInterval(9), language: "en", madeAt: .now, lines: [.init(id: UUID(), start: start, end: start.addingTimeInterval(9), text: "We meet at the tea house at nine.")])]
                    one.local = [LocalRecording(id: "made-up", start: start, end: start.addingTimeInterval(9), pages: [], audio: 9)]
                    return one
                }
                assistant.draft = what == "steps" ? "Draw how we decide about the shop." : "Where do we meet?"
                assistant.sendDraft()
                guard what == "steps" else { return }
                while assistant.sessions.first?.turns.last?.ended == nil { try? await Task.sleep(for: .milliseconds(200)) }
                // The person makes it Private after the answer.
                let start = Date.now.addingTimeInterval(-3_600)
                let one = LibraryRecording(title: "Tea house", source: .imported, startedAt: start, endedAt: start.addingTimeInterval(60), tags: [PrivateMark.tag])
                assistant.sources = { AssistantSources(library: [one], changes: [], shown: [one]) }
                return
            }
            assistant.draft = ["map", "broken", "drawing"].contains(what) ? "Make a mind map of the tea house." : what == "formatted" ? "Compare teas for the evening." : what == "problem" ? "Is the shop open now?" : "What is a good tea for the evening?"
            assistant.sendDraft()
        }
        return assistant
    }

    @MainActor private static func tools() -> AssistantTools {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("made-up-tools.json")
        try? FileManager.default.removeItem(at: file)
        return AssistantTools(file: file, keys: keys(), wire: Server())
    }

    /// A made-up calendar.
    private struct Server: AssistantWire {
        func open(_ request: URLRequest) async throws -> AssistantReply {
            let asked = try JSONValue(parsing: request.httpBody ?? Data())
            let event: JSONValue = ["type": "object", "properties": ["title": ["type": "string"], "start": ["type": "string"], "guests": ["type": "string"]]]
            let result: JSONValue = asked["method"] == "tools/list" ? ["tools": [
                ["name": "list_events", "title": "Look at events", "description": "Lists the events of some days.", "inputSchema": ["type": "object"], "annotations": ["readOnlyHint": true]],
                ["name": "create_event", "title": "Create an event", "description": "Creates an event and invites guests.", "inputSchema": event]]] : ["content": [["type": "text", "text": "Created."]]]
            let answer = try (["jsonrpc": "2.0", "id": asked["id"] ?? .null, "result": result] as JSONValue).encoded()
            return AssistantReply(status: 200, headers: ["content-type": "application/json"], body: AsyncThrowingStream { $0.yield(answer); $0.finish() })
        }
    }

    private struct Service: AssistantService {
        func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error> {
            AsyncThrowingStream { output in
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    if what == "problem" { return output.finish(throwing: AssistantProblem.noInternet) }
                    let looked = request.items.contains { if case .results = $0 { true } else { false } }
                    if what == "sources" || what == "steps", !looked {
                        output.yield(.ended(.tools, calls: [.init(id: "1", name: AssistantLookups.search, arguments: ["words": "meet"])], replay: ["call"]))
                        return output.finish()
                    }
                    if asksForAYes, !looked {
                        output.yield(.ended(.tools, calls: [.init(id: "1", name: "Calendar_create_event", arguments: ["title": .string(what == "long" ? String(repeating: "Tea with Asha at the tea house. ", count: 60) + "This is the end." : "Tea with Asha"), "start": "2026-12-30T16:00", "guests": "asha@example.com"])], replay: ["call"]))
                        return output.finish()
                    }
                    if asksForAYes {
                        output.yield(.text("It is in your calendar."))
                        output.yield(.ended(.answer, calls: [], replay: []))
                        return output.finish()
                    }
                    if let diagram = MadeUpAssistant.diagram {
                        for piece in diagram.split(separator: " ", omittingEmptySubsequences: false) {
                            output.yield(.text(piece + " "))
                            try? await Task.sleep(for: .milliseconds(15))
                        }
                        // For a picture, the answer goes on for ever.
                        if what == "drawing" { return }
                        output.yield(.ended(.answer, calls: [], replay: []))
                        return output.finish()
                    }
                    if what == "formatted" {
                        output.yield(.text("""
                        ## Teas for the evening
                        **Rooibos** is the best choice, because it has no caffeine. Chamomile has none either. ([twinings.co.uk](https://twinings.co.uk/collections/redbush-rooibos-tea?utm_source=openai))

                        | Tea | Caffeine | Taste |
                        |---|---|---|
                        | Rooibos | None | Sweet, full |
                        | Chamomile | None | Soft, like flowers |
                        | Green tea | About 30 mg in a cup | Fresh |

                        ### How to make it
                        1. Boil the water.
                        2. Wait for **five minutes**.
                           - Rooibos can stay longer.
                        3. Add milk, or not.

                        > A cup before bed is also water before bed.
                        """))
                        output.yield(.ended(.answer, calls: [], replay: []))
                        return output.finish()
                    }
                    if what != "sources" { output.yield(.webSearch("tea without caffeine evening")) }
                    let text = what == "sources" ? "At the tea house at nine. This is from a draft, so a word can be wrong." : "Rooibos is a good choice, because it has no caffeine. Chamomile and peppermint also have none. Black and green tea can keep you awake."
                    for word in text.split(separator: " ") {
                        output.yield(.text(word + " "))
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                    output.yield(.ended(.answer, calls: [], replay: []))
                    output.finish()
                }
            }
        }
    }

    private final class Ear: AssistantEar {
        private var work: Task<Void, Never>?
        let isHeadset = false
        func hear(headset: String?) async throws -> AsyncThrowingStream<String, any Error> {
            let (words, output) = AsyncThrowingStream.makeStream(of: String.self)
            work = Task {
                var all = ""
                output.yield(all)
                for word in "What is a good tea for the".split(separator: " ") {
                    try? await Task.sleep(for: .milliseconds(300))
                    all += (all.isEmpty ? "" : " ") + word
                    output.yield(all)
                }
                // For a picture, the person goes on for ever.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    all += what == "listening" ? "" : " evening"
                    output.yield(all)
                }
                output.finish()
            }
            return words
        }
        func stop() { work?.cancel() }
    }

    private final class Mouth: AssistantMouth {
        var ended: () -> Void = {}
        var isSpeaking = false
        var voices: [String: String] = [:]
        func say(_ sentence: String, voice: String?) { isSpeaking = true }
        func finish() { stop() }
        func stop(leavesSound: Bool) {
            guard isSpeaking else { return }
            isSpeaking = false
            ended()
        }
    }
}
#endif

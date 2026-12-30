import Domain
import XCTest
@testable import PendantKit

final class AssistantOfferTests: XCTestCase {
    private var home = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("offer-\(UUID().uuidString)", isDirectory: true)
        for (name, text) in [("tea", "---\nname: tea-letters\ndescription: Letters\n---\nWrite short letters."), ("empty", " ")] {
            let folder = home.appendingPathComponent(".claude/skills/\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent("SKILL.md"))
        }
        try Data(#"""
        {"oauthAccount":{"token":"SECRET-0"},"mcpServers":{
          "mail":{"type":"http","url":"https://mail.example.com/mcp","headers":{"Authorization":"Bearer SECRET-1"}},
          "query":{"type":"http","url":"https://a.example.com/mcp?key=SECRET-2"},
          "short":{"type":"http","url":"https://a.example.com/s/k3Y9s8D/mcp"},
          "number":{"type":"http","url":"https://a.example.com/s/1234567890123456/mcp"},
          "seven":{"type":"http","url":"https://mcp.context7.com/v2/mcp"},
          "host":{"type":"http","url":"https://k3y9s8d7f6.example.com/mcp"},
          "path":{"type":"http","url":"https://a.example.com/a1b2c3d4e5f6a7b8c9d0/mcp"},
          "plain":{"type":"http","url":"http://a.example.com/mcp"},
          "local":{"type":"stdio","command":"tool","env":{"KEY":"SECRET-3"}}}}
        """#.utf8).write(to: home.appendingPathComponent(".claude.json"))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    func testOnlyNamesAndPlainAddressesAreFound() {
        let found = AssistantOfferSource(home: home).find()
        XCTAssertEqual(found.servers, [.init(name: "mail", address: "https://mail.example.com/mcp"), .init(name: "seven", address: "https://mcp.context7.com/v2/mcp")])
        XCTAssertEqual(found.left, ["host", "number", "path", "plain", "query", "short"])
        XCTAssertEqual(found.skills.map(\.folder), ["tea"])
    }

    func testOnlyWhatThePersonTickedGoesOutAndNoSecret() async throws {
        let source = AssistantOfferSource(home: home), found = source.find()
        XCTAssertEqual(source.offer([]), AssistantOffer())
        let handlers = PhoneLinkHandlers(hello: { HelloAnswer(pendantID: "", macCollects: false) }, pages: { _ in PagesAnswer(pages: []) }, library: { _ in nil }, audio: { _ in nil }, changes: { _ in [] }, log: { _ in }, contact: {},
                                         assistant: { source.offer(Set(found.servers.map(\.id) + found.skills.map(\.id))) })
        let key = String(repeating: "a", count: 64), router = PhoneLinkRouter(key: key, handlers: handlers)
        let head = HTTPRequestHead(method: "GET", target: "/v1/assistant", headers: ["authorization": "Bearer \(key)"])
        XCTAssertNil(router.refusal(head))
        XCTAssertEqual(router.refusal(HTTPRequestHead(method: "GET", target: "/v1/assistant"))?.status, 401)
        guard case .data(let data) = await router.answer(head, body: Data()).body else { return XCTFail("no data") }
        let offer = try PhoneLink.decoder.decode(AssistantOffer.self, from: data)
        XCTAssertEqual(offer.servers.map(\.name), ["mail", "seven"])
        XCTAssertEqual(offer.skills.map(\.text), ["Write short letters."])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("SECRET"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("a1b2"))
    }

    func testAMacWithoutTheListSaysSo() {
        let key = String(repeating: "a", count: 64)
        let handlers = PhoneLinkHandlers(hello: { HelloAnswer(pendantID: "", macCollects: false) }, pages: { _ in PagesAnswer(pages: []) }, library: { _ in nil }, audio: { _ in nil }, changes: { _ in [] }, log: { _ in }, contact: {})
        XCTAssertEqual(PhoneLinkRouter(key: key, handlers: handlers).refusal(HTTPRequestHead(method: "GET", target: "/v1/assistant", headers: ["authorization": "Bearer \(key)"]))?.status, 404)
    }
}

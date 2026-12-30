import Domain
import Foundation
import XCTest
@testable import PendantKit

final class RecordingRouteTests: XCTestCase {
    private let key = String(repeating: "0123456789abcdef", count: 4)
    private let id = UUID()
    private var library = URL(fileURLWithPath: "/")
    private struct Bad: Error {}

    override func setUpWithError() throws { library = try PageFixtures.makeRoot("RecordingRoute") }
    override func tearDown() { try? FileManager.default.removeItem(at: library) }

    private func router(_ recordings: RecordingHandlers?) -> PhoneLinkRouter {
        PhoneLinkRouter(key: key, handlers: PhoneLinkHandlers(hello: { throw Bad() }, pages: { _ in XCTFail("the vault of the Pendant"); throw Bad() }, library: { _ in nil }, audio: { _ in nil },
                                                              changes: { _ in [] }, log: { _ in XCTFail("not a log") }, contact: {}, recordings: recordings))
    }
    private func handlers(_ inbox: RecordingInbox) -> RecordingHandlers {
        RecordingHandlers(states: { RecordingStates(recordings: try await inbox.states(rows: [])) }, store: { try await inbox.store($0).answer },
                          delete: { for id in $0 { try await inbox.mark(id, as: .deleted) } }, importAgain: { for id in $0 { try await inbox.importAgain(id) } })
    }
    private func ask(_ router: PhoneLinkRouter, _ method: String, _ target: String, _ body: Data = Data(), key given: String? = nil, hash: String? = nil) async -> HTTPAnswer {
        var headers = ["authorization": "Bearer \(given ?? key)", "content-length": "\(body.count)"]
        if method == "POST" { headers["x-sha256"] = hash ?? PendantPageLedger.sha256Hex(body) }
        let head = HTTPRequestHead(method: method, target: target, headers: headers)
        if let no = router.refusal(head) { return no }
        return await router.answer(head, body: body)
    }
    private func read<T: Decodable>(_ type: T.Type, _ answer: HTTPAnswer) throws -> T {
        guard case .data(let data) = answer.body else { throw Bad() }
        return try PhoneLink.decoder.decode(type, from: data)
    }

    func testPartsArriveAndTheStateComesBack() async throws {
        let router = router(handlers(RecordingInbox(libraryFolder: library))), items = try MadeUpInbox.parts(2, of: id).map(MadeUpInbox.item)
        let answer = await ask(router, "POST", "/v1/recordings", try PageBundle.encode(items))
        XCTAssertEqual(answer.status, 200)
        XCTAssertEqual(try read(PagesAnswer.self, answer).pages.map(\.sha256), items.map(\.sha256))
        let states = await ask(router, "GET", "/v1/recordings")
        XCTAssertEqual(try read(RecordingStates.self, states).recordings, [RecordingState(id: id, place: "arriving", hasEnd: true)])
        let gone = await ask(router, "POST", "/v1/recordings/delete", try PhoneLink.encoder.encode(RecordingIDs(ids: [id])))
        XCTAssertEqual(gone.status, 200)
        let after = await ask(router, "POST", "/v1/recordings", try PageBundle.encode(items))
        XCTAssertEqual(try read(PagesAnswer.self, after).pages.map(\.problem), ["deleted", "deleted", "deleted"])
        let again = await ask(router, "POST", "/v1/recordings/import-again", try PhoneLink.encoder.encode(RecordingIDs(ids: [id])))
        XCTAssertEqual(again.status, 503, "a deleted recording does not come back")
    }

    func testAMacWithoutTheInboxAnswers404BeforeTheBodyIsSent() async throws {
        for (method, target) in [("GET", "/v1/recordings"), ("POST", "/v1/recordings"), ("POST", "/v1/recordings/delete"), ("POST", "/v1/recordings/import-again")] {
            let head = HTTPRequestHead(method: method, target: target, headers: ["authorization": "Bearer \(key)", "content-length": "0"])
            XCTAssertEqual(router(nil).refusal(head)?.status, 404)
        }
    }

    func testWrongRequests() async throws {
        let router = router(handlers(RecordingInbox(libraryFolder: library))), bundle = try PageBundle.encode([])
        var statuses: [Int] = []
        statuses.append(await ask(router, "GET", "/v1/recordings", key: "x").status)
        statuses.append(await ask(router, "POST", "/v1/recordings", bundle, hash: String(repeating: "0", count: 64)).status)
        statuses.append(await ask(router, "POST", "/v1/recordings", bundle, hash: "").status)
        statuses.append(await ask(router, "POST", "/v1/recordings", Data("no".utf8)).status)
        statuses.append(await ask(router, "POST", "/v1/recordings/delete", Data("no".utf8)).status)
        statuses.append(await ask(router, "PUT", "/v1/recordings").status)
        XCTAssertEqual(statuses, [401, 422, 400, 422, 400, 404])
        let head = HTTPRequestHead(method: "POST", target: "/v1/recordings", headers: ["authorization": "Bearer \(key)", "content-length": "\(PhoneLink.maximumBodyBytes + 1)"])
        XCTAssertEqual(router.refusal(head)?.status, 413)
    }
}

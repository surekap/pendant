import Domain
import Foundation
import XCTest
@testable import PendantKit

final class GatewayClientsTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("gateway-clients.json") }
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    override func setUp() async throws { root = try PageFixtures.makeRoot("GatewayClients") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func clients() -> GatewayClients { GatewayClients(root: root) }

    private func allFiles() throws -> String {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }.joined()
    }

    func testARequestForMoreKeepsWhatTheAppHas() throws {
        let clients = GatewayClients(root: root)
        let new = try clients.ask(name: "New", scopes: Set(GatewayScope.allCases))
        XCTAssertEqual(new.preselected(clients.all), Set(GatewayScope.allCases).subtracting([.notes, .media]))
        XCTAssertTrue(clients.decide(new.id, allow: nil))
        let old = try clients.add(name: "Old", scopes: [.notes])
        let more = try clients.ask(name: "", scopes: [.notes, .media, .summaries], token: old.token)
        XCTAssertEqual(more.preselected(clients.all), [.items, .notes, .summaries])
    }

    func testATokenGivesAccessUntilItIsRemoved() throws {
        let list = clients()
        let (client, token) = try list.add(name: "Notes", scopes: [.transcripts], now: now)
        XCTAssertEqual(token.count, 64)
        XCTAssertEqual(client.scopes, [.items, .transcripts], "the items are always needed")
        XCTAssertEqual(list.client(token: token)?.id, client.id)
        for wrong in ["", "x", token.uppercased() + "0", String(token.dropLast()) + "g", client.id.uuidString] { XCTAssertNil(list.client(token: wrong)) }
        XCTAssertFalse(try allFiles().contains(token))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        let later = clients()
        XCTAssertEqual(later.client(token: token), client)
        XCTAssertEqual(later.libraryID, list.libraryID)
        try later.take(.transcripts, from: client.id)
        XCTAssertEqual(later.client(token: token)?.scopes, [.items])
        try later.take(.items, from: client.id)
        XCTAssertEqual(later.client(token: token)?.scopes, [.items])
        try later.remove(client.id)
        XCTAssertNil(later.client(token: token))
        XCTAssertNil(clients().client(token: token))
        XCTAssertEqual(clients().libraryID, list.libraryID)
    }

    func testTheLastContact() throws {
        let list = clients()
        let (client, token) = try list.add(name: "Notes", scopes: [], now: now)
        XCTAssertNil(client.lastContact)
        list.contact(client.id, now: now)
        list.contact(client.id, now: now + 5)
        XCTAssertEqual(list.client(token: token)?.lastContact, now + 5)
        XCTAssertEqual(clients().client(token: token)?.lastContact, now, "not a write for each request")
    }

    func testAnAppAsksAndGetsItsTokenOneTime() throws {
        let list = clients()
        let request = try list.ask(name: "Secondbrain", scopes: [.transcripts, .notes], now: now)
        XCTAssertEqual(request.code.count, 6)
        XCTAssertTrue(request.code.allSatisfy(\.isNumber))
        XCTAssertEqual(request.scopes, [.items, .transcripts, .notes])
        XCTAssertEqual(list.pending(now: now), request)
        XCTAssertEqual(try list.answer(request.id, now: now), .waiting)
        XCTAssertTrue(list.decide(request.id, allow: [.transcripts, .media], now: now))
        XCTAssertNil(list.pending(now: now))
        XCTAssertTrue(list.all.isEmpty, "until the app gets it")
        guard case .allowed(let client, let token?) = try list.answer(request.id, now: now) else { return XCTFail("no token") }
        XCTAssertEqual(client.scopes, [.items, .transcripts], "only what it asked for")
        XCTAssertEqual(list.client(token: token)?.name, "Secondbrain")
        XCTAssertFalse(try allFiles().contains(token))
        XCTAssertEqual(try list.answer(request.id, now: now), .unknown)
        XCTAssertEqual(list.all.count, 1)
    }

    func testDeniedAndTooLate() throws {
        let list = clients()
        let first = try list.ask(name: "A", scopes: [], now: now)
        XCTAssertTrue(list.decide(first.id, allow: nil, now: now))
        XCTAssertEqual(try list.answer(first.id, now: now), .denied)
        XCTAssertFalse(list.decide(first.id, allow: [], now: now), "a decision stays")
        let second = try list.ask(name: "A", scopes: [], now: now)
        XCTAssertNotNil(list.pending(now: now + 599))
        XCTAssertNil(list.pending(now: now + 600))
        XCTAssertFalse(list.decide(second.id, allow: [], now: now + 600))
        XCTAssertEqual(try list.answer(second.id, now: now + 600), .unknown)
        XCTAssertTrue(list.all.isEmpty)
    }

    func testOneRequestWaits() throws {
        let list = clients()
        let first = try list.ask(name: "A", scopes: [], now: now)
        XCTAssertThrowsError(try list.ask(name: "B", scopes: [], now: now + 1)) { XCTAssertEqual($0 as? GatewayClients.Problem, .anotherWaits) }
        // The same app started again and does not know its request any more.
        let again = try list.ask(name: "A", scopes: [], now: now + 2)
        XCTAssertNotEqual(again.id, first.id)
        XCTAssertFalse(list.decide(first.id, allow: [], now: now + 3))
        XCTAssertEqual(list.pending(now: now + 3), again)
        XCTAssertNoThrow(try list.ask(name: "B", scopes: [], now: now + 700))
    }

    func testMoreScopesKeepTheClientAndItsToken() throws {
        let list = clients()
        let (client, token) = try list.add(name: "Notes", scopes: [.transcripts, .notes], now: now)
        let request = try list.ask(name: "Another name", scopes: [.media, .notes], token: token, now: now)
        XCTAssertEqual(request.name, "Notes", "the name that the owner knows")
        XCTAssertEqual(request.client, client.id)
        XCTAssertTrue(list.decide(request.id, allow: [.media], now: now))
        guard case .allowed(let changed, nil) = try list.answer(request.id, now: now) else { return XCTFail("a new token") }
        XCTAssertEqual(changed.id, client.id)
        XCTAssertEqual(changed.scopes, [.items, .transcripts, .media], "the owner did not select the notes again")
        XCTAssertEqual(list.client(token: token)?.scopes, changed.scopes)
        // Removed while its request waited.
        let next = try list.ask(name: "", scopes: [.notes], token: token, now: now)
        try list.remove(client.id)
        _ = list.decide(next.id, allow: [.notes], now: now)
        XCTAssertEqual(try list.answer(next.id, now: now), .unknown)
        XCTAssertThrowsError(try list.ask(name: "Notes", scopes: [], token: token, now: now)) { XCTAssertEqual($0 as? GatewayClients.Problem, .wrongToken) }
    }

    func testNames() throws {
        XCTAssertEqual(GatewayClients.clean(" Second\n\u{202E}brain\u{0} \t app "), "Second brain app")
        XCTAssertEqual(GatewayClients.clean(String(repeating: "a", count: 200)).count, 60)
        XCTAssertThrowsError(try clients().ask(name: " \u{200B}\n", scopes: [], now: now)) { XCTAssertEqual($0 as? GatewayClients.Problem, .noName) }
    }

    func testADamagedFileGivesNoAccessAndStays() throws {
        let (_, token) = try clients().add(name: "Notes", scopes: [], now: now)
        let damaged = Data("{\"version\":1,\"clients\":[".utf8)
        try damaged.write(to: file)
        let list = clients()
        XCTAssertTrue(list.isDamaged)
        XCTAssertNil(list.client(token: token))
        XCTAssertThrowsError(try list.add(name: "B", scopes: [], now: now)) { XCTAssertEqual($0 as? GatewayClients.Problem, .damaged) }
        XCTAssertThrowsError(try list.ask(name: "B", scopes: [], now: now))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        try list.startAgain(now: now)
        XCTAssertFalse(list.isDamaged)
        XCTAssertNoThrow(try list.add(name: "B", scopes: [], now: now))
        let kept = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("damaged") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [damaged])
    }

    func testWhoReadAnItemAndGotTheRequest() async throws {
        let list = clients(), item = UUID(), other = UUID()
        let app = try list.add(name: "App", scopes: [], now: now).0, chat = try list.add(name: "Chat", scopes: [], now: now).0
        let gone = try list.add(name: "Gone", scopes: [], now: now).0
        var ledger = GatewayLedger()
        func look(_ shared: [UUID]) {
            let items = shared.map { GatewayItem.make(LibraryRecording(id: $0, title: "a", source: .imported), owner: OwnerProfile(), mergedFrom: [], pendantDeviceID: nil, macDeviceID: "m", now: now) }
            _ = ledger.look(at: items, ends: [:], now: now)
        }
        look([item, other])
        let reads = GatewayReads(root: root)
        try await reads.came(nil, client: app)
        for client in [app, chat, gone] { try await reads.note([item], by: client, at: now) }
        try list.remove(gone.id)
        let first = try ledger.page(after: nil, limit: 9, devices: false).cursor
        try await reads.came(first, client: app)
        look([other])

        func readers(_ reads: GatewayReads, _ id: UUID) async -> [String: GatewayReader.Request] {
            await Dictionary(uniqueKeysWithValues: reads.readers(of: id, ledger: ledger, clients: list.all).map { ($0.name, $0.request) })
        }
        var found = await readers(reads, item)
        XCTAssertEqual(found, ["App": .notYet, "Chat": .cannot, "Gone": .cannot])
        try await reads.came(try ledger.page(after: first, limit: 9, devices: false).cursor, client: app)
        found = await readers(GatewayReads(root: root), item)
        XCTAssertEqual(found, ["App": .got, "Chat": .cannot, "Gone": .cannot], "it is saved")
        found = await readers(reads, other)
        XCTAssertEqual(found, [:])
        let at = await reads.readers(of: item, ledger: ledger, clients: list.all).map(\.at)
        XCTAssertEqual(at, [now, now, now])

        // The row file was lost. The private item is not in the new one.
        ledger = GatewayLedger()
        look([other])
        found = await readers(reads, item)
        XCTAssertEqual(found["App"], .notYet)
        try await reads.came(GatewayCursor(epoch: ledger.epoch, number: 1, start: 1), client: app)
        found = await readers(reads, item)
        XCTAssertEqual(found["App"], .notYet, "it still reads the new list")
        try await reads.came(try ledger.page(after: nil, limit: 9, devices: false).cursor, client: app)
        found = await readers(reads, item)
        XCTAssertEqual(found["App"], .got)
        XCTAssertFalse(try allFiles().contains("\"title\""))
    }
}

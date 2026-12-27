import Domain
import Foundation
import XCTest
@testable import PendantKit

final class GatewayLedgerTests: XCTestCase {
    private var ledger = GatewayLedger()
    private var now = Date(timeIntervalSince1970: 1_798_000_000)
    private let ids = (0..<6).map { _ in UUID() }
    private var milliseconds: Int64 { Int64(now.timeIntervalSince1970 * 1_000) }

    private func item(_ n: Int, _ title: String = "a", text: String? = "t", state: LibraryProcessingState = .ready) -> GatewayItem {
        let line = TranscriptSegment(id: ids[n], startTime: 0, endTime: 1, text: text ?? "")
        let recording = LibraryRecording(id: ids[n], title: title, source: .imported, startedAt: .distantPast, createdAt: .distantPast,
                                         processingState: text == nil && state == .ready ? .captured : state, transcriptSegments: [line])
        return .make(recording, owner: OwnerProfile(), mergedFrom: [], pendantDeviceID: nil, macDeviceID: "mac", now: now)
    }

    @discardableResult
    private func look(_ items: [GatewayItem], ends: [Int: Int] = [:]) -> Bool {
        now += 60
        return ledger.look(at: items, ends: Dictionary(uniqueKeysWithValues: ends.map { (ids[$0.key], ids[$0.value]) }), now: now)
    }

    private func page(_ after: GatewayCursor? = nil, limit: Int = 100, devices: Bool = false) throws -> GatewayPage {
        try ledger.page(after: after, limit: limit, devices: devices)
    }

    private func shown(_ page: GatewayPage) -> [String] {
        page.changes.map { change in
            "\(change.type.rawValue) \(ids.firstIndex { $0.uuidString == change.id }.map(String.init) ?? change.id)"
                + (change.into.map { " > \(ids.firstIndex(of: $0)!)" } ?? "")
        }
    }

    func testEachTypeOfChange() throws {
        look([item(0, text: nil), item(1)])
        var last = try page()
        XCTAssertEqual(Set(shown(last)), ["item.stored 0", "item.transcribed 1"])
        XCTAssertFalse(last.more)
        func next(_ items: [GatewayItem], ends: [Int: Int] = [:]) throws -> [String] {
            look(items, ends: ends)
            last = try page(last.cursor)
            return shown(last)
        }
        XCTAssertEqual(try next([item(0), item(1)]), ["item.transcribed 0"])
        XCTAssertEqual(try next([item(0, "b"), item(1)]), ["item.updated 0"])
        XCTAssertEqual(try next([item(0, "b", text: "new"), item(1)]), ["item.transcribed 0"])
        XCTAssertEqual(try next([item(0, "b", text: nil), item(1)]), ["item.stored 0"], "the text changes now")
        XCTAssertEqual(try next([item(0, "b", state: .failed), item(1)]), ["item.updated 0"])
        XCTAssertEqual(try next([item(1)], ends: [0: 1]), ["item.merged 0 > 1"])
        XCTAssertEqual(try next([]).sorted(), ["item.removed 0", "item.removed 1"], "the merged one has no home any more")
        XCTAssertEqual(try next([]), [])
    }

    func testTheSameLibraryGivesNothingNew() throws {
        XCTAssertTrue(look([item(0), item(1)]))
        let before = ledger
        XCTAssertFalse(look([item(1), item(0)]))
        XCTAssertEqual(ledger, before)
        let again = try JSONDecoder().decode(GatewayLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertEqual(again, ledger)
    }

    func testAClientGetsTheLastStateOfEachItemOneTime() throws {
        look([item(0), item(1), item(2)])
        let cursor = try page().cursor
        for title in ["b", "c", "d"] { look([item(0, title), item(1), item(2)]) }
        look([item(0, "d"), item(2)])
        XCTAssertEqual(shown(try page(cursor)), ["item.updated 0", "item.removed 1"])
        XCTAssertEqual(try page(cursor).changes[0].changedAt, now.addingTimeInterval(-60))
        XCTAssertEqual(Set(shown(try page())), ["item.updated 0", "item.transcribed 2"], "without a cursor: the live ones, and no old removal")
    }

    func testRevisionsGetHigher() throws {
        look([item(0)])
        let first = try XCTUnwrap(ledger.row(ids[0])).revision
        XCTAssertEqual(first, milliseconds)
        now -= 100_000 // the clock was wrong
        look([item(0, "b")])
        XCTAssertEqual(ledger.row(ids[0])?.revision, first + 1)
        now += 200_000
        look([])
        XCTAssertEqual(ledger.row(ids[0])?.revision, milliseconds)
        ledger = GatewayLedger() // the file was lost
        look([item(0)])
        XCTAssertGreaterThan(try XCTUnwrap(ledger.row(ids[0])).revision, first + 1)
    }

    func testPrivateAndBack() throws {
        look([item(0)])
        let first = try page()
        look([])
        let gone = try page(first.cursor)
        XCTAssertEqual(shown(gone), ["item.removed 0"])
        look([item(0)])
        let back = try page(gone.cursor)
        XCTAssertEqual(shown(back), ["item.transcribed 0"])
        XCTAssertGreaterThan(try XCTUnwrap(back.changes[0].revision), try XCTUnwrap(first.changes[0].revision))
    }

    func testWhatWasNeverSharedDoesNotShow() throws {
        look([item(0)], ends: [3: 0, 4: 5])
        XCTAssertEqual(shown(try page()), ["item.transcribed 0"])
        XCTAssertNil(ledger.row(ids[3]))
    }

    func testMerges() throws {
        look([item(0), item(1), item(2), item(3)])
        var cursor = try page().cursor
        func next(_ items: [GatewayItem], ends: [Int: Int]) throws -> Set<String> {
            look(items, ends: ends)
            let made = try page(cursor)
            cursor = made.cursor
            return Set(shown(made))
        }
        XCTAssertEqual(try next([item(0), item(1), item(3)], ends: [2: 1]), ["item.merged 2 > 1"])
        XCTAssertEqual(try next([item(0), item(3)], ends: [2: 0, 1: 0]), ["item.merged 1 > 0", "item.merged 2 > 0"], "both follow the chain")
        // 0 is Private now.
        XCTAssertEqual(try next([item(3)], ends: [2: 0, 1: 0]), ["item.removed 0", "item.removed 1", "item.removed 2"])
        XCTAssertEqual(try next([item(0), item(3)], ends: [2: 0, 1: 0]), ["item.transcribed 0"], "a removed one never becomes a merged one")
        XCTAssertEqual(try next([item(0)], ends: [3: 5]), ["item.removed 3"], "merged into a private one")
        XCTAssertEqual(try next([item(0), item(3)], ends: [:]), ["item.transcribed 3"], "a merge that was undone")
    }

    /// Review focus 5 of the plan.
    func testChangesWhileAClientReadsTheFirstListInPages() throws {
        look([item(0), item(1), item(2), item(3)])
        look([item(0), item(1), item(2)]) // 3 goes before the list starts
        var copy: Set<String> = []
        var cursor: GatewayCursor?
        func read(_ limit: Int = 1) throws -> Bool {
            let made = try page(cursor, limit: limit)
            cursor = try XCTUnwrap(GatewayCursor(made.cursor.text), "as a client sends it")
            for change in made.changes {
                XCTAssertNotEqual(change.id, ids[3].uuidString, "an old removal")
                if change.type == .itemRemoved { copy.remove(change.id) } else { copy.insert(change.id) }
            }
            return made.more
        }
        XCTAssertTrue(try read())
        let first = try XCTUnwrap(copy.first)
        let others = [0, 1, 2].filter { ids[$0].uuidString != first }
        look(others.map { item($0) } + [item(4)]) // the one it has goes, and a new one comes
        look([item(others[0], "changed"), item(others[1]), item(4)])
        while try read() {}
        XCTAssertEqual(copy, Set([others[0], others[1], 4].map { ids[$0].uuidString }))
        look([item(others[1]), item(4)])
        XCTAssertFalse(try read(10))
        XCTAssertEqual(copy, Set([others[1], 4].map { ids[$0].uuidString }))
    }

    func testACursorOfAnotherFileIsNotKnown() throws {
        look([item(0)])
        let cursor = try page().cursor
        XCTAssertEqual(GatewayCursor(cursor.text), cursor)
        ledger = GatewayLedger()
        look([item(0)])
        XCTAssertThrowsError(try page(cursor)) { XCTAssertEqual($0 as? GatewayLedger.Problem, .unknownCursor) }
        // An old copy of the file came back.
        let old = ledger
        look([item(0, "b")])
        let later = try page().cursor
        ledger = old
        XCTAssertThrowsError(try page(later))
        for text in ["", "a", "a.b", "a.-1", "a.1.2.3", "a.1.-2", ".1"] { XCTAssertNil(GatewayCursor(text), text) }
    }

    func testDevices() throws {
        look([item(0)])
        var cursor = try page(devices: true).cursor
        func next(_ connected: Bool?, contact: Date?, name: String = "Pendant", seconds: TimeInterval = 60) throws -> [String] {
            now += seconds
            _ = ledger.note([GatewayDevice(id: "p", kind: "pendant", name: name, connected: connected, lastContact: contact)], now: now)
            let made = try page(cursor, devices: true)
            cursor = made.cursor
            return shown(made)
        }
        let contact = now
        XCTAssertEqual(try next(nil, contact: contact), ["device.updated p"])
        XCTAssertEqual(try next(nil, contact: contact), [])
        XCTAssertEqual(try next(nil, contact: contact + 60), [], "less than 10 minutes after the last one")
        XCTAssertEqual(try next(nil, contact: contact + 60, seconds: 600), ["device.updated p"], "it comes later")
        XCTAssertEqual(try next(true, contact: contact + 60), ["device.connected p"])
        XCTAssertEqual(try next(false, contact: contact + 60), ["device.disconnected p"])
        XCTAssertEqual(try next(nil, contact: contact + 60), ["device.updated p"])
        XCTAssertEqual(try next(nil, contact: contact + 60, name: "Mine"), ["device.updated p"])
        XCTAssertNil(try page(devices: true).changes.first { $0.id == "p" }?.revision)
        XCTAssertEqual(shown(try page()), ["item.transcribed 0"], "not without the scope")
    }
}

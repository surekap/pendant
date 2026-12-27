import Foundation
import XCTest
@testable import PendantKit

/// The loop of a read, as the client runs it, with a fake pendant and a fake clock. And the state that belongs to a connection.
@MainActor
final class ReadLoopTests: XCTestCase {
    private var root: URL!
    private var vault: PendantPageIngestor!
    private var link = ConnectionRead<String>()
    private var clock = 0.0
    private var told: [PendantCheckpoint] = []

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("read-loop")
        vault = try PendantPageIngestor(rootURL: root)
        (clock, told) = (0, [])
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private final class FakePendant: FreeingLink {
        var isOpen = true, isWritten = true
        var status: (time: Double, status: PendantDeviceStatus)?
        var held: [Int]
        var sent: [Int] = []
        var onAsk: () -> Void = {}
        init(_ held: ClosedRange<Int>) { self.held = Array(held) }
        func askStatus() -> Bool {
            onAsk()
            status = (ProcessInfo.processInfo.systemUptime + 0.000_001,
                      PendantDeviceStatus(totalPages: 10_000, freePages: 10_000 - held.count, oldestFlashPage: held.first, newestFlashPage: held.last.map { $0 + 1 }))
            return true
        }
        func sendDelete(through index: UInt32) -> Bool {
            sent.append(Int(index))
            held.removeAll { $0 <= Int(index) }
            return true
        }
    }

    /// Pages 5 to 60, and one page is lost.
    private func arrive(lost: Int = 31) async throws {
        link.begin(with: "pendant")
        link.startSync()
        link.read.begin(countsForFreeing: true)
        link.read.noteStatus(usedPages: 56, range: 5...60, at: 0)
        for index in 5...60 where index != lost {
            var buffer = Data(), message = Data()
            for (field, value) in [(2, 1), (3, 1), (4, index), (5, index)] { ProtobufWire.appendVarintField(UInt64(field), value: UInt64(value), to: &buffer) }
            ProtobufWire.appendBytesField(6, value: PageFixtures.silentPage(timestamp: UInt64(1_000 + index)), to: &buffer)
            ProtobufWire.appendBytesField(2, value: buffer, to: &message)
            let page = try await vault.ingest(message, deviceID: "dev")
            link.read.stored(try XCTUnwrap(page), at: 13)
        }
    }

    private func loop(_ pendant: FakePendant, _ request: ReadRequest, counts: Bool = true) -> ReadLoop {
        ReadLoop(link: pendant, vault: vault, request: request, countsForFreeing: counts, read: { self.link.read }, change: { $0(&self.link.read) },
                 elapsed: { self.clock }, received: { (55, false, 0) },
                 checkpointEnded: { checkpoint, _ in self.told.append(checkpoint) }, wait: { self.clock += 1 }, statusWait: 0.2, resultWait: 0.3)
    }

    private func sync(checkpoints: (@MainActor () -> Bool)?) -> ReadRequest {
        .sync(freeAfterSync: { true }, mayFree: { _, _ in true }, checkpoints: checkpoints)
    }

    func testTheLoopFreesPagesAndThenWaitsAgainForTheMissingOne() async throws {
        try await arrive()
        clock = 15
        let pendant = FakePendant(5...60)
        // The pendant sends nothing for ten seconds while it works on the command.
        pendant.onAsk = { if self.clock < 25 { self.clock = 25 } }
        let end = await loop(pendant, sync { true }).run()
        XCTAssertEqual(pendant.sent, [30])
        XCTAssertEqual(end.run?.freed, 26)
        XCTAssertEqual(told.map(\.outcome), ["exact"])
        XCTAssertEqual(end.finish, .idle)
        XCTAssertEqual(clock, 30, "five seconds after the checkpoint")
    }

    func testTheLoopAsksTheAppBeforeEachCheckpoint() async throws {
        for (name, request, counts) in [("the app says no", sync { false }, true), ("a sync without checkpoints", sync(checkpoints: nil), true),
                                        ("a read after a plan", sync { true }, false)] {
            try await arrive()
            clock = 15
            let pendant = FakePendant(5...60)
            let end = await loop(pendant, request, counts: counts).run()
            XCTAssertEqual(pendant.sent, [], name)
            XCTAssertEqual(end.finish, .idle, name)
        }
    }

    func testTheLoopEndsWithTheLink() async throws {
        try await arrive()
        let pendant = FakePendant(5...60)
        pendant.isOpen = false
        let end = await loop(pendant, sync { true }).run()
        XCTAssertNil(end.finish)
        XCTAssertEqual(pendant.sent, [])
    }

    func testATestDuringAReadFreesItsPagesOnlyAndNothingAtTheEnd() async throws {
        let request = ReadRequest.test(duringReadPages: 5) { _, _ in true }
        XCTAssertFalse(request.atEnd.isWanted())
        XCTAssertTrue(request.needsWholeRead)
        XCTAssertFalse(sync { true }.needsWholeRead)
        try await arrive()
        clock = 15
        let few = FakePendant(5...60)
        _ = await loop(few, request).run()
        XCTAssertEqual(few.sent, [], "page 31 is lost, so 40 pages did not arrive in order")
        try await arrive(lost: 59)
        clock = 15
        let enough = FakePendant(5...60)
        let end = await loop(enough, request).run()
        XCTAssertEqual(enough.sent, [9])
        XCTAssertEqual(end.run?.testPassed, false, "the next 40 pages did not come")
    }

    func testATestOfTheEndHasNoCheckpoints() {
        let request = ReadRequest.test(through: 9) { _, _ in true }
        XCTAssertNil(request.during)
        XCTAssertEqual(request.atEnd.onlyThrough, 9)
        XCTAssertTrue(request.atEnd.isWanted())
    }

    // MARK: A new connection

    func testANewConnectionEndsAllFreeingOfTheReadThatStillRuns() async throws {
        try await arrive()
        clock = 15
        link.end()
        XCTAssertNil(link.peripheral)
        link.begin(with: "pendant")
        XCTAssertEqual(link.peripheral, "pendant")
        let pendant = FakePendant(5...60)
        _ = await loop(pendant, sync { true }).run()
        XCTAssertEqual(pendant.sent, [])
        guard case .skip = link.read.tracker.freeing(within: link.read.coverage) else { return XCTFail("the read of the old connection may free pages") }
        link.startSync()
        try await arrive()
        guard case .free = link.read.tracker.freeing(within: link.read.coverage) else { return XCTFail("a new sync may free pages again") }
    }
}

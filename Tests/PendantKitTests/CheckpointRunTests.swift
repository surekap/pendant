import Foundation
import XCTest
@testable import PendantKit

/// Pages are freed while the read goes on: a real vault, and a fake pendant that sends pages while the command runs.
@MainActor
final class CheckpointRunTests: XCTestCase {
    private var root: URL!
    private var vault: PendantPageIngestor!
    private var read = PendantRead()
    private var freed: [Int] = []

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("checkpoint")
        vault = try PendantPageIngestor(rootURL: root)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private final class FakePendant: FreeingLink {
        var isOpen = true, isWritten = true
        var status: (time: Double, status: PendantDeviceStatus)?
        var held: [Int]
        var sent: [Int] = []
        var answers = true, asked = 0
        /// Called just before each answer. Before the command, this is the last moment in which something can change.
        var onAsk: () -> Void = {}
        /// What the delete command does. The normal one frees up to the index.
        var erase: (FakePendant, Int) -> Void = { pendant, index in pendant.held.removeAll { $0 <= index } }
        init(_ held: ClosedRange<Int>) { self.held = Array(held) }

        func askStatus() -> Bool {
            asked += 1
            onAsk()
            guard answers else { return true }
            status = (ProcessInfo.processInfo.systemUptime + 0.000_001,
                      PendantDeviceStatus(totalPages: 10_000, freePages: 10_000 - held.count, oldestFlashPage: held.first, newestFlashPage: held.last.map { $0 + 1 }))
            return true
        }
        func sendDelete(through index: UInt32) -> Bool {
            sent.append(Int(index))
            erase(self, Int(index))
            return true
        }
    }

    // MARK: Made-up pages

    private func begin(_ range: ClosedRange<Int>) {
        read = PendantRead()
        read.begin(countsForFreeing: true)
        read.noteStatus(usedPages: range.count, range: range, at: 0)
        freed = []
    }

    private func ingest(_ index: Int, encrypted: Bool = false) async throws -> PendantPageIngestion {
        var buffer = Data(), message = Data()
        for (field, value) in [(2, 1), (3, 1), (4, index), (5, index)] { ProtobufWire.appendVarintField(UInt64(field), value: UInt64(value), to: &buffer) }
        ProtobufWire.appendBytesField(6, value: PageFixtures.silentPage(timestamp: UInt64(1_000 + index)), to: &buffer)
        ProtobufWire.appendBytesField(2, value: buffer, to: &message)
        let arrived = try await vault.ingest(message, deviceID: "dev")
        let page = try XCTUnwrap(arrived)
        guard encrypted else { return page }
        let audio = FlashPageAudio(pcmOmni: nil, pcmDirectional: nil, pcmBeamforming: nil, codecBeamforming: nil, codecManualBeamforming: nil,
                                   pcmManualBeamforming: nil, didStartRecording: nil, didStopRecording: nil, codecType: nil, numFrames: nil,
                                   degreeArrival: nil, hasEncryptedCodecPayload: true)
        return PendantPageIngestion(result: page.result, storageBuffer: page.storageBuffer,
                                    summary: FlashPageSummary(timestamp: 1, bootUptime: nil, chunks: [FlashPageChunk(timeOffset: nil, audioData: audio)]),
                                    arrivedHash: page.arrivedHash)
    }

    private func arrive(_ pages: ClosedRange<Int>, encrypted: Set<Int> = []) async throws {
        for n in pages { read.stored(try await ingest(n, encrypted: encrypted.contains(n)), at: 1) }
    }

    private func run(_ pendant: FakePendant, _ purpose: CheckpointRun.Purpose = .checkpoints { true }, wanted: @escaping @MainActor () -> Bool = { true },
                     mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool = { _, _ in true }) -> CheckpointRun {
        CheckpointRun(link: pendant, vault: vault, purpose: purpose, isWanted: wanted, mayFree: mayFree, read: { self.read },
                      drop: { self.read.drop(through: $0); self.freed.append($0) }, statusWait: 0.2, resultWait: 0.3)
    }

    private func check(_ step: CheckpointRun.Step?) -> PendantStorageCheck? {
        if case .ran(let check) = step { check } else { nil }
    }

    private func endOfRead(_ pendant: FakePendant) async -> PendantStorageCheck {
        await FreeingRun(link: pendant, vault: vault, stop: vault.freeingStop, coverage: read.coverage, pages: read.pages, tracker: { self.read.tracker },
                         request: FreeingRequest(isWanted: { true }, mayFree: { _, _ in true }, onlyThrough: nil, atMost: nil), statusWait: 0.2, resultWait: 0.3).run()
    }

    // MARK: Checkpoints

    func testTwoCheckpointsFreeEachPageOneTime() async throws {
        begin(5...100)
        let pendant = FakePendant(5...100)
        var run = run(pendant)
        try await arrive(5...24)
        let early = await run.step(at: 14)
        XCTAssertNil(early)
        // Pages 25 to 44 arrive while the pendant works on the command.
        pendant.erase = { pendant, index in
            pendant.held.removeAll { $0 <= index }
            guard index == 24 else { return }
            pendant.isWritten = false
            Task { try await self.arrive(25...44); pendant.isWritten = true }
        }
        let first = check(await run.step(at: 15))
        XCTAssertEqual(first?.outcome, .exact)
        XCTAssertEqual(read.coverage.range, 25...100)
        let second = check(await run.step(at: 30))
        XCTAssertEqual(second?.outcome, .exact)
        XCTAssertEqual(second?.requestedCount, 20)
        XCTAssertEqual(pendant.sent, [24, 44])
        XCTAssertEqual(freed, [24, 44])
        XCTAssertEqual(run.freed, 40)
        XCTAssertEqual(read.coverage.range, 45...100)
        XCTAssertFalse(vault.freeingStop.isSet)

        // The end of the read is judged as before.
        try await arrive(45...100)
        XCTAssertEqual(read.finish(pagesReceived: 96, elapsed: 40, isIdle: false, unhandled: 0), .caughtUp)
        let end = await endOfRead(pendant)
        XCTAssertEqual(end.outcome, .exact)
        XCTAssertEqual(pendant.held, [100])
    }

    func testAnUnclearOrWrongResultEndsTheCheckpoints() async throws {
        let results: [(FreeingOutcome, (FakePendant, Int) -> Void)] = [
            (.unknown, { pendant, _ in pendant.answers = false }),
            (.unknown, { _, _ in }),
            (.wrong, { pendant, index in pendant.held.removeAll { $0 <= index + 3 } }),
        ]
        for (outcome, erase) in results {
            vault.freeingStop.clear()
            begin(5...100)
            let pendant = FakePendant(5...100)
            pendant.erase = erase
            var run = run(pendant)
            try await arrive(5...30)
            let first = check(await run.step(at: 15))
            XCTAssertEqual(first?.outcome, outcome)
            XCTAssertEqual(freed, [])
            XCTAssertEqual(read.coverage.range, 5...100)
            XCTAssertTrue(vault.freeingStop.isSet)
            try await arrive(31...60)
            for time in [30.0, 45, 60] {
                let next = await run.step(at: time)
                XCTAssertNil(next)
            }
            XCTAssertEqual(pendant.sent, [30])
        }
    }

    func testALostLinkIsSettledAtTheStartOfTheNextRead() async throws {
        begin(5...100)
        let pendant = FakePendant(5...100)
        pendant.erase = { pendant, index in pendant.held.removeAll { $0 <= index }; pendant.isOpen = false }
        var lost = run(pendant)
        try await arrive(5...30)
        let result = check(await lost.step(at: 15))
        XCTAssertEqual(result?.outcome, .unknown)
        XCTAssertEqual(freed, [])
        let closed = await lost.step(at: 30)
        XCTAssertNil(closed)

        // The app says no to checkpoints while the note is there, so the note must not wait for one.
        pendant.isOpen = true
        pendant.erase = { pendant, index in pendant.held.removeAll { $0 <= index } }
        begin(31...100)
        let stop = vault.freeingStop
        var next = run(pendant, .checkpoints { !stop.isSet })
        guard case .settled(.exact) = await next.step(at: 0) else { return XCTFail("not settled") }
        XCTAssertFalse(stop.isSet)
        try await arrive(31...60)
        let second = check(await next.step(at: 15))
        XCTAssertEqual(second?.outcome, .exact)
        XCTAssertEqual(pendant.sent, [30, 60])
    }

    func testANoteThatCannotBeSettledStopsTheRead() async throws {
        begin(5...100)
        let pendant = FakePendant(5...100)
        // The command never reached the pendant: its oldest page is still there.
        try vault.freeingStop.save(FreeingStop.Sent(through: 30, pages: 26, oldest: 5, newest: 100, used: 96, total: 10_000))
        var run = run(pendant)
        try await arrive(5...60)
        var tries = 0
        for time in stride(from: 0.0, to: 200, by: 5) { if await run.step(at: time) != nil { tries += 1 } }
        XCTAssertEqual(tries, CheckpointRun.settleTries)
        XCTAssertEqual(pendant.sent, [])
        XCTAssertTrue(vault.freeingStop.isSet)
    }

    func testAKnownWrongResultIsNeverAskedAgain() async throws {
        begin(5...100)
        let pendant = FakePendant(31...100)
        try vault.freeingStop.save(FreeingStop.Sent(outcome: .wrong, through: 30, pages: 26, oldest: 5, newest: 100, used: 96, total: 10_000))
        var run = run(pendant)
        guard case .settled(.wrong) = await run.step(at: 0) else { return XCTFail("the note says wrong") }
        XCTAssertTrue(vault.freeingStop.isSet)
        let next = await run.step(at: 15)
        XCTAssertNil(next)
    }

    /// The link was lost after the command, and the pendant freed three pages too many.
    private func cutWithAWrongResult() async throws -> FakePendant {
        begin(5...100)
        try vault.freeingStop.save(FreeingStop.Sent(through: 30, pages: 26, oldest: 5, newest: 100, used: 96, total: 10_000))
        begin(34...100)
        try await arrive(34...60)
        return FakePendant(34...100)
    }

    func testAWrongResultThatIsSeenLaterIsToldAsWrong() async throws {
        let pendant = try await cutWithAWrongResult()
        var run = run(pendant)
        let first = await run.step(at: 0), step = try XCTUnwrap(first)
        guard case .settled(.wrong) = step else { return XCTFail("not told as wrong") }
        XCTAssertEqual(PendantCheckpoint(step, seconds: 1).outcome, "wrong")
        XCTAssertEqual(vault.freeingStop.sent?.outcome, .wrong, "also after a new start of the app")
        let next = await run.step(at: 20)
        XCTAssertNil(next)
        XCTAssertEqual(pendant.sent, [])
    }

    func testAWrongResultThatIsSeenAtTheEndOfAReadIsToldAsWrong() async throws {
        let pendant = try await cutWithAWrongResult()
        for _ in 0..<2 { // the second time, the note itself says it
            let end = await endOfRead(pendant)
            XCTAssertEqual(end.skippedReason, FreeingRun.stopped)
            XCTAssertTrue(end.sawWrongResult)
            XCTAssertEqual(pendant.sent, [])
            XCTAssertEqual(vault.freeingStop.sent?.outcome, .wrong)
        }
    }

    /// The switches are off before a test, so no read looked at the result before.
    func testATestAfterACutCommandTellsThatItsResultWasWrong() async throws {
        let pendant = try await cutWithAWrongResult()
        let check = await FreeingRun(link: pendant, vault: vault, stop: vault.freeingStop, coverage: read.coverage, pages: read.pages, tracker: { self.read.tracker },
                                     request: FreeingRequest(isWanted: { true }, mayFree: { _, _ in true }, onlyThrough: 38, atMost: nil), statusWait: 0.2, resultWait: 0.3).run()
        XCTAssertEqual(check.outcome, .exact)
        XCTAssertTrue(check.sawWrongResult, "the test went well, but the command before it did not")
        XCTAssertFalse(vault.freeingStop.isSet)
    }

    func testAnUnknownResultIsNotToldAsWrong() async throws {
        begin(5...100)
        try await arrive(5...60)
        try vault.freeingStop.save(FreeingStop.Sent(through: 30, pages: 26, oldest: 5, newest: 100, used: 96, total: 10_000))
        let pendant = FakePendant(5...100)
        let end = await endOfRead(pendant)
        XCTAssertFalse(end.sawWrongResult)
        XCTAssertEqual(vault.freeingStop.sent?.outcome, .unknown)
        var run = run(pendant)
        let first = await run.step(at: 0), step = try XCTUnwrap(first)
        XCTAssertEqual(PendantCheckpoint(step, seconds: 1).outcome, FreeingRun.stopped)
    }

    func testADamagedFileStopsTheCheckpointBeforeIt() async throws {
        begin(5...100)
        let pendant = FakePendant(5...100)
        try await arrive(5...60)
        try Data("x".utf8).write(to: root.appendingPathComponent("raw-pages/dev/1/1/40-40.raw"))
        var run = run(pendant)
        _ = await run.step(at: 15)
        XCTAssertEqual(pendant.sent, [39])
        XCTAssertEqual(freed, [39])
        let next = check(await run.step(at: 30))
        XCTAssertEqual(next?.stop?.index, 40)
        XCTAssertEqual(pendant.sent, [39])
    }

    func testAnEncryptedPageDuringTheCommandStaysForTheWholeRead() async throws {
        begin(5...100)
        let pendant = FakePendant(5...100)
        try await arrive(5...30)
        pendant.erase = { pendant, index in
            pendant.held.removeAll { $0 <= index }
            guard index == 30 else { return }
            pendant.isWritten = false
            Task { try await self.arrive(31...40, encrypted: [35]); pendant.isWritten = true }
        }
        var run = run(pendant)
        _ = await run.step(at: 15)
        try await arrive(41...100)
        for time in [30.0, 45] { _ = await run.step(at: time) }
        XCTAssertEqual(pendant.sent, [30], "only 4 pages before the encrypted one are left")
        _ = await endOfRead(pendant)
        XCTAssertEqual(pendant.sent, [30, 34])
        XCTAssertEqual(pendant.held.first, 35)
    }

    func testTheOldestPagesAgainEndTheCheckpoints() async throws {
        begin(5...100)
        let pendant = FakePendant(5...100)
        var run = run(pendant)
        try await arrive(5...30)
        _ = await run.step(at: 15)
        XCTAssertEqual(pendant.sent, [30])
        try await arrive(5...5)
        try await arrive(31...100)
        for time in [30.0, 45] {
            let next = await run.step(at: time)
            XCTAssertNil(next)
        }
        _ = await endOfRead(pendant)
        XCTAssertEqual(pendant.sent, [30])
    }

    /// Everything that can change while the checkpoint waits for the disk or for the pendant, before the command goes out.
    func testWhatHappensJustBeforeTheCommandCanStopIt() async throws {
        var wanted = true, allowed = true
        let again = try await ingest(5), pages = try await [ingest(31), ingest(33), ingest(32)]
        let changes: [(String, (FakePendant) -> Void)] = [
            ("the oldest page again", { _ in self.read.stored(again, at: 2) }),
            ("pages out of order", { _ in pages.forEach { self.read.stored($0, at: 2) } }),
            ("data that cannot be read", { _ in self.read.unreadableData() }),
            ("a new connection", { _ in self.read.forbidFreeing("a new connection began") }),
            ("the link is lost", { $0.isOpen = false }),
            ("the switch is off", { _ in wanted = false }),
            ("checkpoints are off", { _ in allowed = false }),
            ("the pendant began again", { $0.held = [0, 1, 2] }),
        ]
        for (name, change) in changes {
            (wanted, allowed) = (true, true)
            begin(5...100)
            try await arrive(5...30)
            let pendant = FakePendant(5...100)
            pendant.onAsk = { change(pendant) }
            var run = run(pendant, .checkpoints { allowed }, wanted: { wanted })
            let result = check(await run.step(at: 15))
            XCTAssertNotNil(result?.skippedReason, name)
            XCTAssertEqual(pendant.sent, [], name)
            XCTAssertFalse(vault.freeingStop.isSet, name)
        }
    }

    func testAnEncryptedPageJustBeforeTheCommandIsNeverIncluded() async throws {
        begin(5...100)
        try await arrive(5...30)
        let encrypted = try await ingest(31, encrypted: true), later = try await ingest(32)
        let pendant = FakePendant(5...100)
        pendant.onAsk = {
            guard pendant.asked == 1 else { return }
            self.read.stored(encrypted, at: 2)
            self.read.stored(later, at: 2)
        }
        var run = run(pendant)
        _ = await run.step(at: 15)
        XCTAssertEqual(pendant.sent, [30])
        for time in [30.0, 45] { _ = await run.step(at: time) }
        XCTAssertEqual(pendant.sent, [30])
    }

    func testWithoutPermissionNoCommandIsSent() async throws {
        begin(5...100)
        try await arrive(5...60)
        let off = FakePendant(5...100), unwanted = FakePendant(5...100), unconfirmed = FakePendant(5...100)
        var runs = [run(off, .checkpoints { false }), run(unwanted, wanted: { false }), run(unconfirmed) { _, _ in false }]
        for index in runs.indices {
            for time in [15.0, 30] {
                let step = await runs[index].step(at: time)
                XCTAssertNil(step)
            }
        }
        XCTAssertEqual(off.sent + unwanted.sent + unconfirmed.sent, [])
        XCTAssertEqual(unconfirmed.asked, 0, "the read goes on undisturbed")
    }

    // MARK: The test on the real pendant

    private func test(_ pendant: FakePendant, mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool = { _, _ in true }) -> CheckpointRun {
        run(pendant, .test(pages: 5), mayFree: mayFree)
    }

    func testTheTestFreesFivePagesAndLooksAtTheNextForty() async throws {
        begin(5...1_300)
        let pendant = FakePendant(5...1_300)
        var run = test(pendant)
        try await arrive(5...43)
        let early = await run.step(at: 100)
        XCTAssertNil(early, "39 pages")
        try await arrive(44...50)
        _ = await run.step(at: 101)
        XCTAssertEqual(pendant.sent, [9])
        XCTAssertEqual(run.testCheck?.outcome, .exact)
        try await arrive(51...89)
        _ = await run.step(at: 102)
        XCTAssertFalse(run.testPassed)
        try await arrive(90...90)
        run.look()
        XCTAssertTrue(run.testPassed)
        try await arrive(91...200)
        for time in [130.0, 160] { _ = await run.step(at: time) }
        XCTAssertEqual(pendant.sent, [9], "one command")
        XCTAssertTrue(run.testPassed)
    }

    func testTheTestFailsWithAGapOrPagesAgain() async throws {
        for wrong in 0..<4 {
            begin(5...1_300)
            let pendant = FakePendant(5...1_300)
            var run = test(pendant)
            try await arrive(5...50)
            if wrong == 3 { pendant.erase = { _, _ in } }
            _ = await run.step(at: 15)
            switch wrong {
            case 0: try await arrive(52...120) // page 51 is lost
            case 1: try await arrive(10...120) // the pendant begins again
            case 2: read.unreadableData(); try await arrive(51...120)
            default: try await arrive(51...120)
            }
            _ = await run.step(at: 30)
            run.look()
            XCTAssertFalse(run.testPassed, "\(wrong)")
            XCTAssertEqual(pendant.sent, [9])
            vault.freeingStop.clear()
        }
    }

    func testTheTestWaitsUntilTheFirstFortyPagesAreConfirmed() async throws {
        begin(5...1_300)
        let pendant = FakePendant(5...1_300)
        var confirmed = 43
        var run = test(pendant) { page, _ in page.pageIndex <= confirmed }
        try await arrive(5...100)
        _ = await run.step(at: 15)
        XCTAssertEqual(pendant.sent, [])
        confirmed = 44
        _ = await run.step(at: 16)
        XCTAssertEqual(pendant.sent, [9])
    }

    func testTheResultOfTheTestSaysIfItWentAsAsked() {
        var check = PendantStorageCheck(requestedThrough: 9, requestedCount: 5)
        check.outcome = .exact
        XCTAssertTrue(FreeingTestResult(askedThrough: 9, check: check, details: "").wentAsAsked)
        XCTAssertTrue(FreeingTestResult(askedThrough: 9, check: check, details: "", nextPagesArrived: true).wentAsAsked)
        let gap = FreeingTestResult(askedThrough: 9, check: check, details: "", nextPagesArrived: false)
        XCTAssertFalse(gap.wentAsAsked)
        XCTAssertTrue(gap.message.contains("did not arrive in order"))
        check.outcome = .unknown
        XCTAssertFalse(FreeingTestResult(askedThrough: 9, check: check, details: "", nextPagesArrived: true).wentAsAsked)
    }
}

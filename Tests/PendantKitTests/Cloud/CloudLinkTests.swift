import Domain
import Foundation
import XCTest
@testable import PendantKit

/// Both sides, with a false iCloud between them, and the real router with a real page store on the Mac.
final class World: @unchecked Sendable {
    let root: URL, pages: PhonePageStore, cloud: MemoryCloud
    let keys = MemoryKeys(), phoneKeys: MemoryKeys
    let now = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    let delivered = Shared<[CloudDelivery]>([]), bundles = Shared(0), logs = Shared<[String]>([]), liveCalls = Shared(0), notes = Shared<[String]>([])
    let audio = Shared<URL?>(nil), pagesFail = Shared(false), pagesWait = Shared(false)
    /// The iPhone app is busy with an answer or a library.
    let phoneIsBusy = Shared(false)
    /// Runs one time, when the iPhone gets an answer.
    let atFirstAnswer = Shared<(@Sendable () -> Void)?>(nil)
    var macLink: MemoryLink, phoneLink: MemoryLink
    var mac: CloudMacDesk!, phone: CloudPhoneDesk!
    private let limit: Int

    init(limit: Int = CloudLimits.toMac, capacity: Int = 5_000_000_000, sharedKeys: Bool = true) async throws {
        root = try PageFixtures.makeRoot("Cloud")
        pages = try PhonePageStore(libraryFolder: root)
        let now = now
        cloud = MemoryCloud(capacity: capacity) { now.value }
        phoneKeys = sharedKeys ? keys : MemoryKeys()
        self.limit = limit
        (macLink, phoneLink) = (MemoryLink(cloud, reads: .toMac), MemoryLink(cloud, reads: .toPhone))
        try await startMac()
        try await startPhone()
    }

    /// A new start of the Mac app. The link has forgotten what it did not send.
    func startMac() async throws {
        await macLink.forgetAll()
        let handlers = PhoneLinkHandlers(
            hello: { [pages] in HelloAnswer(pendantID: try await pages.pendantID(), macCollects: false) },
            pages: { [pages, bundles, pagesFail, pagesWait] in
                while pagesWait.value { try await Task.sleep(for: .milliseconds(5)) }
                bundles.change { $0 += 1 }
                if pagesFail.value { throw CocoaError(.fileWriteOutOfSpace) }
                return try await pages.store($0).answer
            },
            library: { [root] in try PhoneSnapshot.make(root: root, imported: ImportedPages(folder: root), known: $0) },
            audio: { [audio] _ in audio.value },
            changes: { $0.map { ChangeAnswer(id: $0.id, result: .applied) } },
            log: { [logs] text in logs.change { $0.append(text) } },
            contact: {},
            live: { [liveCalls] in liveCalls.change { $0 += 1 }; return LiveAnswer(taken: $0.chunks.last?.number, stop: false) })
        let desk = try CloudMacDesk(folder: root.appendingPathComponent("cloud-mac"), keys: keys, link: macLink, handlers: handlers, clock: { [now] in now.value },
                                    note: { [notes] text in notes.change { $0.append(text) } })
        mac = desk
        await macLink.start { await desk.handle($0) }
        await desk.start()
    }

    func startPhone() async throws {
        await phoneLink.forgetAll()
        let desk = try CloudPhoneDesk(folder: root.appendingPathComponent("cloud-phone"), keys: phoneKeys, link: phoneLink, limit: limit, clock: { [now] in now.value },
                                      deliver: { [delivered, atFirstAnswer, phoneIsBusy] one in
                                          delivered.change { $0.append(one) }
                                          atFirstAnswer.value?()
                                          atFirstAnswer.value = nil
                                          while phoneIsBusy.value { try? await Task.sleep(for: .milliseconds(2)) }
                                      })
        phone = desk
        await phoneLink.start { await desk.handle($0) }
        await desk.start()
    }

    /// Until nothing moves any more.
    func run() async {
        for _ in 0..<50 {
            await phone.idle()
            await mac.idle()
            let phoneMoved = await phoneLink.sync()
            await phone.idle()
            let macMoved = await macLink.sync()
            await mac.idle()
            if !phoneMoved, !macMoved { return }
        }
        XCTFail("it never gets quiet")
    }

    /// Until all answers wait in iCloud for the iPhone.
    func runUntilTheAnswersWait() async {
        await phone.idle()
        await phoneLink.sync()
        for _ in 0..<3 {
            await macLink.sync()
            await mac.idle()
        }
    }

    func wait(_ seconds: TimeInterval) { now.change { $0 += seconds } }

    var answers: [(name: String, answer: CloudAnswer, times: CloudTimes)] {
        delivered.value.compactMap { if case .answered(let name, let answer, let times) = $0 { (name, answer, times) } else { nil } }
    }
    var failures: [String: CloudSendProblem] {
        var all: [String: CloudSendProblem] = [:]
        for case .failed(let name, let problem) in delivered.value { all[name] = problem }
        return all
    }
    var libraries: [Data] { delivered.value.compactMap { if case .library(let data, _) = $0 { data } else { nil } } }

    func bundle(_ index: Int, size: Int = 400) throws -> (data: Data, page: BundledPage) {
        let data = PageFixtures.flashPage(timestamp: 1_760_000_000_000 + UInt64(index) * 1_500, opus: Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index) }))
        let page = BundledPage(name: "1/2/\(index)-\(index).raw", sha256: PendantPageLedger.sha256Hex(data), data: data)
        return (try PageBundle.encode([page]), page)
    }

    @discardableResult
    func sendBundle(_ index: Int, size: Int = 400) async throws -> BundledPage {
        let (data, page) = try bundle(index, size: size)
        try await phone.send("bundle-\(index)", "POST", "/v1/pages", headers: ["X-SHA256": PendantPageLedger.sha256Hex(data)], body: data)
        return page
    }

    func stored() throws -> Int { try PendantPageLedger(rootURL: root.appendingPathComponent("RawPageVault")).recordCount }
}

private func confirmed(_ answer: CloudAnswer) throws -> [PageAnswer] {
    guard case .data(let data) = answer.body else { return [] }
    return try PhoneLink.decoder.decode(PagesAnswer.self, from: data).pages
}

final class CloudLinkTests: XCTestCase {
    func testABundleGoesToTheMacAndItsHashComesBack() async throws {
        let world = try await World()
        let page = try await world.sendBundle(1)
        XCTAssertTrue(world.answers.isEmpty)
        await world.run()
        let (name, answer, times) = try XCTUnwrap(world.answers.first)
        XCTAssertEqual(name, "bundle-1")
        XCTAssertEqual(answer.status, 200)
        XCTAssertEqual(try confirmed(answer), [PageAnswer(name: page.name, sha256: page.sha256)])
        XCTAssertNotNil(times.landedAt)
        XCTAssertNotNil(times.answeredAt)
        XCTAssertEqual(try world.stored(), 1)
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty, "nothing stays in iCloud")
        let open = await world.phone.open
        XCTAssertTrue(open.isEmpty)
    }

    /// Tailscale and iCloud end at the same store. The order, and a page that came already, change nothing.
    func testTheSamePagesOnBothWaysAtOnce() async throws {
        let world = try await World()
        for index in 0..<10 {
            let page = try await world.sendBundle(index), data = try world.bundle(index).data
            if index < 5 { await world.run() }
            async let direct = world.pages.store(data).answer.pages
            async let other: Void = world.run()
            let answer = try await direct
            await other
            XCTAssertEqual(answer, [PageAnswer(name: page.name, sha256: page.sha256)])
        }
        XCTAssertEqual(world.answers.count, 10)
        for (_, answer, _) in world.answers {
            for page in try confirmed(answer) {
                let index = try XCTUnwrap(page.name.split(separator: "-").last.flatMap { Int($0.dropLast(4)) })
                XCTAssertEqual(page.sha256, try world.bundle(index).page.sha256)
            }
        }
        XCTAssertEqual(try world.stored(), 10, "each page one time")
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.root.appendingPathComponent("RawPageVault/conflicting-pages").path))
    }

    func testICloudAloneConfirmsNothing() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.macLink.set { $0.isOffline = true }
        await world.phoneLink.sync()
        for _ in 0..<48 { // two days without the Mac
            world.wait(3_600)
            await world.phone.look()
        }
        XCTAssertTrue(world.answers.isEmpty)
        XCTAssertTrue(world.failures.isEmpty, "the Mac is away, and that is no error")
        await world.macLink.set { $0.isOffline = false }
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    /// The fault of the test app: the deletion waited 9 minutes, because it was asked for inside the handler.
    func testTheMacStartsTheSendOfADeletionItselfAndNeverInsideTheHandler() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.macLink.sync() // the call comes, and the answer is made
        await world.mac.idle()
        let before = await world.macLink.sends
        await world.macLink.sync() // the answer is in iCloud
        await world.mac.idle()
        let after = await world.macLink.sends, removing = await world.mac.state.removing
        XCTAssertEqual(removing.count, 1)
        XCTAssertGreaterThan(after, before, "a send must start for the deletion, without waiting for the next look")
    }

    /// The crash of 29 December: the app ended at the first send, with seven calls on the disk and one answer that was not sent.
    func testTheMacAppEndsAtItsFirstSend() async throws {
        let world = try await World()
        for index in 0..<7 { try await world.sendBundle(index) }
        await world.phoneLink.sync()
        let mac = world.root.appendingPathComponent("cloud-mac"), then = world.root.appendingPathComponent("cloud-mac-then"), answered = Shared(0)
        world.pagesWait.value = true
        await world.macLink.atNextSend { [bundles = world.bundles] in
            try? FileManager.default.copyItem(at: mac, to: then)
            answered.value = bundles.value
        }
        await world.macLink.sync()
        let calls = await world.mac.state.calls.count
        XCTAssertEqual(calls, 7)
        world.pagesWait.value = false
        await world.mac.idle()
        XCTAssertEqual(answered.value, 1)

        // The disk as it was then, and nothing of the rest.
        try FileManager.default.removeItem(at: mac)
        try FileManager.default.moveItem(at: then, to: mac)
        world.bundles.value = 1
        try await world.startMac()
        await world.run()
        XCTAssertEqual(world.bundles.value, 7, "the call with an answer is not done again")
        XCTAssertEqual(Set(world.answers.map(\.name)).count, 7)
        XCTAssertEqual(world.answers.count, 7)
        XCTAssertTrue(world.answers.allSatisfy { $0.answer.status == 200 })
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)
    }

    func testTheIPhoneAppEndsAtItsFirstAnswer() async throws {
        let world = try await World()
        for index in 0..<3 { try await world.sendBundle(index) }
        await world.runUntilTheAnswersWait()
        let phone = world.root.appendingPathComponent("cloud-phone"), then = world.root.appendingPathComponent("cloud-phone-then")
        world.atFirstAnswer.value = { try? FileManager.default.copyItem(at: phone, to: then) }
        await world.phoneLink.sync()
        await world.phone.idle()
        XCTAssertEqual(world.answers.count, 3)

        try FileManager.default.removeItem(at: phone)
        try FileManager.default.moveItem(at: then, to: phone)
        world.delivered.value = []
        try await world.startPhone()
        // iCloud shows again what the engine had not noted as fetched.
        await world.phoneLink.showAllAgain()
        await world.run()
        XCTAssertEqual(world.answers.count, 3)
        XCTAssertEqual(Set(world.answers.map(\.name)).count, 3, "each one time in this run")
        XCTAssertTrue(world.failures.isEmpty)
        XCTAssertEqual(try world.stored(), 3)
        XCTAssertEqual(world.bundles.value, 3, "the Mac gets nothing a second time")
        let open = await world.phone.open
        XCTAssertTrue(open.isEmpty)
    }

    func testDoubledAndReorderedMessagesGiveOneAnswerEach() async throws {
        let world = try await World()
        await world.macLink.set { ($0.twice, $0.backwards) = (true, true) }
        await world.phoneLink.set { ($0.twice, $0.backwards) = (true, true) }
        for index in 0..<8 { try await world.sendBundle(index) }
        await world.run()
        XCTAssertEqual(world.answers.map(\.name).sorted(), (0..<8).map { "bundle-\($0)" })
        XCTAssertEqual(try world.stored(), 8)
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)
    }

    func testAChangedMessageIsNeverTakenAndIsSentAgainLater() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        let names = await world.cloud.names(.toMac)
        await world.cloud.change(names[0], in: .toMac) { $0[$0.count - 1] ^= 1 }
        await world.run()
        XCTAssertEqual(world.bundles.value, 0)
        XCTAssertTrue(world.answers.isEmpty)
        world.wait(CloudPhoneDesk.checkAfter)
        await world.phone.look()
        XCTAssertTrue(world.failures.isEmpty)
        world.wait(CloudPhoneDesk.lostAfter)
        await world.phone.look()
        XCTAssertEqual(world.failures, ["bundle-1": .lost])
        try await world.sendBundle(1)
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    func testALostAnswerEndsAsLost() async throws {
        let world = try await World()
        await world.macLink.set { $0.loses = true }
        try await world.sendBundle(1)
        await world.run()
        XCTAssertTrue(world.answers.isEmpty)
        world.wait(CloudPhoneDesk.checkAfter)
        await world.phone.look()
        world.wait(CloudPhoneDesk.lostAfter)
        await world.phone.look()
        XCTAssertEqual(world.failures["bundle-1"], .lost)
        let open = await world.phone.open
        XCTAssertTrue(open.isEmpty)
    }

    func testMessagesWithoutTheirFileAreAskedForAgain() async throws {
        let world = try await World()
        await world.macLink.set { $0.withoutFile = true }
        await world.phoneLink.set { $0.withoutFile = true }
        try await world.sendBundle(1)
        await world.run()
        XCTAssertTrue(world.answers.isEmpty)
        await world.mac.look()
        await world.run()
        await world.phone.look()
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    func testBothAppsCanEndAtAnyMoment() async throws {
        for stop in 0..<8 {
            let world = try await World()
            try await world.sendBundle(1)
            for step in 0..<8 {
                if step == stop {
                    try await world.startPhone()
                    try await world.startMac()
                }
                if step.isMultiple(of: 2) { await world.phoneLink.sync(); await world.phone.idle() } else { await world.macLink.sync(); await world.mac.idle() }
            }
            await world.run()
            XCTAssertGreaterThanOrEqual(world.answers.count, 1, "stopped at step \(stop)")
            XCTAssertEqual(try world.stored(), 1)
            let open = await world.phone.open
            XCTAssertTrue(open.isEmpty, "stopped at step \(stop)")
        }
    }

    /// The device never hears of its own saves, and the app ends after each step.
    func testAStopBeforeICloudSaidThatItHasIt() async throws {
        let world = try await World()
        await world.macLink.set { $0.isSilent = true }
        await world.phoneLink.set { $0.isSilent = true }
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        try await world.startPhone()
        await world.macLink.sync()
        await world.mac.idle()
        await world.macLink.sync()
        try await world.startMac()
        await world.macLink.set { $0.isSilent = false }
        await world.phoneLink.set { $0.isSilent = false }
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)
    }

    func testAnErrorOfTheMacIsAnAnswerAndConfirmsNothing() async throws {
        let world = try await World()
        world.pagesFail.value = true
        try await world.sendBundle(1)
        await world.run()
        XCTAssertEqual(world.answers.map(\.answer.status), [503])
        XCTAssertEqual(try world.stored(), 0)
    }

    // MARK: Limits

    func testTheLimitOfTheIPhone() async throws {
        let world = try await World(limit: 300_000)
        await world.phoneLink.set { $0.isOffline = true }
        try await world.sendBundle(1, size: 200_000)
        do {
            try await world.sendBundle(2, size: 200_000)
            XCTFail("above the limit")
        } catch { XCTAssertEqual(error as? CloudSendProblem, .limit) }
        try await world.phone.send("hello", "GET", "/v1/hello") // a question always goes
        await world.phoneLink.set { $0.isOffline = false }
        await world.run()
        XCTAssertEqual(world.answers.count, 2)
        try await world.sendBundle(2, size: 200_000)
        let bytes = await world.phone.bytes
        XCTAssertLessThan(bytes, 300_000)
    }

    func testAFullICloudIsAProblemOfTheCallAndNothingIsLost() async throws {
        let world = try await World(capacity: 1_000)
        try await world.sendBundle(1, size: 5_000)
        await world.run()
        XCTAssertEqual(world.failures, ["bundle-1": .iCloudIsFull])
        await world.cloud.setCapacity(1_000_000)
        try await world.sendBundle(1, size: 5_000)
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    func testTheAnswerTakesTheSpaceOfItsCall() async throws {
        let world = try await World()
        try await world.sendBundle(1, size: 5_000)
        await world.phoneLink.sync()
        let used = await world.cloud.bytes
        await world.cloud.setCapacity(used)
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)
    }

    func testAudioComesInPartsAndATooLargeOneNotAtAll() async throws {
        let world = try await World()
        let file = world.root.appendingPathComponent("sound.m4a")
        let sound = Data((0..<(CloudLimits.part * 2 + 5)).map { UInt8(truncatingIfNeeded: $0 / 7) })
        try sound.write(to: file)
        world.audio.value = file
        try await world.phone.send("audio", "GET", "/v1/audio/\(UUID().uuidString)")
        await world.phoneLink.sync()
        await world.macLink.sync()
        await world.mac.idle()
        await world.macLink.sync()
        let parts = await world.cloud.names(.toPhone)
        XCTAssertEqual(parts.count, 3)
        await world.phoneLink.set { $0.backwards = true }
        let got = Shared<Data?>(nil)
        // The file is there only while it is delivered.
        let desk = try CloudPhoneDesk(folder: world.root.appendingPathComponent("cloud-phone"), keys: world.keys, link: world.phoneLink, clock: { [now = world.now] in now.value }) { one in
            if case .answered(_, let answer, _) = one, case .file(let url) = answer.body { got.value = try? Data(contentsOf: url) }
        }
        world.phone = desk
        await world.phoneLink.start { await desk.handle($0) }
        await world.run()
        XCTAssertEqual(got.value, sound)
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)

        try await world.startPhone()
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(CloudLimits.toPhone) + 1)
        try handle.close()
        try await world.phone.send("audio", "GET", "/v1/audio/\(UUID().uuidString)")
        await world.run()
        XCTAssertEqual(world.answers.last?.answer.status, 413)
    }

    func testLiveAudioAndARequestThatIsTooLargeAreRefused() async throws {
        let world = try await World()
        try await world.phone.send("live", "POST", "/v1/live", body: Data("{}".utf8))
        try await world.phone.send("large", "POST", "/v1/pages", headers: ["X-SHA256": "0"], body: Data(count: PhoneLink.maximumBodyBytes + 1))
        await world.run()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: world.answers.map { ($0.name, $0.answer.status) }), ["live": 404, "large": 413])
        XCTAssertEqual(world.liveCalls.value, 0)
        XCTAssertEqual(world.bundles.value, 0)
    }

    // MARK: Keys

    func testWithoutTheKeyNothingLeavesTheIPhone() async throws {
        let world = try await World(sharedKeys: false)
        do {
            try await world.sendBundle(1)
            XCTFail("no key")
        } catch { XCTAssertEqual(error as? CloudSendProblem, .noKey) }
        try world.phoneKeys.add(XCTUnwrap(world.keys.newest()))
        try await world.sendBundle(1)
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    func testTheMacMakesOneKeyOnly() async throws {
        let world = try await World()
        try await world.startMac()
        XCTAssertEqual(try world.keys.keys().count, 1)
    }

    /// The key of the iPhone is not on the Mac yet: the call waits, and is not thrown away.
    func testAnUnknownKeyWaits() async throws {
        let world = try await World(sharedKeys: false)
        let other = TransferKey.new(at: Date(timeIntervalSince1970: 1))
        try world.phoneKeys.add(other)
        try world.phoneKeys.add(XCTUnwrap(world.keys.newest()))
        let id = UUID(), name = CloudName.call(id)
        let sealed = try CloudSeal.seal(CloudFrame.encode(CloudCall(id: id, madeAt: world.now.value, method: "POST", target: "/v1/log"), Data("a line".utf8)), with: other, box: .toMac, name: name)
        _ = await world.cloud.save(name, sealed, .toMac)
        await world.run()
        XCTAssertTrue(world.logs.value.isEmpty)
        try world.keys.add(other)
        await world.mac.look()
        await world.run()
        XCTAssertEqual(world.logs.value, ["a line"])
    }

    // MARK: The library

    private func library(_ revision: String) -> LibrarySnapshot { LibrarySnapshot(revision: revision, recordings: [], importedPages: [:]) }

    func testTheMacSendsTheLibraryByItselfButNotToASilentIPhone() async throws {
        let world = try await World()
        await world.mac.sendLibrary { _ in self.library("a") }
        await world.run()
        XCTAssertEqual(world.libraries.count, 0, "no iPhone was ever here")
        try await world.phone.send("hello", "GET", "/v1/hello")
        await world.run()
        await world.mac.sendLibrary { _ in self.library("a") }
        await world.run()
        XCTAssertEqual(try world.libraries.map { try PhoneLink.decoder.decode(LibrarySnapshot.self, from: $0).revision }, ["a"])
        await world.mac.sendLibrary { _ in self.library("b") }
        await world.run()
        XCTAssertEqual(world.libraries.count, 1, "one in 5 minutes")
        world.wait(CloudLimits.libraryEvery)
        await world.mac.sendLibrary { known in known == "a" ? nil : self.library("a") }
        await world.run()
        XCTAssertEqual(world.libraries.count, 1, "not a new one")
        world.wait(CloudLimits.silence)
        await world.mac.sendLibrary { _ in self.library("c") }
        await world.run()
        XCTAssertEqual(world.libraries.count, 1, "the iPhone was silent for a week")
    }

    func testOnlyTheNewestLibraryWaitsInICloud() async throws {
        let world = try await World()
        try await world.phone.send("hello", "GET", "/v1/hello")
        await world.run()
        await world.phoneLink.set { $0.isOffline = true }
        for revision in ["a", "b", "c"] {
            await world.mac.sendLibrary { _ in self.library(revision) }
            await world.macLink.sync()
            world.wait(CloudLimits.libraryEvery)
        }
        let names = await world.cloud.names(.toPhone)
        XCTAssertEqual(names.count, 1)
        await world.phoneLink.set { $0.isOffline = false }
        await world.run()
        XCTAssertEqual(try world.libraries.map { try PhoneLink.decoder.decode(LibrarySnapshot.self, from: $0).revision }, ["c"])
    }

    func testAnswersThatNobodyTakesLeaveICloudAfterAWeek() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.phoneLink.set { $0.isOffline = true }
        await world.macLink.sync()
        await world.mac.idle()
        await world.macLink.sync()
        await world.mac.idle()
        world.wait(CloudLimits.silence)
        await world.mac.look()
        await world.macLink.sync()
        let names = await world.cloud.names(.toPhone)
        XCTAssertEqual(names, [])
    }

    // MARK: A person deletes the data

    func testAfterADeletionNothingGoesWithoutAYes() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phone.handle(.cleared("deleted"))
        await world.mac.handle(.cleared("deleted"))
        XCTAssertEqual(world.failures, ["bundle-1": .cancelled])
        do {
            try await world.sendBundle(2)
            XCTFail("stopped")
        } catch { XCTAssertEqual(error as? CloudSendProblem, .stopped) }
        try await world.startPhone()
        let stopped = await world.phone.stopped
        XCTAssertEqual(stopped, "deleted", "also after a new start")
        await world.phone.goOn()
        await world.mac.goOn()
        try await world.sendBundle(2)
        await world.run()
        XCTAssertEqual(world.answers.map(\.name), ["bundle-2"])
    }

    func testTurningItOffLeavesNothingInICloud() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.phone.cancel()
        await world.phoneLink.sync()
        try await world.sendBundle(2)
        await world.phoneLink.sync()
        await world.macLink.sync()
        await world.mac.idle()
        await world.mac.removeAll()
        await world.macLink.sync()
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)
        XCTAssertTrue(world.answers.isEmpty)
    }

    // MARK: Found by the review

    func testAFailedSendIsNotRepeatedWithoutAPause() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.macLink.sync()
        await world.mac.idle()
        await world.macLink.set { $0.sendFails = true }
        await world.macLink.sync() // iCloud has the answer, and the call must go
        try await Task.sleep(for: .milliseconds(200))
        let sends = await world.macLink.sends
        XCTAssertLessThan(sends, 10)
        await world.macLink.set { $0.sendFails = false }
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    func testAnUnsavedCallWithoutItsFileEnds() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        for file in try FileManager.default.contentsOfDirectory(at: world.root.appendingPathComponent("cloud-phone/out"), includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: file) }
        try await world.startPhone()
        XCTAssertEqual(world.failures, ["bundle-1": .lost])
        try await world.sendBundle(1)
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    func testAnAnswerThatLostAPartEndsAsLost() async throws {
        let world = try await World()
        let file = world.root.appendingPathComponent("audio.m4a")
        try Data(repeating: 5, count: CloudLimits.part + 10).write(to: file)
        world.audio.value = file
        try await world.phone.send("audio", "GET", "/v1/audio/\(UUID().uuidString)")
        await world.phoneLink.sync()
        await world.macLink.sync()
        await world.mac.idle()
        await world.macLink.sync()
        await world.mac.idle()
        let parts = await world.cloud.names(.toPhone)
        XCTAssertEqual(parts.count, 2)
        await world.cloud.remove(parts[1], .toPhone)
        await world.run()
        XCTAssertTrue(world.failures.isEmpty)
        world.wait(CloudPhoneDesk.checkAfter)
        await world.phone.look()
        world.wait(CloudPhoneDesk.lostAfter)
        await world.phone.look()
        XCTAssertEqual(world.failures, ["audio": .lost])
    }

    func testACancelledCallThatReachedICloudAnywayIsDeleted() async throws {
        let world = try await World()
        await world.macLink.set { $0.isOffline = true }
        let id = UUID(), name = CloudName.call(id)
        _ = await world.cloud.save(name, Data("late".utf8), .toMac)
        await world.phone.handle(.saved(name: name, landedAt: nil))
        await world.phoneLink.sync()
        let names = await world.cloud.names(.toMac)
        XCTAssertEqual(names, [])
    }

    func testTheLinkBelongsToTheMacWhereItWasTurnedOnLast() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync() // it waits in iCloud with the key of the first Mac
        let others = Shared(0), link = MemoryLink(world.cloud, reads: .toMac)
        let handlers = PhoneLinkHandlers(
            hello: { HelloAnswer(pendantID: "b", macCollects: false) }, pages: { _ in others.change { $0 += 1 }; return PagesAnswer(pages: []) },
            library: { _ in nil }, audio: { _ in nil }, changes: { _ in [] }, log: { _ in }, contact: {}, live: { _ in LiveAnswer(taken: nil, stop: false) })
        let second = try CloudMacDesk(folder: world.root.appendingPathComponent("cloud-second"), keys: world.keys, link: link, handlers: handlers, clock: { world.now.value })
        await link.start { await second.handle($0) }
        await second.start()
        let waits = await second.stopped
        XCTAssertEqual(waits, CloudMacDesk.otherMac, "a start of the app takes nothing away")
        await second.start(takeOver: true)
        await link.sync()
        await second.idle()
        XCTAssertEqual(others.value, 0, "this call was for the first Mac")
        await world.macLink.sync()
        await world.mac.idle()
        let first = await world.mac.stopped
        XCTAssertEqual(first, CloudMacDesk.otherMac)
        XCTAssertEqual(world.bundles.value, 0)
        await world.phone.look()
        XCTAssertEqual(world.failures, ["bundle-1": .lost], "it is sent again, with the new key")
        try await world.sendBundle(1)
        await world.phone.idle()
        await world.phoneLink.sync()
        await link.sync()
        await second.idle()
        XCTAssertEqual(others.value, 1)
        XCTAssertEqual(world.bundles.value, 0)
        await world.mac.goOn() // the person wants the first one again
        await second.look()
        await second.idle()
        let again = await second.stopped, now = await world.mac.stopped
        XCTAssertEqual(again, CloudMacDesk.otherMac)
        XCTAssertNil(now)
    }

    func testNoLibraryGoesAfterAStopThatCameMeanwhile() async throws {
        let world = try await World()
        try await world.phone.send("hello", "GET", "/v1/hello")
        await world.run()
        await world.mac.sendLibrary { _ in
            await world.mac.handle(.cleared("other account"))
            return self.library("a")
        }
        await world.macLink.sync()
        let names = await world.cloud.names(.toPhone)
        XCTAssertEqual(names, [])
    }

    // MARK: The seal

    func testTheSealHoldsTheBoxTheNameAndTheKey() throws {
        let key = TransferKey.new(), other = TransferKey.new(), text = Data("hello".utf8)
        let sealed = try CloudSeal.seal(text, with: key, box: .toMac, name: "a")
        XCTAssertNil(sealed.range(of: text))
        XCTAssertEqual(try CloudSeal.open(sealed, keys: [other, key], box: .toMac, name: "a"), text)
        XCTAssertThrowsError(try CloudSeal.open(sealed, keys: [other], box: .toMac, name: "a")) { XCTAssertEqual($0 as? CloudSealError, .unknownKey) }
        for (box, name) in [(CloudBox.toPhone, "a"), (.toMac, "b")] {
            XCTAssertThrowsError(try CloudSeal.open(sealed, keys: [key], box: box, name: name)) { XCTAssertEqual($0 as? CloudSealError, .damaged) }
        }
        for count in [0, 3, 4, 19, 20, 21, sealed.count - 1] {
            XCTAssertThrowsError(try CloudSeal.open(sealed.prefix(count), keys: [key], box: .toMac, name: "a"))
        }
    }

    func testNamesAreNeverAPath() {
        let id = UUID().uuidString
        for good in ["call-\(id)", "library-\(id)", "reply-\(id)-0", "reply-\(id)-12"] { XCTAssertTrue(CloudName.isKnown(good), good) }
        for bad in ["", "call-", "call-../../x", "reply-\(id)-../x", "reply-\(id)--1", "other-\(id)", "call-\(id)-1", "reply-\(id)/x"] { XCTAssertFalse(CloudName.isKnown(bad), bad) }
    }

    func testFramesThatAreCutOff() throws {
        let frame = try CloudFrame.encode(CloudCall(id: UUID(), madeAt: Date(timeIntervalSince1970: 1), method: "GET", target: "/"), Data("body".utf8))
        XCTAssertEqual(try CloudFrame.decode(CloudCall.self, frame).1, Data("body".utf8))
        for count in [0, 2, 4, 10] { XCTAssertThrowsError(try CloudFrame.decode(CloudCall.self, frame.prefix(count))) }
    }
}

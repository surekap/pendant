import Domain
import Foundation
import XCTest
@testable import PendantKit

/// The link sets itself up: every order of the starts, with a false iCloud, and a keychain for each device.
final class CloudSetupTests: XCTestCase {
    private let now = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    private var cloud: MemoryCloud!, root: URL!

    override func setUpWithError() throws {
        root = try PageFixtures.makeRoot("CloudSetup")
        cloud = MemoryCloud { [now] in now.value }
    }

    private struct Mac { let desk: CloudMacDesk, link: MemoryLink, keys: MemoryKeys, calls: Shared<Int> }
    private struct Phone { let desk: CloudPhoneDesk, link: MemoryLink, keys: MemoryKeys, answers: Shared<[String]>, statuses: Shared<[Int]>, failures: Shared<[CloudSendProblem]> }

    private func mac(_ name: String, _ faults: @Sendable (inout MemoryLink.Faults) -> Void = { _ in }, starts: Bool = true, mark: String? = nil) async throws -> Mac {
        let link = MemoryLink(cloud, reads: .toMac), keys = MemoryKeys(), calls = Shared(0)
        await link.set(faults)
        let handlers = PhoneLinkHandlers(
            hello: { calls.change { $0 += 1 }; return HelloAnswer(pendantID: name, macCollects: false) }, pages: { _ in PagesAnswer(pages: []) },
            library: { _ in nil }, audio: { _ in nil }, changes: { _ in [] }, log: { _ in }, contact: {}, live: { _ in LiveAnswer(taken: nil, stop: false) })
        let desk = try CloudMacDesk(folder: root.appendingPathComponent(name), keys: keys, link: link, handlers: handlers, knows: { $0 == mark }, clock: { [now] in now.value })
        await link.start { await desk.handle($0) }
        if starts { await desk.start() }
        return Mac(desk: desk, link: link, keys: keys, calls: calls)
    }

    private func phone(only: String? = nil) async throws -> Phone {
        let link = MemoryLink(cloud, reads: .toPhone), keys = MemoryKeys(), answers = Shared<[String]>([]), statuses = Shared<[Int]>([]), failures = Shared<[CloudSendProblem]>([])
        let desk = try CloudPhoneDesk(folder: root.appendingPathComponent("phone"), keys: keys, link: link, only: only, clock: { [now] in now.value }) { one in
            switch one {
            case .answered(_, let answer, _):
                statuses.change { $0.append(answer.status) }
                if case .data(let data) = answer.body, let hello = try? PhoneLink.decoder.decode(HelloAnswer.self, from: data) { answers.change { $0.append(hello.pendantID) } }
            case .failed(_, let problem): failures.change { $0.append(problem) }
            default: break
            }
        }
        await link.start { await desk.handle($0) }
        await desk.start()
        await desk.look()
        return Phone(desk: desk, link: link, keys: keys, answers: answers, statuses: statuses, failures: failures)
    }

    /// A question, and all that follows from it.
    private func ask(_ phone: Phone, _ macs: Mac...) async throws {
        try await phone.desk.send("hello \(UUID())", "GET", "/v1/hello")
        await settle(phone, macs)
    }

    private func settle(_ phone: Phone, _ macs: [Mac]) async {
        for _ in 0..<4 {
            await phone.link.sync()
            for mac in macs {
                await mac.link.sync()
                await mac.desk.idle()
                await mac.link.sync()
            }
        }
    }

    private func check(_ found: CloudStatus, _ expected: CloudStatus, _ text: String = "", line: UInt = #line) { XCTAssertEqual(found, expected, text, line: line) }

    // MARK: Who comes first

    func testTheMacFirst() async throws {
        let mac = try await mac("a")
        check(await mac.desk.status, .waitsForPhone)
        XCTAssertEqual(try mac.keys.keys().count, 1)
        let phone = try await phone()
        check(await phone.desk.status, .keyIsComing)
        phone.keys.take(mac.keys)
        await phone.desk.look()
        check(await phone.desk.status, .waitsForAnswer, "nobody says that the Mac answers before it did")
        try await ask(phone, mac)
        XCTAssertEqual(phone.answers.value, ["a"])
        check(await phone.desk.status, .ready)
        check(await mac.desk.status, .ready)
    }

    func testTheIPhoneFirst() async throws {
        let phone = try await phone()
        check(await phone.desk.status, .waitsForMac)
        do {
            try await phone.desk.send("early", "GET", "/v1/hello")
            XCTFail("there is no key")
        } catch { XCTAssertEqual(error as? CloudSendProblem, .noKey) }
        XCTAssertEqual(try phone.keys.keys().count, 0, "the iPhone never makes a key")
        let isEmpty = await cloud.isEmpty, owner = await cloud.owner
        XCTAssertTrue(isEmpty)
        XCTAssertNil(owner)
        let mac = try await mac("a")
        phone.keys.take(mac.keys)
        await phone.desk.look()
        try await ask(phone, mac)
        XCTAssertEqual(phone.answers.value, ["a"])
    }

    func testTheKeyComesLate() async throws {
        let mac = try await mac("a"), phone = try await phone()
        now.change { $0 += 600 }
        await phone.desk.look()
        check(await phone.desk.status, .keyIsComing)
        now.change { $0 += 600 }
        await phone.desk.look()
        check(await phone.desk.status, .noKeychain, "now the person must look")
        phone.keys.take(mac.keys)
        await phone.desk.look()
        try await ask(phone, mac)
        check(await phone.desk.status, .ready)
    }

    /// The key can also come before its note is seen. It is used only when the note is here too.
    func testAKeyWithoutANoteIsNotUsed() async throws {
        let phone = try await phone()
        try phone.keys.add(.new(at: now.value, mac: "gone"))
        await phone.desk.look()
        check(await phone.desk.status, .waitsForMac)
        do {
            try await phone.desk.send("early", "GET", "/v1/hello")
            XCTFail("no Mac has the link")
        } catch { XCTAssertEqual(error as? CloudSendProblem, .noKey) }
    }

    // MARK: Two Macs

    /// The keychain of the second Mac is empty: iCloud Keychain is late there.
    func testASecondMacAsksThePerson() async throws {
        let first = try await mac("a"), phone = try await phone()
        phone.keys.take(first.keys)
        await phone.desk.look()
        now.change { $0 += 60 }
        let second = try await mac("b")
        check(await second.desk.status, .otherMac)
        await second.desk.look()
        await second.desk.start() // the app starts again
        check(await second.desk.status, .otherMac)
        XCTAssertEqual(try second.keys.keys().count, 0, "its key would take the iPhone from the first Mac")
        try await ask(phone, second, first)
        XCTAssertEqual(phone.answers.value, ["a"])
        let kept = await second.desk.state.calls
        XCTAssertTrue(kept.isEmpty, "the calls are not for this Mac")

        // The person decides. The keychains stay late: the note alone stops the first Mac.
        await second.desk.goOn()
        check(await second.desk.status, .waitsForPhone)
        await first.desk.look()
        check(await first.desk.status, .otherMac)
        await phone.desk.look()
        check(await phone.desk.status, .keyIsComing, "the old key is of no use now")
        phone.keys.take(second.keys)
        await phone.desk.look()
        check(await phone.desk.status, .waitsForAnswer, "the answer of the other Mac does not count")
        try await ask(phone, first, second)
        XCTAssertEqual(phone.answers.value, ["a", "b"])
        XCTAssertEqual(first.calls.value, 1)
        await first.desk.start()
        check(await first.desk.status, .otherMac, "a start never takes it back")
    }

    func testTwoMacsAtTheSameMoment() async throws {
        let first = try await mac("a")
        // Both looked before one of them wrote its note.
        let second = try await mac("b", { $0.seesNoOwner = true })
        check(await first.desk.status, .waitsForPhone)
        check(await second.desk.status, .otherMac)
        XCTAssertEqual(try second.keys.keys().count, 0)
        let owner = await cloud.owner, name = await first.desk.macID
        XCTAssertEqual(owner?.mac, name)
    }

    // MARK: iCloud helps a link over Tailscale

    func testItHelpsOnlyWithTheMacOfTheLinkCode() async throws {
        let first = try await mac("a"), name = await first.desk.macID, phone = try await phone(only: name)
        phone.keys.take(first.keys)
        await phone.desk.look()
        check(await phone.desk.status, .waitsForAnswer)
        try await ask(phone, first)
        XCTAssertEqual(phone.answers.value, ["a"])

        // A call is on its way when the person gives the link to another Mac.
        try await phone.desk.send("open", "GET", "/v1/hello")
        await phone.link.sync()
        now.change { $0 += 60 }
        let second = try await mac("b")
        await second.desk.goOn()
        phone.keys.take(second.keys)
        second.keys.take(first.keys)
        await settle(phone, [second])
        await phone.desk.look()
        check(await phone.desk.status, .otherMac)
        do {
            try await phone.desk.send("next", "GET", "/v1/hello")
            XCTFail("nothing goes to the other Mac")
        } catch { XCTAssertEqual(error as? CloudSendProblem, .noKey) }
        await settle(phone, [second])
        XCTAssertEqual(second.calls.value, 0)
        XCTAssertEqual(phone.answers.value, ["a"])
    }

    /// The person changed to a link code of another Mac, and the app ended before it could cancel.
    func testAnOldCallDoesNotGoOutWhenICloudHelpsAnotherMac() async throws {
        let mac = try await mac("a"), before = try await phone()
        before.keys.take(mac.keys)
        await before.desk.look()
        await before.link.set { $0.isOffline = true }
        try await before.desk.send("old", "GET", "/v1/hello")
        let new = try await phone(only: "the Mac of the code")
        new.keys.take(mac.keys)
        await settle(new, [mac])
        XCTAssertEqual(mac.calls.value, 0)
        XCTAssertTrue(new.answers.value.isEmpty)
        let open = await new.desk.open
        XCTAssertTrue(open.isEmpty, "its pages go over Tailscale now")
    }

    func testAnIPhoneThatWasRemovedDoesNotComeBackThroughICloud() async throws {
        let mark = CloudMark.of("the key now"), mac = try await mac("a", mark: mark), phone = try await phone(only: await mac.desk.macID)
        phone.keys.take(mac.keys)
        await phone.desk.look()
        try await phone.desk.send("old", "GET", "/v1/hello", headers: [CloudMark.header: CloudMark.of("an old key")])
        await settle(phone, [mac])
        XCTAssertEqual(mac.calls.value, 0)
        XCTAssertEqual(phone.statuses.value, [401])
        try await phone.desk.send("good", "GET", "/v1/hello", headers: [CloudMark.header: mark])
        await settle(phone, [mac])
        XCTAssertEqual(phone.statuses.value, [401, 200])
        XCTAssertEqual(phone.answers.value, ["a"])
    }

    // MARK: The account

    func testAMacWithoutICloudWaitsForTheSignIn() async throws {
        let mac = try await mac("a", { $0.account = .missing })
        check(await mac.desk.status, .noAccount)
        XCTAssertEqual(try mac.keys.keys().count, 0)
        await mac.link.set { $0.account = .ready("person") }
        await mac.desk.look()
        check(await mac.desk.status, .waitsForPhone)
        XCTAssertEqual(try mac.keys.keys().count, 1)
    }

    func testWithoutANetworkNothingIsDecided() async throws {
        let mac = try await mac("a", { $0.isOffline = true })
        check(await mac.desk.status, .notReachable)
        XCTAssertEqual(try mac.keys.keys().count, 0)
        await mac.link.set { $0.isOffline = false }
        await mac.desk.look()
        check(await mac.desk.status, .waitsForPhone)
    }

    func testAfterASignOutTheSamePersonGoesOn() async throws {
        let mac = try await mac("a"), phone = try await phone()
        phone.keys.take(mac.keys)
        await phone.desk.look()
        try await ask(phone, mac)
        await mac.link.signOut()
        await phone.link.signOut()
        check(await mac.desk.status, .noAccount)
        check(await phone.desk.status, .noAccount)
        do {
            try await phone.desk.send("late", "GET", "/v1/hello")
            XCTFail("signed out")
        } catch { XCTAssertEqual(error as? CloudSendProblem, .stopped) }
        await mac.desk.start() // also a new start does not help
        check(await mac.desk.status, .noAccount)
        for link in [mac.link, phone.link] { await link.set { $0.account = .ready("person") } }
        await mac.desk.look()
        await phone.desk.look()
        try await ask(phone, mac)
        XCTAssertEqual(phone.answers.value, ["a", "a"])
        XCTAssertEqual(try mac.keys.keys().count, 1, "the same key")
    }

    func testAnOpenCallComesBackAfterASignOut() async throws {
        let mac = try await mac("a"), phone = try await phone()
        phone.keys.take(mac.keys)
        await phone.desk.look()
        try await phone.desk.send("pages", "GET", "/v1/hello")
        await phone.link.signOut()
        XCTAssertEqual(phone.failures.value, [.cancelled], "the caller has it again")
    }

    func testAnotherAccountNeedsAYes() async throws {
        let mac = try await mac("a"), phone = try await phone()
        phone.keys.take(mac.keys)
        await phone.desk.look()
        await mac.link.signOut()
        await phone.link.signOut()
        for link in [mac.link, phone.link] { await link.set { $0.account = .ready("somebody else") } }
        await mac.desk.look()
        await phone.desk.look()
        check(await mac.desk.status, .stopped(CloudMacDesk.otherAccount))
        check(await phone.desk.status, .stopped(CloudPhoneDesk.otherAccount))
        await mac.desk.removeAll() // off and on again is no yes
        await mac.desk.start()
        check(await mac.desk.status, .stopped(CloudMacDesk.otherAccount))
        await mac.desk.goOn()
        check(await mac.desk.status, .waitsForPhone)
        await phone.desk.goOn()
        await phone.desk.look()
        phone.keys.take(mac.keys)
        await phone.desk.look()
        let canSend = await phone.desk.status.canSend
        XCTAssertTrue(canSend)
    }

    // MARK: The space, and the switch

    func testWithoutSpaceThePersonHearsIt() async throws {
        await cloud.setCapacity(0)
        let mac = try await mac("a")
        check(await mac.desk.status, .full)
        XCTAssertEqual(try mac.keys.keys().count, 0)
        await cloud.setCapacity(1_000_000)
        await mac.desk.look()
        check(await mac.desk.status, .waitsForPhone)
        let phone = try await phone()
        phone.keys.take(mac.keys)
        await phone.desk.look()
        await cloud.setCapacity(0)
        try await phone.desk.send("pages", "GET", "/v1/hello")
        await phone.link.sync()
        XCTAssertEqual(phone.failures.value, [.iCloudIsFull])
        check(await phone.desk.status, .full)
    }

    func testTheIPhoneSaysThatICloudIsOffOnTheMac() async throws {
        let mac = try await mac("a"), phone = try await phone()
        phone.keys.take(mac.keys)
        await mac.desk.removeAll()
        await phone.desk.look()
        check(await phone.desk.status, .macIsOff)
        let second = try await self.mac("b")
        check(await second.desk.status, .otherMac, "it asks also when the first one is off")
        await mac.desk.start()
        await phone.desk.look()
        try await ask(phone, mac)
        XCTAssertEqual(phone.answers.value, ["a"])
        XCTAssertEqual(try mac.keys.keys().count, 1)
    }

    func testTheTextsNameWhatIsMissing() {
        XCTAssertTrue(CloudStatus.noKeychain.text(on: .iPhone).contains("Sync this Mac"))
        XCTAssertTrue(CloudStatus.noAccount.text(on: .mac).contains("not signed in to iCloud"))
        XCTAssertTrue(CloudStatus.full.text(on: .iPhone).contains("full"))
        XCTAssertFalse(CloudStatus.waitsForMac.isProblem)
        XCTAssertTrue(CloudStatus.otherMac.asksPerson)
    }
}

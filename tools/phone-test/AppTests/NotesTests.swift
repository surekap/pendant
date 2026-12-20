import PendantKit
import XCTest
@testable import PendantPhoneTest

/// The lines about pages and uploads: they tell when things happened, not when the line was written.
final class NotesTests: XCTestCase {
    private let zone = TimeZone(secondsFromGMT: 19_800)!
    private let now = Date(timeIntervalSince1970: 1_790_000_000) // 19:43:20 there
    private func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    func testATimeOfAnotherDayHasItsDate() {
        XCTAssertEqual(ClockText.of(now, beside: at(60), in: zone), "19:43:20")
        XCTAssertEqual(ClockText.of(at(-86_400), beside: now, in: zone), "09-20T19:43:20")
    }

    // MARK: Pages

    func testAGroupOfPagesGivesOneLineWithTheTimesOfTheArrival() {
        var group = PageGroup(zone: zone)
        XCTAssertNil(group.add([.init(number: 7, date: at(-20)), .init(number: 5, date: at(-40))], audio: nil, at: now))
        XCTAssertNil(group.add([.init(number: 6, date: at(-5))], audio: NewestAudio(recorded: at(-65), arrived: at(-5)), at: at(10)))
        let line = group.add([.init(number: 20, date: at(195))], audio: nil, at: at(200)) // after a quiet time
        XCTAssertEqual(line, "pages new=3 from=19:42:40 to=19:43:15 first=5 last=7 newest-audio=19:42:15 audio-age=60s")
        XCTAssertEqual(group.finish(at: at(200)), "pages new=1 from=19:46:35 to=19:46:35 first=20 last=20 audio-age=unknown")
        XCTAssertNil(group.finish(at: at(200)))
    }

    func testTheAgeIsThatOfTheNewestAudio() {
        var group = PageGroup(zone: zone)
        _ = group.add([.init(number: 1, date: now)], audio: NewestAudio(recorded: at(-30), arrived: now), at: now)
        _ = group.add([.init(number: 2, date: at(1))], audio: NewestAudio(recorded: at(-9_000), arrived: at(1)), at: at(1))
        XCTAssertTrue(group.finish(at: at(2))!.hasSuffix("newest-audio=19:42:50 audio-age=30s"))
    }

    func testAGroupIsWrittenWhenItIsQuietAndAtLeastEveryFiveMinutes() {
        var group = PageGroup(zone: zone), written: [TimeInterval] = []
        XCTAssertFalse(group.isDue(at: now))
        for second in stride(from: 0.0, through: 1_500, by: 10) {
            if group.isDue(at: at(second)), group.finish(at: at(second)) != nil { written.append(second) }
            if let _ = group.add([.init(number: Int(second), date: at(second))], audio: nil, at: at(second)) { written.append(second) }
        }
        XCTAssertGreaterThanOrEqual(written.count, 4)
        XCTAssertTrue(zip([0] + written, written).allSatisfy { $1 - $0 <= 270 }, "\(written)")
        XCTAssertTrue(group.isDue(at: at(1_561)), "quiet")
    }

    func testTheNewestAudioComesFromThePagesThemselves() throws {
        let made = try MadeUpPages()
        func page(_ n: Int, _ bytes: [UInt8]) throws -> PendantPageRecord { try made.page(n, data: Data(bytes), at: 1_790_000_000) }
        func recorded(_ date: Date) -> [UInt8] {
            var value = UInt64(date.timeIntervalSince1970 * 1_000), bytes: [UInt8] = [0x08] // field 1, a number
            while value > 127 { bytes.append(UInt8(value & 127) | 128); value >>= 7 }
            return bytes + [UInt8(value)]
        }
        let old = try page(1, recorded(at(-600))), new = try page(2, recorded(at(-30)))
        let wrongClock = try page(3, recorded(Date(timeIntervalSince1970: 1_000))), without = try page(4, [0x10, 0x01])
        let newest = PageLook.newestAudio(of: [old, new, wrongClock, without], in: made.ledger)
        XCTAssertEqual(newest, NewestAudio(recorded: at(-30), arrived: new.receivedAt))
        XCTAssertNil(PageLook.newestAudio(of: [wrongClock, without], in: made.ledger))
    }

    func testALookGivesOnlyWhatIsNew() throws {
        let made = try MadeUpPages()
        _ = try made.pages(0..<3)
        var queue = try UploadQueue(file: made.file("confirmed"))
        let first = try XCTUnwrap(PageLook.look(made.ledger, change: nil, known: queue.known))
        XCTAssertEqual(first.new.count, 3)
        queue.add(first.new)
        XCTAssertNil(PageLook.look(made.ledger, change: first.change, known: queue.known), "nothing was stored")
        let fourth = try made.page(3)
        XCTAssertEqual(PageLook.look(made.ledger, change: first.change, known: queue.known)?.new, [fourth])
    }

    func testLooksAreNotCloseTogether() {
        XCTAssertEqual(PageLook.wait(last: nil, at: now), 1)
        XCTAssertEqual(PageLook.wait(last: at(-5), at: now), PageLook.pause - 5)
        XCTAssertEqual(PageLook.wait(last: at(-500), at: now), 1)
        XCTAssertEqual(PageLook.wait(last: at(500), at: now), PageLook.pause, "the clock was set back")
    }

    // MARK: Uploads

    func testTheNameOfAnUploadKeepsItsGroupAcrossStarts() {
        let group = UploadGroup(created: at(0.7), inBackground: true)
        let name = UploadName(key: "id/1/2/3-3", group: group)
        XCTAssertEqual(UploadName(text: name.text), name)
        XCTAssertEqual(name.group?.created, now)
        XCTAssertEqual(UploadName(text: "id/1/2/3-3"), UploadName(key: "id/1/2/3-3", group: nil), "made by the version before")
    }

    func testAnUploadGroupSaysWhenItWasMadeAndWhenItEnded() {
        var groups = UploadGroups(zone: zone), tally = UploadTally(zone: zone)
        let first = groups.group(at: now, inBackground: true)
        for _ in 0..<3 { groups.handedOver(first) }
        XCTAssertEqual(groups.group(at: at(30), inBackground: true), first)
        let second = groups.group(at: at(40), inBackground: false)
        XCTAssertNotEqual(second, first, "the app came to the screen")
        XCTAssertEqual(groups.lines(at: at(40)), ["uploads handed-over=3 created=19:43:20 app=background"])
        XCTAssertEqual(groups.lines(at: at(40)), [])

        tally.note("confirmed", page: 3, group: first, at: at(100)); groups.ended(first)
        tally.note("timed-out", page: 9, group: first, at: at(130)); groups.ended(first)
        XCTAssertEqual(tally.finish(at: at(140), open: groups.open), ["uploads confirmed=1 timed-out=1 from=19:45:00 to=19:45:30 first=3 last=9 created=19:43:20 app=background still-open=1"])
        tally.note("confirmed", page: 4, group: first, at: at(3_600)); groups.ended(first)
        XCTAssertEqual(tally.finish(at: at(3_601), open: groups.open), ["uploads confirmed=1 from=20:43:20 to=20:43:20 first=4 last=4 created=19:43:20 app=background finished-after=3600s"])
        XCTAssertEqual(tally.finish(at: at(3_601), open: groups.open), [])
    }

    func testUploadsOfTheRunBeforeBelongToTheirGroup() {
        var groups = UploadGroups(zone: zone)
        let group = UploadGroup(created: now, inBackground: true)
        groups.found(group); groups.found(group); groups.found(nil)
        groups.ended(group); groups.ended(nil)
        XCTAssertEqual(groups.open(group), 1)
        XCTAssertEqual(groups.lines(at: now), [], "they were handed over before")
        var tally = UploadTally(zone: zone)
        tally.note("confirmed", page: 1, group: nil, at: now)
        XCTAssertEqual(tally.finish(at: now, open: groups.open), ["uploads confirmed=1 from=19:43:20 to=19:43:20 first=1 last=1 created=unknown"])
    }

    func testALongGroupOfUploadsIsCutSoThatDelaysCanBeSeen() {
        var groups = UploadGroups(zone: zone)
        let first = groups.group(at: now, inBackground: false)
        XCTAssertEqual(groups.group(at: at(59), inBackground: false), first)
        XCTAssertNotEqual(groups.group(at: at(61), inBackground: false), first)
    }

    func testTheTallyIsWrittenWhenItIsQuietAndAtLeastEveryFiveMinutes() {
        var tally = UploadTally(zone: zone)
        XCTAssertFalse(tally.isDue(at: now))
        for second in stride(from: 0.0, to: 270, by: 30) { tally.note("confirmed", page: 1, group: nil, at: at(second)) }
        XCTAssertFalse(tally.isDue(at: at(269)))
        XCTAssertTrue(tally.isDue(at: at(270)))
        var quiet = UploadTally(zone: zone)
        quiet.note("confirmed", page: 1, group: nil, at: now)
        XCTAssertTrue(quiet.isDue(at: at(61)))
    }
}

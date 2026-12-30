import XCTest
@testable import Domain

final class TranscriptionPolicyTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_800_000_000)
    private func anchors(_ count: Int) -> [ClockAnchor] {
        (0..<count).map { ClockAnchor(audioOffset: Double($0) * 1.5, wallTime: t.addingTimeInterval(Double($0) * 1.5)) }
    }
    private func recording(_ path: String?, state: LibraryProcessingState = .captured, skip: Bool = false, at seconds: TimeInterval = 0) -> LibraryRecording {
        LibraryRecording(title: "r", source: .pendant(deviceName: "p"), mediaRelativePath: path,
                         startedAt: t.addingTimeInterval(seconds), processingState: state, skipTranscription: skip)
    }

    // MARK: What to do with a finished transcription

    func testAResultForTheSameAudioIsSavedAsReady() {
        XCTAssertEqual(TranscriptionPolicy.decide(startedPath: "a", startedAnchors: anchors(2), latestPath: "a", latestAnchors: anchors(2)), .save)
    }

    func testAResultForAudioThatGrewAtItsEndIsKeptAndTheRestStillWaits() {
        XCTAssertEqual(TranscriptionPolicy.decide(startedPath: "a", startedAnchors: anchors(2), latestPath: "b", latestAnchors: anchors(3)), .saveAndTranscribeRest)
    }

    func testAResultForAudioThatChangedInOtherWaysIsDropped() {
        var changed = anchors(3)
        changed[1] = ClockAnchor(audioOffset: 9, wallTime: t)
        XCTAssertEqual(TranscriptionPolicy.decide(startedPath: "a", startedAnchors: anchors(2), latestPath: "b", latestAnchors: changed), .discard)
        XCTAssertEqual(TranscriptionPolicy.decide(startedPath: "a", startedAnchors: [], latestPath: "b", latestAnchors: anchors(3)), .discard)
    }

    func testAFailureLeavesAChangedRecordingInTheQueue() {
        XCTAssertEqual(TranscriptionPolicy.stateAfterFailure(startedPath: "a", latestPath: "a"), .failed)
        XCTAssertEqual(TranscriptionPolicy.stateAfterFailure(startedPath: "a", latestPath: "b"), .captured)
    }

    // MARK: Which recording the queue takes next

    func testTheQueueTakesCapturedRecordingsWithAudioThatAreNotSkipped() {
        let ready = recording("r", state: .ready)
        let noAudio = recording(nil)
        let skipped = recording("s", skip: true)
        let wanted = recording("w")
        XCTAssertEqual(TranscriptionPolicy.next(in: [ready, noAudio, skipped, wanted], tried: [])?.id, wanted.id)
        XCTAssertNil(TranscriptionPolicy.next(in: [ready, noAudio, skipped], tried: []))
    }

    func testARecordingIsTriedOnceForEachAudioPathInOneRun() {
        let first = recording("a")
        var tried: Set<TranscriptionPolicy.Attempt> = [.init(first)]
        XCTAssertNil(TranscriptionPolicy.next(in: [first], tried: tried), "a failed save must not make the queue spin")
        var grown = first
        grown.mediaRelativePath = "b"
        XCTAssertEqual(TranscriptionPolicy.next(in: [grown], tried: tried)?.id, first.id, "a new path allows another try")
        let other = recording("c")
        XCTAssertEqual(TranscriptionPolicy.next(in: [first, other], tried: tried)?.id, other.id)
        tried.insert(.init(other))
        XCTAssertNil(TranscriptionPolicy.next(in: [first, other], tried: tried))
    }

    func testTheQueueTakesTheNewestRecordingFirst() {
        let old = recording("a", at: 0), newest = recording("b", at: 200), middle = recording("c", at: 100)
        let newerButReady = recording("d", state: .ready, at: 300)
        var tried: Set<TranscriptionPolicy.Attempt> = []
        var order: [UUID] = []
        while let next = TranscriptionPolicy.next(in: [old, newest, middle, newerButReady], tried: tried) {
            tried.insert(.init(next))
            order.append(next.id)
        }
        XCTAssertEqual(order, [newest.id, middle.id, old.id], "the old ones are still done, later")
    }

    func testRecordingsWithOneStartKeepTheirOrder() {
        let old = recording("o", at: -1), first = recording("a"), second = recording("b"), third = recording("c")
        let all = [old, first, second, third]
        XCTAssertEqual(TranscriptionPolicy.next(in: all, tried: [])?.id, first.id)
        XCTAssertEqual(TranscriptionPolicy.next(in: all, tried: [.init(first)])?.id, second.id)
    }
}

import COpus
import Foundation
import Domain
import XCTest
@testable import PendantKit

final class ConversationCuttingTests: XCTestCase {
    func testBoundariesPersistAndJoinUndoesASplit() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("conversation-boundaries.json")
        var boundaries = ConversationBoundaries(fileURL: file)
        try boundaries.split(at: ["a", "b"])
        try boundaries.join(at: ["b", "c"]) // b: undo our cut; c: override a silence gap
        XCTAssertEqual(boundaries.splitBefore, ["a"])
        XCTAssertEqual(boundaries.joinBefore, ["c"])

        let reopened = ConversationBoundaries(fileURL: file)
        XCTAssertEqual(reopened.splitBefore, ["a"])
        XCTAssertEqual(reopened.joinBefore, ["c"])

        var again = reopened
        try again.split(at: ["c"]) // cutting where we had joined removes the join
        XCTAssertTrue(again.joinBefore.isEmpty)
        XCTAssertEqual(again.splitBefore, ["a", "c"])
    }

    func testForcedSplitCutsInsideOneBurstAndSuppressedSplitJoinsAcrossAGap() {
        let pages = (0..<3).map { page($0, timestamp: UInt64(1_000 + $0 * 1_000)) }
        let forced = PendantSessionAssembler(forcedSplitKeys: [pages[2].identity.stableKey]).assemble(pages)
        XCTAssertEqual(forced.sessions.map { $0.contributions.count }, [2, 1])
        XCTAssertEqual(forced.sessions[1].openingBoundary, .manualSplit(pages[2].identity))

        let gapped = [page(0, timestamp: 1_000), page(1, timestamp: 1_000 + 10 * 60_000)]
        XCTAssertEqual(PendantSessionAssembler().assemble(gapped).sessions.count, 2)
        let joined = PendantSessionAssembler(suppressedSplitKeys: [gapped[1].identity.stableKey]).assemble(gapped)
        XCTAssertEqual(joined.sessions.count, 1)
        // A forced cut is not undone by a suppressed gap on another page, and a first page cannot be cut.
        XCTAssertEqual(PendantSessionAssembler(forcedSplitKeys: [pages[0].identity.stableKey]).assemble(pages).sessions.count, 1)
    }

    func testPipelineOffsetsFollowPacketLengthsAndASplitSeparatesTheEncounters() throws {
        let vault = try makeRoot(), wavs = try makeRoot(), boundariesRoot = try makeRoot()
        defer { for url in [vault, wavs, boundariesRoot] { try? FileManager.default.removeItem(at: url) } }
        let ledger = try PendantPageLedger(rootURL: vault)
        // Four pages of audio, 20 ms, 40 ms, 20 ms, 20 ms (320 and 640 samples at 16 kHz), a second apart.
        let packets = try encodedPackets(frameSizes: [320, 640, 320, 320])
        let identities = (0..<4).map { PendantPageIdentity(deviceID: "d", sessionID: "s", runID: "r", sequence: $0, pageIndex: $0) }
        for (index, identity) in identities.enumerated() {
            _ = try ledger.ingest(opusPage(timestamp: UInt64(1_000 + index * 1_000), opus: packets[index]), for: identity)
        }

        let whole = try PendantVaultSessionPipeline(ledger: ledger)
        let firstKey = identities[0].stableKey
        let offsets = whole.pageAudioOffsets(forEncounterKey: firstKey)
        XCTAssertEqual(offsets.map(\.pageKey), identities.map(\.stableKey))
        XCTAssertEqual(offsets.map(\.startSeconds), [0, 0.02, 0.06, 0.08])

        var boundaries = ConversationBoundaries(fileURL: boundariesRoot.appendingPathComponent("b.json"))
        try boundaries.split(at: [identities[2].stableKey])
        let split = try PendantVaultSessionPipeline(ledger: ledger, parser: FlashPageParser(), assembler: boundaries.assembler(encounterGapMilliseconds: 120_000))
        let report = split.describeForLibrary()
        XCTAssertEqual(report.exportedSessions.count, 2)
        XCTAssertTrue(report.exportedSessions[0].pageKeys.isDisjoint(with: report.exportedSessions[1].pageKeys))
        XCTAssertEqual(split.pageAudioOffsets(forEncounterKey: identities[2].stableKey).map(\.startSeconds), [0, 0.02])

        // The library relies on this: the new recording's key is the page the cut was stored against,
        // the original recording (keyed by the old first page) still matches only the first half,
        // and after a merge both recordings match the one joined session, where the earlier one wins.
        XCTAssertEqual(report.exportedSessions[1].encounterKey, identities[2].stableKey)
        XCTAssertEqual(split.currentEncounterKey(for: identities[3].stableKey), identities[2].stableKey)
        let original = LibraryRecording(title: "orig", source: .pendant(deviceName: "d"), startedAt: Date(timeIntervalSince1970: 1), pendantEncounterKey: firstKey)
        let second = LibraryRecording(title: "second", source: .pendant(deviceName: "d"), startedAt: Date(timeIntervalSince1970: 3), pendantEncounterKey: identities[2].stableKey)
        XCTAssertEqual([second, original].recordingForPendantEncounter(keys: report.exportedSessions[0].pageKeys, startedAt: nil)?.title, "orig")
        XCTAssertEqual([second, original].recordingForPendantEncounter(keys: report.exportedSessions[1].pageKeys, startedAt: nil)?.title, "second")
        var joined = boundaries
        try joined.join(at: [identities[2].stableKey])
        XCTAssertTrue(joined.splitBefore.isEmpty)
        let mergedReport = try PendantVaultSessionPipeline(ledger: ledger, parser: FlashPageParser(), assembler: joined.assembler(encounterGapMilliseconds: 120_000))
            .describeForLibrary()
        XCTAssertEqual(mergedReport.exportedSessions.count, 1)
        XCTAssertEqual([second, original].recordingForPendantEncounter(keys: mergedReport.exportedSessions[0].pageKeys, startedAt: nil)?.title, "orig")
        // A merge looks before it commits: the hypothetical assembler matches what joining then does.
        let preview = boundaries.assembler(encounterGapMilliseconds: 120_000, afterJoining: [identities[2].stableKey])
        XCTAssertEqual(try PendantVaultSessionPipeline(ledger: ledger, parser: FlashPageParser(), assembler: preview)
            .pageAudioOffsets(forEncounterKey: firstKey).map(\.startSeconds), [0, 0.02, 0.06, 0.08])
    }

    func testAnEncounterIsFoundByItsStartTime() throws {
        let vault = try makeRoot()
        defer { try? FileManager.default.removeItem(at: vault) }
        let ledger = try PendantPageLedger(rootURL: vault)
        // Two encounters ten minutes apart (sequences 0-1 and 2-3), and a third, separate recording group.
        let packets = try encodedPackets(frameSizes: [320, 320, 320, 320, 320])
        let identities = (0..<4).map { PendantPageIdentity(deviceID: "d", sessionID: "s", runID: "r", sequence: $0, pageIndex: $0) }
        let stranger = PendantPageIdentity(deviceID: "d", sessionID: "other", runID: "r", sequence: 0, pageIndex: 0)
        let times: [UInt64] = [1_000, 2_000, 700_000, 701_000]
        for (index, identity) in identities.enumerated() { _ = try ledger.ingest(opusPage(timestamp: times[index], opus: packets[index]), for: identity) }
        _ = try ledger.ingest(opusPage(timestamp: 1_500_000, opus: packets[4]), for: stranger)

        let pipeline = try PendantVaultSessionPipeline(ledger: ledger)
        XCTAssertEqual(pipeline.encounterKey(startingAt: Date(timeIntervalSince1970: 700)), identities[2].stableKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vault.appendingPathComponent("page-index.json").path), "the index is written the first time")
    }

    func testOneBadPageCostsOnlyItselfAndIsCountedAsLost() throws {
        let vault = try makeRoot(), exports = try makeRoot()
        defer { try? FileManager.default.removeItem(at: vault); try? FileManager.default.removeItem(at: exports) }
        let ledger = try PendantPageLedger(rootURL: vault)
        let packets = try encodedPackets(frameSizes: [320, 320, 320, 320])
        func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "d", sessionID: "s", runID: "r", sequence: n, pageIndex: n) }
        for n in 0..<4 { _ = try ledger.ingest(opusPage(timestamp: UInt64(1_000 + n * 20), opus: packets[n]), for: id(n)) }
        try ledger.markFailed(id(2), reason: "corrupt")

        let report = try PendantVaultSessionPipeline(ledger: ledger).describeForLibrary()
        let session = try XCTUnwrap(report.exportedSessions.first)
        XCTAssertEqual(report.exportedSessions.count, 1)
        XCTAssertEqual(session.lostPages, 1)
        XCTAssertEqual(session.pageOffsets.count, 3, "the three good pages of the burst are kept")
        let export = try PendantVaultSessionPipeline(ledger: ledger).exportEncounter(archiveID: session.archiveID, wavRootURL: exports)
        XCTAssertEqual(export.manifest.wavByteCount, 44 + 3 * 320 * 2)
    }

    private func page(_ sequence: Int, timestamp: UInt64) -> PendantSessionPage {
        let audio = FlashPageAudio(
            pcmOmni: nil, pcmDirectional: nil, pcmBeamforming: nil,
            codecBeamforming: Data([UInt8(sequence + 1)]), codecManualBeamforming: nil, pcmManualBeamforming: nil,
            didStartRecording: nil, didStopRecording: nil, codecType: 1,
            numFrames: 1, degreeArrival: nil, hasEncryptedCodecPayload: false
        )
        return PendantSessionPage(
            identity: PendantPageIdentity(deviceID: "device", sessionID: "session", runID: "run", sequence: sequence, pageIndex: sequence),
            summary: FlashPageSummary(timestamp: timestamp, bootUptime: nil, chunks: [FlashPageChunk(timeOffset: nil, audioData: audio)])
        )
    }

    private func encodedPackets(frameSizes: [Int]) throws -> [Data] {
        var error: Int32 = 0
        guard let encoder = opus_encoder_create(16_000, 1, OPUS_APPLICATION_AUDIO, &error) else {
            throw NSError(domain: "ConversationCuttingTests", code: Int(error))
        }
        defer { opus_encoder_destroy(encoder) }
        return try frameSizes.enumerated().map { frame, size in
            let input = (0..<size).map { Float(sin(Double($0 + frame * 7) * .pi * 2 / 32)) * 0.5 }
            var output = Array(repeating: UInt8.zero, count: OpusDecoder.maximumPacketBytes)
            let length = opus_encode_float(encoder, input, Int32(size), &output, Int32(output.count))
            guard length > 0 else { throw NSError(domain: "ConversationCuttingTests", code: Int(length)) }
            return Data(output.prefix(Int(length)))
        }
    }

    private func opusPage(timestamp: UInt64, opus: Data) -> Data {
        var audio = Data()
        appendVarint(4 << 3 | 2, to: &audio)
        appendVarint(UInt64(opus.count), to: &audio)
        audio.append(opus)
        appendVarint(10 << 3, to: &audio)
        appendVarint(1, to: &audio)
        appendVarint(11 << 3, to: &audio)
        appendVarint(1, to: &audio)

        var chunk = Data()
        appendVarint(2 << 3 | 2, to: &chunk)
        appendVarint(UInt64(audio.count), to: &chunk)
        chunk.append(audio)

        var page = Data()
        appendVarint(1 << 3, to: &page)
        appendVarint(timestamp, to: &page)
        appendVarint(3 << 3 | 2, to: &page)
        appendVarint(UInt64(chunk.count), to: &page)
        page.append(chunk)
        return page
    }

    private func appendVarint(_ value: UInt64, to data: inout Data) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConversationCuttingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

import Domain
import Foundation
import XCTest

@testable import PendantKit

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private actor RecordingProvider: SummaryBackend {
    var inputs: [String] = []
    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        inputs.append(transcript)
        return SummaryCompletion(text: #"{"summary":"Lunch"}"#, disposition: "test")
    }
}

private actor RejectJSON: OptionalLLMTransport {
    var requests = [URLRequest]()
    let revoke: @Sendable () async throws -> Void
    init(revoke: @escaping @Sendable () async throws -> Void) { self.revoke = revoke }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        try await revoke()
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
    }
}

final class RecordingAccessTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let row = LibraryRecording(
        title: "Lunch", source: .imported, mediaRelativePath: "lunch.wav",
        generatedArtifacts: [LibraryGeneratedArtifact(kind: "summary", text: "Talked about food")])
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testLocalQueueKeepsPrivateAudioButOnlineQueueAndExportsExcludeIt() throws {
        var hidden = row
        hidden.setPrivate(true)
        let other = LibraryRecording(
            title: "Open", source: .imported, mediaRelativePath: "open.wav",
            startedAt: row.startedAt.addingTimeInterval(-60))
        XCTAssertEqual(TranscriptionPolicy.next(in: [hidden, other], tried: [])?.id, hidden.id)
        XCTAssertEqual(TranscriptionPolicy.next(in: [hidden, other], tried: [], allowingPrivate: false)?.id, other.id)
        XCTAssertNil(TranscriptionPolicy.next(in: [hidden], tried: [], allowingPrivate: false))
        XCTAssertFalse(row.markdown().isEmpty)
        XCTAssertTrue(hidden.markdown().isEmpty)
        for part in LibraryExportPart.allCases { XCTAssertTrue(hidden.export(part, plain: true).isEmpty) }
    }

    func testBulkRetranscriptionSkipsPrivateAndMergedAudioExceptLocally() {
        var secret = row
        secret.setPrivate(true)
        secret.processingState = .ready
        let merged = LibraryRecording(title: "Old", source: .imported, mediaRelativePath: "old.wav")
        let open = LibraryRecording(title: "Open", source: .imported, mediaRelativePath: "open.wav")
        let rows = [secret, merged, open]
        let online = rows.filter { TranscriptionPolicy.eligible($0, allowingPrivate: false, hiddenIDs: [merged.id]) }
        XCTAssertEqual(online, [open])
        XCTAssertTrue(rows.allSatisfy { TranscriptionPolicy.eligible($0, allowingPrivate: true, hiddenIDs: [merged.id]) })
    }

    func testQueuedSummaryAndBulkExportRecheckTheLibraryIncludingMergedRows() async throws {
        let store = try LocalLibraryStore(rootURL: root)
        let access = RecordingAccess(root: root)
        let provider = RecordingProvider()
        let queued = row
        let other = LibraryRecording(title: "Merged", source: .imported)
        try await store.create(queued)
        try await store.create(other)
        let checked = provider.checking { try access.require([queued]) }
        try access.require([queued, other])
        try MergedRecordings(root: root).addAll([other.id], into: queued.id)
        try await store.update(id: queued.id) { $0.setPrivate(true) }
        XCTAssertThrowsError(try access.require([queued, other]))
        XCTAssertThrowsError(try access.require([other]))
        XCTAssertTrue(try access.shareable().isEmpty)
        do {
            _ = try await checked.completeSummary(system: "Summarize", transcript: "Edited text")
            XCTFail("A queued request must honor a later mark")
        } catch RecordingAccess.Denied.recording {}
        let sent = await provider.inputs
        XCTAssertTrue(sent.isEmpty)
        try await store.update(id: queued.id) { $0.setPrivate(false) }
        try access.require([queued])
        try await store.update(id: other.id) { $0.setPrivate(true) }
        XCTAssertThrowsError(try access.require([queued]), "A private source must hide its holder even during a partial merge")
        try await store.update(id: other.id) { $0.setPrivate(false) }
        try await store.update(id: queued.id) { $0.mediaRelativePath = "changed.wav" }
        XCTAssertThrowsError(try access.require([queued]))
        try Data("{".utf8).write(to: root.appendingPathComponent("library.json"))
        XCTAssertThrowsError(try access.require([other]))
    }

    func testMixedRecapExcludesPrivateInputAndInvalidatesCachedSources() async throws {
        let provider = RecordingProvider()
        var hidden = LibraryRecording(
            title: "Secret", source: .imported,
            generatedArtifacts: [LibraryGeneratedArtifact(kind: "summary", text: "Secret text")])
        hidden.setPrivate(true)
        hidden.decisions = ["Secret decision"]
        let empty = try await DayRecap.write([hidden], backend: provider)
        XCTAssertNil(empty)
        let result = try await DayRecap.write([row, hidden], backend: provider)
        let recap = try XCTUnwrap(result)
        let inputs = await provider.inputs
        XCTAssertEqual(inputs, [DayRecap.input([row])])
        XCTAssertEqual(recap.sources, [try XCTUnwrap(row.latestSummary?.id)])
        let day = Date()
        try recap.save(for: day, in: root)
        var edited = row
        edited.generatedArtifacts[0].text = "Edited"
        edited.setPrivate(true)
        XCTAssertFalse(recap.isCurrent(in: [edited]))
        DayRecap.prune(in: root, keeping: [edited])
        XCTAssertNil(DayRecap.load(for: day, in: root))
    }

    func testOriginChangesClearOnlyTheDraftCredentialAndCancellationRestoresTheSavedPair() throws {
        let saved = ProviderDraft(endpoint: "https://One.example/v1", model: "model", key: "first")
        var draft = saved
        draft.endpoint = "https://one.example:443/v2"
        XCTAssertEqual(draft.key, "first")
        for url in ["https://two.example/v1", "https://one.example:8443/v1", "https://user@one.example", "invalid"] {
            draft = saved
            draft.endpoint = url
            XCTAssertTrue(draft.key.isEmpty)
            XCTAssertNotEqual(draft.account, saved.account)
            XCTAssertNil(draft.configuration?.apiKey)
        }
        var local = ProviderDraft(endpoint: "https://localhost:8080", model: "test", key: "local")
        local.endpoint = "http://localhost:8080"
        XCTAssertTrue(local.key.isEmpty)
        XCTAssertNil(ProviderDraft.account(for: "http://remote.example"))
        XCTAssertEqual(saved.configuration?.apiKey, "first")
        draft = saved
        XCTAssertEqual(draft.configuration, saved.configuration)
    }

    func testHTTPFallbackRechecksPrivacyAndNeverSendsToAnUnappliedDraft() async throws {
        let store = try LocalLibraryStore(rootURL: root)
        let access = RecordingAccess(root: root)
        let queued = row
        try await store.create(queued)
        let transport = RejectJSON { try await store.update(id: queued.id) { $0.setPrivate(true) } }
        var draft = ProviderDraft(endpoint: "https://one.example/v1", model: "test", key: "first")
        let applied = try XCTUnwrap(draft.configuration)
        let backend = HTTPSummaryBackend(configuration: applied, provider: OptionalLLMProvider(transport: transport))
            .checking { try access.require([queued]) }
        draft.endpoint = "https://two.example/v1"
        do {
            _ = try await backend.complete(system: "Summarize", transcript: "Text")
            XCTFail("The fallback must stop after a privacy change")
        } catch RecordingAccess.Denied.recording {}
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.host, "one.example")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer first")
        XCTAssertNil(draft.configuration?.apiKey)
    }
}

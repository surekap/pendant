import Foundation
import XCTest
@testable import PendantKit

final class PendantStorageBufferTests: XCTestCase {
    func testDecodesStorageBufferAndIgnoresOtherResponseTypes() throws {
        let message = Self.makePendantAllMessage()
        let buffer = try XCTUnwrap(PendantStorageBufferParser.decode(from: message))
        XCTAssertEqual(buffer.ingestType, 1)
        XCTAssertEqual(buffer.session, 2)
        XCTAssertEqual(buffer.run, 3)
        XCTAssertEqual(buffer.sequence, 4)
        XCTAssertEqual(buffer.pageIndex, 5)
        XCTAssertEqual(buffer.flashPage, Data([0x08, 0x64]))
        XCTAssertEqual(buffer.pageError, 0)

        var statusOnly = Data()
        Self.bytesField(5, Data(), into: &statusOnly)
        XCTAssertNil(try PendantStorageBufferParser.decode(from: statusOnly))
    }

    func testIngestorStoresFlashPageIdempotently() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendantPageIngestorTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ingestor = try PendantPageIngestor(rootURL: root)
        let message = Self.makePendantAllMessage()

        let firstOptional = try await ingestor.ingest(message, deviceID: "device-01")
        let first = try XCTUnwrap(firstOptional)
        guard case .stored = first.result else { return XCTFail("Expected initial storage") }
        XCTAssertEqual(first.summary?.timestamp, 100)
        let countAfterFirst = await ingestor.recordCount()
        XCTAssertEqual(countAfterFirst, 1)
        let duplicateOptional = try await ingestor.ingest(message, deviceID: "device-01")
        let duplicate = try XCTUnwrap(duplicateOptional)
        guard case .duplicate = duplicate.result else { return XCTFail("Expected duplicate") }
        let countAfterDuplicate = await ingestor.recordCount()
        XCTAssertEqual(countAfterDuplicate, 1)
    }

    /// Regression: protobuf3 leaves zero-valued fields off the wire, so the first page of a burst
    /// (sequence 0) has no `seq` at all. It was rejected as "missingIdentityField", so those
    /// pages were never stored.
    func testIngestorStoresPagesWhoseZeroIdentityFieldsAreAbsent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendantPageIngestorTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ingestor = try PendantPageIngestor(rootURL: root)

        var storage = Data()
        Self.varintField(2, 2, into: &storage)   // session
        Self.varintField(3, 3, into: &storage)   // run
        // sequence (4) and page index (5) are 0, so they are not on the wire
        Self.bytesField(6, Data([0x08, 0x64]), into: &storage)
        var message = Data()
        Self.bytesField(2, storage, into: &message)

        let ingestionOptional = try await ingestor.ingest(message, deviceID: "device-01")
        let ingestion = try XCTUnwrap(ingestionOptional)
        guard case .stored(let record) = ingestion.result else { return XCTFail("Expected storage") }
        XCTAssertEqual(record.identity.sessionID, "2")
        XCTAssertEqual(record.identity.sequence, 0)
        XCTAssertEqual(record.identity.pageIndex, 0)
    }

    func testIngestorStillRejectsAStoragePageWithoutAFlashPage() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendantPageIngestorTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ingestor = try PendantPageIngestor(rootURL: root)
        var storage = Data()
        Self.varintField(2, 2, into: &storage)
        Self.varintField(7, 3, into: &storage)   // the pendant reported a page error and sent no page
        var message = Data()
        Self.bytesField(2, storage, into: &message)

        do {
            _ = try await ingestor.ingest(message, deviceID: "device-01")
            XCTFail("Expected a device page error")
        } catch {
            XCTAssertEqual(error as? PendantPageIngestorError, .deviceReportedPageError(3))
        }
    }

    /// One storage page as the pendant sends it. Also used by `PendantIDStoreTests` and `LivePageWindowTests`.
    static func makePendantAllMessage(sequence: UInt64 = 4, pageIndex: UInt64 = 5) -> Data {
        var storage = Data()
        varintField(1, 1, into: &storage)
        varintField(2, 2, into: &storage)
        varintField(3, 3, into: &storage)
        varintField(4, sequence, into: &storage)
        varintField(5, pageIndex, into: &storage)
        bytesField(6, Data([0x08, 0x64]), into: &storage)
        varintField(7, 0, into: &storage)
        var message = Data()
        bytesField(2, storage, into: &message)
        return message
    }

    private static func varintField(_ field: UInt64, _ value: UInt64, into data: inout Data) {
        appendVarint(field << 3, into: &data)
        appendVarint(value, into: &data)
    }

    private static func bytesField(_ field: UInt64, _ value: Data, into data: inout Data) {
        appendVarint((field << 3) | 2, into: &data)
        appendVarint(UInt64(value.count), into: &data)
        data.append(value)
    }

    private static func appendVarint(_ value: UInt64, into data: inout Data) {
        var remaining = value
        while remaining >= 0x80 {
            data.append(UInt8(remaining & 0x7f) | 0x80)
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }
}

import Domain
import Foundation
import XCTest

final class PhoneLinkTests: XCTestCase {
    private let key = String(repeating: "0a", count: 32)

    func testLinkCodeComesBack() throws {
        let code = PhoneLinkCode(host: "100.64.0.1", port: 8765, key: key)
        XCTAssertEqual(code.text, "pendant-link:1?host=100.64.0.1&port=8765&key=\(key)")
        XCTAssertEqual(PhoneLinkCode(code.text), code)
        XCTAssertEqual(PhoneLinkCode("  \(code.text)\n"), code, "a pasted code can have space around it")
        XCTAssertNotNil(PhoneLinkCode("pendant-link:1?host=127.0.0.1&port=8765&key=\(key)"))
    }

    func testWrongLinkCodesAreRefused() {
        for text in [
            "", "https://example.com", "pendant-link:2?host=100.64.0.1&port=8765&key=\(key)",
            "pendant-link:1?host=192.168.1.2&port=8765&key=\(key)", "pendant-link:1?host=100.128.0.1&port=8765&key=\(key)",
            "pendant-link:1?host=example.com&port=8765&key=\(key)", "pendant-link:1?host=100.64.0.1&port=0&key=\(key)",
            "pendant-link:1?host=100.64.0.1&port=65536&key=\(key)", "pendant-link:1?host=100.64.0.1&port=+80&key=\(key)",
            "pendant-link:1?host=100.64.0.1&port=8765&key=short", "pendant-link:1?host=100.64.0.1&port=8765",
            "pendant-link:1?host=100.64.0.1&host=100.64.0.2&port=8765&key=\(key)",
            "pendant-link:1?host=100.64.0.1&port=8765&key=\(key)&more=1"
        ] { XCTAssertNil(PhoneLinkCode(text), text) }
    }

    func testTailscaleRange() {
        for good in ["100.64.0.0", "100.127.255.255", "100.100.1.2"] { XCTAssertTrue(PhoneLinkCode.isTailscale(good), good) }
        for bad in ["100.63.255.255", "100.128.0.0", "10.0.0.1", "100.64.0", "100.64.0.1.1", "100.064.0.1", "100.64.0.256", "0.0.0.0", ""] {
            XCTAssertFalse(PhoneLinkCode.isTailscale(bad), bad)
        }
    }

    func testNewKeysAreKeysAndDiffer() {
        XCTAssertTrue(PhoneLinkCode.isKey(PhoneLinkCode.newKey()))
        XCTAssertNotEqual(PhoneLinkCode.newKey(), PhoneLinkCode.newKey())
    }

    func testEveryEditComesBackWithDatesAsSeconds() throws {
        let item = ActionItem(text: "Call", recordingID: UUID())
        let edits: [PhoneEdit] = [
            .title(old: "a", new: "b"), .notes(old: "", new: "n"), .tags(added: ["x"], removed: ["y"]),
            .task(old: nil, new: item), .task(old: item, new: nil), .speakerName(label: "Speaker 1", old: nil, new: "A"),
            .delete(seenUpdatedAt: Date(timeIntervalSince1970: 5), seenEndedAt: nil)
        ]
        let changes = edits.map { PhoneChange(recordingID: UUID(), madeAt: Date(timeIntervalSince1970: 1_000), edit: $0) }
        let data = try PhoneLink.encoder.encode(changes)
        XCTAssertEqual(try PhoneLink.decoder.decode([PhoneChange].self, from: data), changes)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"madeAt\":1000"))
        // The form of the messages is part of the contract.
        XCTAssertEqual(String(decoding: try PhoneLink.encoder.encode(edits[0]), as: UTF8.self), #"{"title":{"new":"b","old":"a"}}"#)
    }
}

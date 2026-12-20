import Foundation
import XCTest
@testable import PendantKit

final class PageBundleTests: XCTestCase {
    private func page(_ index: Int, _ text: String = "page") -> BundledPage {
        let data = Data("\(text) \(index)".utf8)
        return BundledPage(name: "1/2/\(index)-\(index).raw", sha256: PendantPageLedger.sha256Hex(data), data: data)
    }

    func testPagesComeBack() throws {
        let pages = (0..<5).map { page($0) } + [BundledPage(name: "1/2/9-9.raw", sha256: PendantPageLedger.sha256Hex(Data()), data: Data())]
        let decoded = try PageBundle.decode(PageBundle.encode(pages))
        XCTAssertEqual(decoded, pages)
        XCTAssertTrue(decoded.allSatisfy(\.sha256Matches))
        XCTAssertEqual(try PageBundle.decode(PageBundle.encode([])), [])
    }

    func testFormat() throws {
        let data = Data("abc".utf8)
        let bundle = try PageBundle.encode([BundledPage(name: "1/2/3-4.raw", sha256: "ff", data: data)])
        let header = #"{"bytes":3,"name":"1/2/3-4.raw","sha256":"ff"}"#
        XCTAssertEqual(bundle, Data("PNDB1\n".utf8) + Data([0, 0, 0, UInt8(header.utf8.count)]) + Data(header.utf8) + data)
    }

    /// Also a slice of a larger buffer, whose first index is not 0.
    func testEveryCutOffBundleIsRefused() throws {
        let one = try PageBundle.encode([page(0)]), bundle = try PageBundle.encode([page(0), page(1)])
        for length in 0..<bundle.count where length != one.count && length != PageBundle.magic.count {
            XCTAssertThrowsError(try PageBundle.decode(bundle.prefix(length)), "\(length)")
        }
        XCTAssertEqual(try PageBundle.decode((Data([1, 2, 3]) + bundle).dropFirst(3)).count, 2)
        XCTAssertThrowsError(try PageBundle.decode(bundle + Data([0])))
    }

    func testNonsenseIsRefused() {
        let magic = PageBundle.magic
        for data in [Data(), Data("PNDB2\n".utf8), magic + Data([0xff, 0xff, 0xff, 0xff]), magic + Data([0, 0, 0, 2]) + Data("{}".utf8),
                     magic + Data([0, 0, 0, 41]) + Data(#"{"name":"1/2/3-4.raw","sha256":"","bytes":-1}"#.utf8)] {
            XCTAssertThrowsError(try PageBundle.decode(data))
        }
    }

    func testLimits() throws {
        XCTAssertThrowsError(try PageBundle.encode((0...PageBundle.maximumPages).map { page($0) })) { XCTAssertEqual($0 as? PageBundleError, .tooManyPages) }
        let large = BundledPage(name: "1/2/3-4.raw", sha256: "", data: Data(count: PageBundle.maximumBytes))
        XCTAssertThrowsError(try PageBundle.encode([large])) { XCTAssertEqual($0 as? PageBundleError, .tooLarge) }
        XCTAssertThrowsError(try PageBundle.decode(Data(count: PageBundle.maximumBytes + 1))) { XCTAssertEqual($0 as? PageBundleError, .tooLarge) }
    }

    func testTheNumberThatFitsReallyFits() throws {
        XCTAssertEqual(PageBundle.count(thatFits: []), 0)
        XCTAssertEqual(PageBundle.count(thatFits: Array(repeating: 10, count: 1_000)), PageBundle.maximumPages)
        let count = PageBundle.count(thatFits: Array(repeating: 30_000, count: 1_000))
        let pages = (0..<count).map { BundledPage(name: "\(Int.max)/\(Int.max)/\(Int.max)-\($0).raw", sha256: String(repeating: "a", count: 64), data: Data(count: 30_000)) }
        XCTAssertGreaterThan(count, 100)
        XCTAssertNoThrow(try PageBundle.encode(pages))
    }

    func testNames() {
        let identity = PendantPageIdentity(deviceID: "P", sessionID: "17", runID: "0", sequence: 3, pageIndex: 250)
        XCTAssertEqual(PageName.text(for: identity), "17/0/3-250.raw")
        XCTAssertEqual(PageName.identity("17/0/3-250.raw", pendantID: "P"), identity)
        XCTAssertNotNil(PageName.identity("\(Int.max)/0/3-250.raw", pendantID: "P"))
        for bad in ["", "1/2/3-4", "1/2/3.raw", "01/2/3-4.raw", "1/2/3-04.raw", "+1/2/3-4.raw", "-1/2/3-4.raw", "1/2/3--4.raw", "../2/3-4.raw", "1/2/3-4.raw\n",
                    "/1/2/3-4.raw", "1/2/3-4.raw/", "1//3-4.raw", "99999999999999999999/2/3-4.raw", "1/2/٣-4.raw", "1/2/3-4.raw.raw"] {
            XCTAssertNil(PageName.identity(bad, pendantID: "P"), bad)
        }
    }
}

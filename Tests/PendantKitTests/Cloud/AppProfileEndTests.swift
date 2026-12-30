import Foundation
import XCTest
@testable import PendantKit

final class AppProfileEndTests: XCTestCase {
    private let end = Date(timeIntervalSince1970: 1_830_000_000)

    func testReadsTheLastDayInsideTheSignedData() throws {
        let list = try PropertyListSerialization.data(fromPropertyList: ["Name": "a", "ExpirationDate": end], format: .xml, options: 0)
        XCTAssertEqual(AppProfileEnd.date(in: Data([0x30, 0x82, 0xFF]) + list + Data([0, 1, 0xA0])), end)
    }

    func testOtherDataHasNoLastDay() throws {
        XCTAssertNil(AppProfileEnd.date(in: Data()))
        XCTAssertNil(AppProfileEnd.date(in: Data("</plist><?xml".utf8)))
        XCTAssertNil(AppProfileEnd.date(in: try PropertyListSerialization.data(fromPropertyList: ["Name": "a"], format: .xml, options: 0)))
    }

    func testWarnsSixtyDaysBeforeAndNotEarlier() {
        XCTAssertNil(AppProfileEnd.warning(end: nil, now: end))
        XCTAssertNil(AppProfileEnd.warning(end: end, now: end.addingTimeInterval(-61 * 86_400)))
        XCTAssertNotNil(AppProfileEnd.warning(end: end, now: end.addingTimeInterval(-60 * 86_400)))
        XCTAssertNotNil(AppProfileEnd.warning(end: end, now: end.addingTimeInterval(86_400)), "an app that is still open")
    }
}

import XCTest
@testable import Domain

final class AppIdentityTests: XCTestCase {
    func testLibraryRootIsSeparateFromTheOriginalApp() {
        XCTAssertTrue(AppIdentity.libraryRoot(environment: [:]).path.hasSuffix("/Library/Application Support/Pendant"))
        XCTAssertEqual(AppIdentity.libraryRoot(environment: ["LESSLIMITLESS_LIBRARY": "/tmp/x"]).path, "/tmp/x")
    }

    func testNames() {
        XCTAssertEqual(AppIdentity.displayName, "Pendant")
        XCTAssertEqual(AppIdentity.bundleIdentifier, "capital.sureka.pendant")
        XCTAssertEqual(AppIdentity.libraryFolderName, "Pendant")
    }
}

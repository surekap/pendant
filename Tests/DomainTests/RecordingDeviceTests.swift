import Domain
import XCTest

final class RecordingDeviceTests: XCTestCase {
    func testTheDeviceAndTheRestOfTheName() {
        func parts(_ source: RecordingSource) -> [String?] { [source.device, source.detail, source.displayName] }
        XCTAssertEqual(parts(.pendant(deviceName: "Pendant")), ["Pendant", nil, "Pendant"])
        XCTAssertEqual(parts(.pendant(deviceName: "")), ["Pendant", nil, "Pendant"])
        XCTAssertEqual(parts(.pendant(deviceName: "Blue")), ["Pendant", "Blue", "Pendant · Blue"])
        XCTAssertEqual(parts(.macApplication(name: "Zoom")), ["Mac", "Zoom", "Mac · Zoom"])
        XCTAssertEqual(parts(.systemAudio), ["Mac", "System Audio", "Mac · System Audio"])
        XCTAssertEqual(parts(.imported), ["Imported", nil, "Imported"])
    }

    func testTheTagShowsTheDeviceOfAnImportedRecordingAndIsShortForOthers() {
        func tag(_ source: RecordingSource, device: String? = nil, path: String? = nil) -> String {
            LibraryRecording(title: "x", source: source, mediaRelativePath: path, device: device).deviceTag
        }
        XCTAssertEqual(tag(.imported, device: "Glasses"), "Glasses")
        XCTAssertEqual(tag(.imported, path: "Plaud/a.m4a"), "Plaud")
        XCTAssertEqual(tag(.imported), "Imported")
        XCTAssertEqual(tag(.macApplication(name: "Zoom")), "Mac")
        XCTAssertEqual(tag(.pendant(deviceName: "Blue")), "Pendant")
    }
}

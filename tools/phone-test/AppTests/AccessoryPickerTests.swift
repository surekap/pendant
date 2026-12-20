import AccessorySetupKit
import PendantKit
import XCTest
@testable import PendantPhoneTest

@MainActor
final class AccessoryPickerTests: XCTestCase {
    /// iOS ends the app when the picker opens with a value that is not in Info.plist.
    func testTheInfoPlistAndTheDescriptorsHaveTheSameValues() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        func listed(_ key: String) -> [String] { (info[key] as? [String] ?? []).sorted() }
        for pairs in [true, false] {
            let all = AccessoryPicker.descriptors(pairs: pairs)
            XCTAssertEqual(all.compactMap { $0.bluetoothServiceUUID?.uuidString }.sorted(), listed("NSAccessorySetupBluetoothServices"))
            XCTAssertEqual(all.map(\.bluetoothCompanyIdentifier.rawValue).filter { $0 != 0 }.map { String(format: "%04X", $0) }.sorted(),
                           listed("NSAccessorySetupBluetoothCompanyIdentifiers"))
            XCTAssertEqual(all.compactMap(\.bluetoothNameSubstring).sorted(), listed("NSAccessorySetupBluetoothNames"))
        }
    }

    func testThePendantIsFoundByItsServiceOrByItsNameAndCompany() {
        for pairs in [true, false] {
            let all = AccessoryPicker.descriptors(pairs: pairs)
            XCTAssertEqual(all.map { AccessoryPicker.fields(of: $0) }, ["service=yes company=no name=no", "service=no company=yes name=yes"])
            XCTAssertEqual(all.first?.bluetoothServiceUUID?.uuidString, PendantUUIDs.audioService)
            XCTAssertEqual(all.last?.bluetoothCompanyIdentifier.rawValue, 0xFFFF)
            XCTAssertEqual(all.last?.bluetoothNameSubstring, "Pendant")
            XCTAssertEqual(all.map { $0.supportedOptions.contains(.bluetoothPairingLE) }, [pairs, pairs])
        }
        XCTAssertEqual(AccessoryPicker.fields(of: ASDiscoveryDescriptor()), "service=no company=no name=no")
    }

    func testASecondReportDoesNotDisturbTheFirst() {
        let first = UUID(), second = UUID()
        var added = FirstAdded()
        XCTAssertTrue(added.accepts(first))
        XCTAssertFalse(added.accepts(first))
        XCTAssertFalse(added.accepts(second))
        added.keep(ifIn: [first])
        XCTAssertFalse(added.accepts(second), "another accessory was removed")
        added.keep(ifIn: [second])
        XCTAssertTrue(added.accepts(second), "the first one was removed")
        added.forget()
        XCTAssertTrue(added.accepts(second), "the picker was shown again")
    }
}

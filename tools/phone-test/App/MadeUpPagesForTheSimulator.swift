#if targetEnvironment(simulator)
import Foundation
import PendantKit

/// The simulator has no Bluetooth. Start the app with `-madeUpPages <count> -madeUpFrom <number>` to store made-up pages.
enum MadeUpPagesForTheSimulator {
    static func store(in ledger: PendantPageLedger, pendantID: String) {
        let first = UserDefaults.standard.integer(forKey: "madeUpFrom")
        for number in first..<(first + UserDefaults.standard.integer(forKey: "madeUpPages")) {
            let page = PendantPageIdentity(deviceID: pendantID, sessionID: "1", runID: "2", sequence: number, pageIndex: number)
            let bytes = Data((0..<4_000).map { UInt8(truncatingIfNeeded: $0 &* (number + 1)) })
            _ = try? ledger.ingest(bytes, for: page, receivedAt: .now)
        }
    }
}
#endif

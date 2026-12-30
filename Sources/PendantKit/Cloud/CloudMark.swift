import Crypto
import Domain
import Foundation

/// What an iPhone with a link code puts into its calls when iCloud helps. The Mac refuses an old code there too: a person who
/// removed the iPhone on the Mac must not find it back through iCloud. It goes only inside the seal.
public enum CloudMark {
    public static let header = "X-Link-Mark"
    public static func of(_ key: String) -> String {
        SHA256.hash(data: Data("chinwaggle link \(key)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

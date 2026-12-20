import Foundation

/// When the signature of the app ends. After that, iOS does not start the app any more.
struct Signature: Equatable {
    let start: Date?, end: Date

    /// From the profile inside the app. The simulator has none.
    static let own: Signature? = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }.flatMap(Signature.init)

    init(start: Date?, end: Date) { (self.start, self.end) = (start, end) }

    /// The file is a signed message with a property list in it.
    init?(_ profile: Data) {
        guard let from = profile.range(of: Data("<?xml".utf8)), let to = profile.range(of: Data("</plist>".utf8), in: from.lowerBound..<profile.endIndex),
              let list = try? PropertyListSerialization.propertyList(from: profile[from.lowerBound..<to.upperBound], format: nil) as? [String: Any],
              let end = list["ExpirationDate"] as? Date else { return nil }
        self.init(start: list["CreationDate"] as? Date, end: end)
    }

    /// A free account signs for 7 days, a paid one for a year.
    var warning: Date {
        let isLong = start.map { end.timeIntervalSince($0) > 30 * 86_400 } ?? false
        return end.addingTimeInterval((isLong ? -14 : -3) * 86_400)
    }
}

extension AppModel { var signature: Signature? { Signature.own } }

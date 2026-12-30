import Foundation

/// The last day of the profile in a Mac app with the rights for iCloud. After it, macOS does not open the app any more,
/// also when the iCloud link is off. An app that does not open cannot say why, so it must say it before.
public enum AppProfileEnd {
    /// Early enough for the certificate too, which can end some weeks before the profile.
    public static let warnBefore: TimeInterval = 60 * 86_400

    /// The profile is signed data with a property list inside, as plain text.
    public static func date(in profile: Data) -> Date? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let list = try? PropertyListSerialization.propertyList(from: Data(profile[start.lowerBound..<end.upperBound]), format: nil) as? [String: Any]
        else { return nil }
        return list["ExpirationDate"] as? Date
    }

    public static func warning(end: Date?, now: Date, calendar: Calendar = .current) -> String? {
        guard let end, now >= end.addingTimeInterval(-warnBefore) else { return nil }
        var style = Date.FormatStyle(date: .long, time: .omitted)
        (style.calendar, style.timeZone) = (calendar, calendar.timeZone)
        return "This copy of the app stops opening on \(end.formatted(style)). Install a new build before that day. Nothing is lost: the recordings stay on the iPhone and on this Mac."
    }

    #if os(macOS)
    /// Nil in a build without a profile. Such an app has no last day.
    public static let ofThisApp: Date? = (try? Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile"))).flatMap(date(in:))
    #endif
}

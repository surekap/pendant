import Foundation

/// What the Mac shows about the iPhone. Kept across launches.
public struct PhoneContact: Codable, Equatable, Sendable {
    public private(set) var last: Date?
    private var pages = 0
    private var pagesAt: Date?

    /// The last time that new audio came.
    public var lastPages: Date? { pagesAt }

    public init() {}

    public mutating func note(newPages: Int = 0, at now: Date, calendar: Calendar = .current) {
        last = now
        guard newPages > 0 else { return }
        pages = pagesToday(now: now, calendar: calendar) + newPages
        pagesAt = now
    }

    public func pagesToday(now: Date, calendar: Calendar = .current) -> Int {
        pagesAt.map { calendar.isDate($0, inSameDayAs: now) } == true ? pages : 0
    }

    public static let defaultsKey = "Pendant.phoneContact"
    public static func load(from defaults: UserDefaults) -> PhoneContact {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(PhoneContact.self, from: $0) } ?? PhoneContact()
    }
    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

import Foundation

/// How far back the assistant can look in the recordings. The person chooses it for each company.
public enum AssistantReach: String, Codable, CaseIterable, Comparable, Sendable {
    case twoDays, week, month, everything

    /// For the picker.
    public var name: String {
        switch self {
        case .twoDays: "2 days"
        case .week: "1 week"
        case .month: "1 month"
        case .everything: "Everything"
        }
    }

    /// After "recordings".
    public var words: String {
        switch self {
        case .twoDays: "of the last 48 hours"
        case .week: "of the last 7 days"
        case .month: "of the last 30 days"
        case .everything: "of any age"
        }
    }

    public func begin(at now: Date) -> Date {
        switch self {
        case .twoDays: now.addingTimeInterval(-48 * 3_600)
        case .week: now.addingTimeInterval(-7 * 86_400)
        case .month: now.addingTimeInterval(-30 * 86_400)
        case .everything: .distantPast
        }
    }

    public static func < (one: Self, other: Self) -> Bool { allCases.firstIndex(of: one)! < allCases.firstIndex(of: other)! }
}

/// What one session may read.
public enum AssistantAccess: Equatable, Sendable {
    case nothing
    case recordings(AssistantReach)
    /// Only this recording, which the person attached.
    case one(UUID)
}

/// How the person gets an answer.
public enum AssistantForm: String, Sendable { case written, spoken }

import Foundation

/// The one line of the status chip on the iPhone, and Wag's mood for it. The first fact that is true wins:
/// a problem comes before everything else, and it never gets a cheerful mood.
public struct PhoneStatus: Equatable, Sendable {
    public let mood: WagMood
    public let text: String
    /// The chip shows a warning sign.
    public let isProblem: Bool

    public static func pick(problems: Int, hasLink: Bool, macReached: Bool, pendantReady: Bool, macCollects: Bool) -> PhoneStatus {
        if problems > 0 { return PhoneStatus(mood: .macNotReached, text: problems == 1 ? "1 problem" : "\(problems) problems", isProblem: true) }
        if !hasLink { return PhoneStatus(mood: .noDevice, text: "Not linked with the Mac", isProblem: false) }
        if !macReached { return PhoneStatus(mood: .macNotReached, text: "Mac not reached", isProblem: false) }
        if macCollects { return PhoneStatus(mood: .listening, text: "The Mac collects", isProblem: false) }
        if pendantReady { return PhoneStatus(mood: .hello, text: "Pendant connected", isProblem: false) }
        return PhoneStatus(mood: .noDevice, text: "No Pendant connected", isProblem: false)
    }
}

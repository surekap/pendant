import Foundation

/// The log of this run. Events before the first unlock are kept in memory until the file can be opened.
@MainActor
final class Journal: ObservableObject {
    @Published private(set) var recent: [String] = []
    private(set) var log: EventLog?
    private var early: [(text: String, date: Date)] = []
    /// Names and IDs that must not get into the log.
    private var hidden: Set<String> = []

    func hide(_ word: String?) { if let word { hidden.insert(word) } }
    func hide(name: String?) { if let name, LogText.isPrivate(name) { hide(name) } }

    func note(_ event: String, at date: Date = .now) {
        let text = LogText.clean(event, hiding: hidden.sorted { $0.count > $1.count })
        guard log != nil else { return early.append((text, date)) }
        log?.add(text, at: date)
        recent = log?.lines.suffix(40).map(\.text).reversed() ?? []
    }

    func open(folder: URL) {
        guard log == nil else { return }
        do {
            log = try EventLog.open(in: folder)
        } catch {
            return note("the log could not be opened: \(ErrorKind.name(error))")
        }
        let last = log?.lines.last?.text.split(separator: " ").dropFirst().first
        if let reason = log?.note { note(reason) }
        let waiting = early
        early = []
        if let last { note("last event of the run before: \(last)") }
        for event in waiting { note(event.text, at: event.date) }
    }

    func sent(through number: Int) { log?.sent(through: number) }
}

/// A short name for an error. The texts of the system can hold addresses.
enum ErrorKind {
    static func name(_ error: any Error) -> String {
        guard let error = error as? URLError else {
            let other = error as NSError
            if other.domain == CloudRequests.domain, CloudRequests.kinds.indices.contains(other.code) { return "icloud-\(CloudRequests.kinds[other.code])" }
            return "\(other.domain)-\(other.code)"
        }
        return switch error.code {
        case .notConnectedToInternet: "no-network"
        case .dataNotAllowed: "mobile-data-off"
        case .cannotConnectToHost: "cannot-connect"
        case .networkConnectionLost: "connection-lost"
        case .timedOut: "timed-out"
        case .appTransportSecurityRequiresSecureConnection: "http-not-allowed"
        case .backgroundSessionWasDisconnected: "background-session-disconnected"
        case .cancelled: "cancelled"
        default: "url-error\(error.errorCode)"
        }
    }

    /// iOS says why it ended a background upload.
    static func cancelReason(_ error: any Error) -> String {
        switch (error as NSError).userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int {
        case NSURLErrorCancelledReasonUserForceQuitApplication: "cancelled-by-force-quit"
        case NSURLErrorCancelledReasonBackgroundUpdatesDisabled: "cancelled-background-refresh-off"
        case NSURLErrorCancelledReasonInsufficientSystemResources: "cancelled-no-resources"
        default: "cancelled"
        }
    }
}

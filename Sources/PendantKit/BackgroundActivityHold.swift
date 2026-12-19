import Foundation

/// Holds one activity while the pendant is connected, so macOS does not put a windowless app to sleep (App Nap)
/// and stop its timers. The caller chooses the kind of activity; this type only makes sure there is at most one,
/// and that it ends.
@MainActor
public final class BackgroundActivityHold {
    private let begin: () -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private var token: NSObjectProtocol?

    public init(begin: @escaping () -> NSObjectProtocol, end: @escaping (NSObjectProtocol) -> Void) {
        self.begin = begin
        self.end = end
    }

    public var isHolding: Bool { token != nil }

    public func setHolding(_ holding: Bool) {
        if holding, token == nil {
            token = begin()
        } else if !holding, let current = token {
            token = nil
            end(current)
        }
    }
}

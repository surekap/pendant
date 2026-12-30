import Foundation

public extension LibraryRecording {
    /// What recorded it, for the tag. Only shown: nothing may be decided by it.
    var deviceName: String {
        guard case .imported = source else { return source.displayName }
        // Recordings that came from Plaud before there were devices have only their folder.
        return device ?? (mediaRelativePath?.hasPrefix("Plaud/") == true ? "Plaud" : source.displayName)
    }

    /// The short name for the tag in the lists, such as "Mac" and not "Mac · Zoom".
    var deviceTag: String {
        if case .imported = source { return deviceName }
        return source.device
    }

    /// The title until a summary or a person gives another one.
    static func firstTitle(device: String) -> String { "\(device) recording" }
}

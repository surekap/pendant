import Foundation

/// Lets one copy of the app at a time work on a library folder. Two copies would each save their own list of pages,
/// and both would talk to the Pendant. The system releases the lock when the process ends, also after a crash.
public final class LibraryLock {
    public static let fileName = ".pendant-app.lock"
    private let file: Int32

    private init(file: Int32) { self.file = file }
    deinit { close(file) }

    public enum Result {
        /// Keep the lock for as long as the app runs.
        case held(LibraryLock)
        case usedByAnotherCopy
        /// The lock cannot be made here, for example on a disk that has no locks. This says nothing about another copy.
        case unavailable
    }

    public static func take(in folder: URL) -> Result {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Closed in programs that the app starts, or they would keep the lock after the app ended.
        let file = open(folder.appendingPathComponent(fileName).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else { return .unavailable }
        if flock(file, LOCK_EX | LOCK_NB) == 0 { return .held(LibraryLock(file: file)) }
        let used = errno == EWOULDBLOCK
        close(file)
        return used ? .usedByAnotherCopy : .unavailable
    }

    /// Waits a moment for a copy that is just quitting.
    public static func take(in folder: URL, waiting seconds: TimeInterval) -> Result {
        let end = Date().addingTimeInterval(seconds)
        while true {
            let result = take(in: folder)
            guard case .usedByAnotherCopy = result, Date() < end else { return result }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}

import Foundation

/// Puts files on the disk itself, so that a power cut cannot take them. `fsync` only hands the data to the drive,
/// which may still hold it in its own memory. `F_FULLFSYNC` also makes the drive write out everything it was handed
/// before. So many files need one `fsync` each, and then one `F_FULLFSYNC`.
package struct DiskFlush: Sendable {
    /// Hands a file or a folder to the drive.
    package var handOver: @Sendable (URL) throws -> Void
    /// Hands a file over and makes the drive write everything it holds.
    package var writeOut: @Sendable (URL) throws -> Void

    package static let disk = DiskFlush(
        handOver: { url in try open(url) { fsync($0) } },
        writeOut: { url in
            #if canImport(Darwin)
            try open(url) { fcntl($0, F_FULLFSYNC) }
            #else
            try open(url) { fsync($0) } // Linux: `fsync` also makes the drive write out
            #endif
        }
    )

    package init(handOver: @escaping @Sendable (URL) throws -> Void, writeOut: @escaping @Sendable (URL) throws -> Void) {
        (self.handOver, self.writeOut) = (handOver, writeOut)
    }

    private static func open(_ url: URL, _ work: (Int32) -> Int32) throws {
        let file = url.path.withCString { openForReading($0) }
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(file) }
        while work(file) == -1 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
}

private func openForReading(_ path: UnsafePointer<CChar>) -> Int32 { open(path, O_RDONLY | O_CLOEXEC) }

import Foundation

public enum FreeDisk {
    /// Free space on the volume of `url`, or nil when it cannot be read.
    public static func bytes(at url: URL) -> Int64? {
        // A `URL` keeps the resource values it has read, so a second read through the same value gives the first
        // number again. A new URL from the path has no cache, and the call below clears any that remains.
        var fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        fresh.removeAllCachedResourceValues()
        let values = try? fresh.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

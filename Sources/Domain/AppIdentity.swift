import Foundation

/// Names and locations that make this fork a separate app from the original Less Limitless.
public enum AppIdentity {
    public static let displayName = "Pendant"
    public static let bundleIdentifier = "capital.sureka.pendant"
    public static let libraryFolderName = "Pendant"

    /// The library folder. `LESSLIMITLESS_LIBRARY` selects another folder, for screenshots and tests.
    public static func libraryRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["LESSLIMITLESS_LIBRARY"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(libraryFolderName, isDirectory: true)
    }
}

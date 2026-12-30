import Foundation

/// The messages between the iPhone app and the Mac app. The iPhone always starts the contact. The whole contract is in
/// CLAUDE.md ("The iPhone link"). Both apps are built from these types, so a change here must go into both.
public enum PhoneLink {
    public static let version = 1
    public static let defaultPort = 8765
    /// The largest body of any request. The log has a smaller one.
    public static let maximumBodyBytes = 4 * 1024 * 1024
    public static let maximumLogBytes = 1024 * 1024
    public static let maximumChanges = 500

    /// Dates are seconds since 1970.
    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

public struct HelloAnswer: Codable, Equatable, Sendable {
    public var version: Int
    public var pendantID: String
    /// The Mac still collects from the Pendant itself. Then the iPhone must not.
    public var macCollects: Bool
    /// The name of this Mac in the iCloud link. Nil while it does not use iCloud, and from an older Mac app.
    public var mac: String?

    public init(version: Int = PhoneLink.version, pendantID: String, macCollects: Bool, mac: String? = nil) {
        self.version = version
        self.pendantID = pendantID
        self.macCollects = macCollects
        self.mac = mac
    }
}

/// One answer for each page of the bundle, in the same order.
public struct PagesAnswer: Codable, Equatable, Sendable {
    public var pages: [PageAnswer]
    public init(pages: [PageAnswer]) { self.pages = pages }
}

public struct PageAnswer: Codable, Equatable, Sendable {
    public enum Problem {
        /// Another page has this name. The Mac kept this one beside it, and a person must look at it.
        public static let conflict = "conflict"
        /// The bytes do not match the hash that came with them.
        public static let badHash = "badHash"
        public static let badName = "badName"
        /// The Mac could not write the page. Send it again later.
        public static let notStored = "notStored"
    }

    public var name: String
    /// The hash of the page on the Mac's disk. Only there when the page is stored.
    public var sha256: String?
    public var problem: String?

    public init(name: String, sha256: String? = nil, problem: String? = nil) {
        self.name = name
        self.sha256 = sha256
        self.problem = problem
    }
}

public struct LibrarySnapshot: Codable, Equatable, Sendable {
    /// The same text as the `ETag`, with its quotation marks.
    public var revision: String
    /// Without voice prints: those stay on the Mac.
    public var recordings: [LibraryRecording]
    /// "<session>/<run>" and the highest page index of it that the Mac's import has seen.
    public var importedPages: [String: Int]

    public init(revision: String, recordings: [LibraryRecording], importedPages: [String: Int]) {
        self.revision = revision
        self.recordings = recordings
        self.importedPages = importedPages
    }
}

/// One change that the user made on the iPhone. The same `id` has effect one time.
public struct PhoneChange: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var recordingID: UUID
    public var madeAt: Date
    /// `updatedAt` of the recording in the library from the Mac that the user saw. After a new transcription, "Speaker 1"
    /// can be another person, and this tells which one the user meant. Nil: not known.
    public var seenUpdatedAt: Date?
    public var edit: PhoneEdit

    public init(id: UUID = UUID(), recordingID: UUID, madeAt: Date = Date(), seenUpdatedAt: Date? = nil, edit: PhoneEdit) {
        self.id = id
        self.recordingID = recordingID
        self.madeAt = madeAt
        self.seenUpdatedAt = seenUpdatedAt
        self.edit = edit
    }
}

/// Each edit has the value that the user saw before it, so that the Mac can tell whether it changed there too.
public enum PhoneEdit: Codable, Equatable, Sendable {
    case title(old: String, new: String)
    case notes(old: String, new: String)
    case tags(added: [String], removed: [String])
    /// `old` nil: added. `new` nil: removed.
    case task(old: ActionItem?, new: ActionItem?)
    /// `label` is the one in the transcript ("Speaker 1"). `new` nil or blank: no name.
    case speakerName(label: String, old: String?, new: String?)
    case delete(seenUpdatedAt: Date, seenEndedAt: Date?)
}

public struct ChangeAnswer: Codable, Equatable, Sendable {
    public var id: UUID
    public var result: ChangeResult
    public var message: String?

    public init(id: UUID, result: ChangeResult, message: String? = nil) {
        self.id = id
        self.result = result
        self.message = message
    }
}

public enum ChangeResult: String, Codable, Equatable, Sendable {
    case applied
    /// Applied, and the Mac's own version was kept too.
    case merged
    case alreadyApplied
    /// Nothing was done. The user must choose.
    case needsDecision
    case notFound
    /// Keep the change and send it again.
    case failed
}

/// What the QR code on the Mac holds: `pendant-link:1?host=<IPv4>&port=<n>&key=<key>`.
public struct PhoneLinkCode: Equatable, Sendable {
    public var host: String
    public var port: Int
    public var key: String

    public init(host: String, port: Int, key: String) {
        self.host = host
        self.port = port
        self.key = key
    }

    /// The way through iCloud, in the place of an address. It is not a link code: nobody can save or scan it, and its
    /// messages are sealed with a key from iCloud Keychain. So `key` is only a word.
    public static let iCloud = PhoneLinkCode(host: "icloud.invalid", port: 1, key: "icloud")
    public var isICloud: Bool { self == .iCloud }

    public var text: String { "pendant-link:1?host=\(host)&port=\(port)&key=\(key)" }

    /// Nil for anything that is not a whole and correct link code. The address must be one of Tailscale, or this very
    /// device (for tests), so that a wrong code can never send the key or audio to another place.
    public init?(_ text: String) {
        let prefix = "pendant-link:1?"
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix) else { return nil }
        var values: [String: String] = [:]
        for part in text.dropFirst(prefix.count).split(separator: "&", omittingEmptySubsequences: false) {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard pair.count == 2, values[pair[0]] == nil else { return nil }
            values[pair[0]] = pair[1]
        }
        guard values.count == 3, let host = values["host"], let portText = values["port"], let key = values["key"],
              Self.isTailscale(host) || host == "127.0.0.1",
              portText.utf8.allSatisfy({ (48...57).contains($0) }), let port = Int(portText), (1...65535).contains(port), portText == String(port),
              Self.isKey(key) else { return nil }
        self.init(host: host, port: port, key: key)
    }

    /// 64 small hexadecimal digits: 32 random bytes.
    public static func isKey(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func newKey() -> String {
        var random = SystemRandomNumberGenerator()
        let digits = Array("0123456789abcdef")
        return String((0..<64).map { _ in digits[Int.random(in: 0..<16, using: &random)] })
    }

    /// An IPv4 address in 100.64.0.0/10, the range of Tailscale.
    public static func isTailscale(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in UInt8(part).flatMap { String($0) == part ? $0 : nil } }
        return parts.count == 4 && numbers.count == 4 && numbers[0] == 100 && (64...127).contains(numbers[1])
    }
}

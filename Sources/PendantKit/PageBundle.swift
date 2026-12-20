import Domain
import Foundation

/// One page in a bundle. `sha256` is what the sender noted when the page came from the Pendant, so that bytes that went
/// bad on the sender's disk are found.
public struct BundledPage: Equatable, Sendable {
    public var name: String
    public var sha256: String
    public var data: Data

    public init(name: String, sha256: String, data: Data) {
        self.name = name
        self.sha256 = sha256
        self.data = data
    }
}

public enum PageBundleError: Error, Equatable, Sendable {
    case tooManyPages, tooLarge, damaged
}

/// Many pages in one upload: `PNDB1\n`, and then for each page the length of its header (4 bytes, big-endian), the header as
/// JSON, and the bytes of the page.
public enum PageBundle {
    public static let magic = Data("PNDB1\n".utf8)
    public static let maximumPages = 400
    /// Of the whole bundle.
    public static let maximumBytes = PhoneLink.maximumBodyBytes
    /// More than the length of any header with a correct name, with the 4 bytes of its length.
    public static let maximumHeaderBytes = 512

    private struct Header: Codable {
        var name: String
        var sha256: String
        var bytes: Int
    }

    /// How many of the pages, from the first one, surely fit in one bundle. `sizes` are the lengths of the pages.
    public static func count(thatFits sizes: some Sequence<Int>) -> Int {
        var total = magic.count, count = 0
        for size in sizes {
            total += maximumHeaderBytes + size
            guard count < maximumPages, total <= maximumBytes else { break }
            count += 1
        }
        return count
    }

    public static func encode(_ pages: [BundledPage]) throws -> Data {
        guard pages.count <= maximumPages else { throw PageBundleError.tooManyPages }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bundle = magic
        for page in pages {
            let header = try encoder.encode(Header(name: page.name, sha256: page.sha256, bytes: page.data.count))
            guard header.count + 4 <= maximumHeaderBytes else { throw PageBundleError.tooLarge }
            withUnsafeBytes(of: UInt32(header.count).bigEndian) { bundle.append(contentsOf: $0) }
            bundle.append(header)
            bundle.append(page.data)
            guard bundle.count <= maximumBytes else { throw PageBundleError.tooLarge }
        }
        return bundle
    }

    /// Throws for a bundle that is not whole. It does not check names and hashes: those belong to one page, and the other
    /// pages of the bundle are still good (`PageName`, `sha256Matches`).
    public static func decode(_ bundle: Data) throws -> [BundledPage] {
        guard bundle.count <= maximumBytes else { throw PageBundleError.tooLarge }
        guard bundle.starts(with: magic) else { throw PageBundleError.damaged }
        var rest = bundle.dropFirst(magic.count)
        func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= rest.count else { throw PageBundleError.damaged }
            defer { rest = rest.dropFirst(count) }
            return Data(rest.prefix(count))
        }
        var pages: [BundledPage] = []
        while !rest.isEmpty {
            guard pages.count < maximumPages else { throw PageBundleError.tooManyPages }
            let length = try take(4).reduce(0) { $0 << 8 | Int($1) }
            guard length + 4 <= maximumHeaderBytes, let header = try? JSONDecoder().decode(Header.self, from: take(length)) else { throw PageBundleError.damaged }
            pages.append(BundledPage(name: header.name, sha256: header.sha256, data: try take(header.bytes)))
        }
        return pages
    }
}

public extension BundledPage {
    var sha256Matches: Bool { PendantPageLedger.sha256Hex(data) == sha256.lowercased() }
}

/// The name of a page between the two apps: `<session>/<run>/<sequence>-<page>.raw`, plain decimal numbers without a sign or
/// leading zeros, so that one page has one name. The Pendant ID is not in it: both apps use the one of the Mac.
public enum PageName {
    public static func text(for identity: PendantPageIdentity) -> String {
        "\(identity.sessionID)/\(identity.runID)/\(identity.sequence)-\(identity.pageIndex).raw"
    }

    /// Nil for a name that breaks the rules.
    public static func identity(_ name: String, pendantID: String) -> PendantPageIdentity? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasSuffix(".raw") else { return nil }
        let numbers = parts[2].dropLast(4).split(separator: "-", omittingEmptySubsequences: false)
        guard numbers.count == 2, let session = number(parts[0]), let run = number(parts[1]),
              let sequence = number(numbers[0]), let page = number(numbers[1]) else { return nil }
        return PendantPageIdentity(deviceID: pendantID, sessionID: String(session), runID: String(run), sequence: sequence, pageIndex: page)
    }

    private static func number(_ text: Substring) -> Int? { Int(text).flatMap { $0 >= 0 && String($0) == text ? $0 : nil } }
}

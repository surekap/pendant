import Foundation
import PendantKit

/// The draft text of a recording, made on this iPhone. It never goes to the Mac: `Domain` and `PhoneLink` do not know it.
/// (`LibraryStore.Draft` is something else: notes that are being typed.)
struct QuickText: Codable, Equatable, Identifiable, Sendable {
    struct Line: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let start: Date
        let end: Date
        let text: String
        /// The clock of the page in which it begins. A clock that was set back gives two places in the sound the same time.
        var page: Date? = nil
    }

    /// Before the name of the page in the ID of a live text.
    static let liveMark = "live "

    /// The name of its first page.
    let id: String
    /// The pages that are done, in order.
    var pages: [PendantPageIdentity]
    /// The earliest clock of the pages that are done, and the clock at the end of the last page that is done.
    var start: Date
    var through: Date
    var language: String
    var madeAt: Date
    var lines: [Line]
    /// The latest clock of the pages that are done. A clock that was set back makes it later than `through`.
    var latest: Date? = nil

    /// The live text of the person. A draft of the recording takes its place, because live text can have holes.
    var isLive: Bool { id.hasPrefix(Self.liveMark) }

    /// Also right when the clock of the Pendant was set back.
    var span: DateInterval { DateInterval(start: min(start, through), end: max(start, through, latest ?? through)) }
}

/// The only way for draft text out of the app.
enum QuickShare {
    static let mark = "DRAFT: made on iPhone, not checked. The final text comes from the Mac."

    /// Nil when there is no text.
    static func text(_ lines: [QuickText.Line], calendar: Calendar = .current) -> String? {
        guard let first = lines.first else { return nil }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_GB")
        day.timeZone = calendar.timeZone
        day.dateFormat = "EEEE d MMMM yyyy"
        return ([mark, day.string(from: first.start), ""] + lines.map { "\(ClockTime.clock($0.start, calendar: calendar)) \($0.text)" }).joined(separator: "\n")
    }
}

/// One file for each draft.
struct QuickTextFiles: Sendable {
    let folder: URL

    /// A file that cannot be read is deleted: the draft can be made again.
    func load() -> [QuickText] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard let data = try? Data(contentsOf: file) else { return nil }
            if let text = try? JSONDecoder().decode(QuickText.self, from: data) { return text }
            try? FileManager.default.removeItem(at: file)
            return nil
        }
    }

    func save(_ text: QuickText) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(text).write(to: file(text.id), options: .atomic)
    }

    func remove(_ id: String) { try? FileManager.default.removeItem(at: file(id)) }

    private func file(_ id: String) -> URL { folder.appendingPathComponent(PendantPageLedger.sha256Hex(Data(id.utf8)).prefix(24) + ".json") }
}

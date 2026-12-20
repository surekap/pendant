import Foundation

/// The log of the test: numbered lines in one file of a limited size. The number of the last line that the Mac has is in
/// a second file. If an answer of the Mac is lost, lines can arrive two times; the numbers show that.
struct EventLog {
    struct Line: Equatable {
        let number: Int
        /// With the number and the time.
        let text: String
    }
    struct Batch: Equatable {
        let range: ClosedRange<Int>
        let text: String
    }

    static let fileName = "events.log"
    static let sentFileName = "events-sent"
    /// The receiver takes at most 1 MB.
    static let batchLimit = 256 * 1024

    private(set) var lines: [Line] = []
    private(set) var sentThrough = 0
    private let file: URL, sentFile: URL
    private let limit: Int
    private let style: Date.ISO8601FormatStyle
    private var size = 0
    /// The file does not hold what `lines` holds, for example because the disk was full.
    private var mustRewrite = false

    /// Why this file is not the first one. For the first line.
    private(set) var note: String?
    /// The numbers of a second file begin far above those of the first, so that no number comes two times.
    private let before: Int
    private static let files = 9, numbersOfOneFile = 1_000_000

    /// Opens the newest file. If that cannot be done, a new file is started beside it, so that the test day has a log.
    static func open(in folder: URL) throws -> EventLog {
        func exists(_ file: Int) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name(file)).path) }
        let newest = (1...files).last(where: exists) ?? 1
        do {
            return try EventLog(folder: folder, file: newest)
        } catch {
            guard newest < files else { throw error }
            var log = try EventLog(folder: folder, file: newest + 1)
            log.note = "\(name(newest)) could not be opened (\(ErrorKind.name(error))): this is the new file \(name(newest + 1))"
            return log
        }
    }

    private static func name(_ file: Int) -> String { file == 1 ? fileName : "events-\(file).log" }

    init(folder: URL, file number: Int = 1, limit: Int = 1_000_000, timeZone: TimeZone = .current) throws {
        file = folder.appendingPathComponent(Self.name(number))
        sentFile = folder.appendingPathComponent(number == 1 ? Self.sentFileName : "\(Self.sentFileName)-\(number)")
        before = (number - 1) * Self.numbersOfOneFile
        self.limit = limit
        style = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().time(includingFractionalSeconds: false).timeZone(separator: .omitted)
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            for part in data.split(separator: UInt8(ascii: "\n")) {
                let text = String(decoding: part, as: UTF8.self)
                guard let number = text.split(separator: " ").first.flatMap({ Int($0) }), number > lines.last?.number ?? 0 else { continue }
                lines.append(Line(number: number, text: text))
            }
            size = data.count
            mustRewrite = data.last != nil && data.last != UInt8(ascii: "\n")
        }
        if FileManager.default.fileExists(atPath: sentFile.path) {
            sentThrough = Int(String(decoding: try Data(contentsOf: sentFile), as: UTF8.self)) ?? 0
        }
    }

    mutating func add(_ event: String, at date: Date) {
        let number = max(lines.last?.number ?? before, sentThrough) + 1
        let oneLine = event.components(separatedBy: .newlines).joined(separator: " ")
        let line = Line(number: number, text: "\(number) \(date.formatted(style)) \(oneLine)")
        lines.append(line)
        size += line.text.utf8.count + 1
        if size > limit { shorten() }
        if mustRewrite { rewrite() } else { append(line) }
    }

    /// The oldest lines that the Mac does not have.
    func batch() -> Batch? {
        var text = "", first: Int?, last = 0
        let start = lines.firstIndex { $0.number > sentThrough } ?? lines.endIndex
        for line in lines[start...] {
            guard text.utf8.count + line.text.utf8.count + 1 <= Self.batchLimit else { break }
            text += line.text + "\n"
            first = first ?? line.number
            last = line.number
        }
        return first.map { Batch(range: $0...last, text: text) }
    }

    mutating func sent(through number: Int) {
        guard number > sentThrough else { return }
        sentThrough = number
        try? Data(String(number).utf8).write(to: sentFile, options: .atomic)
    }

    /// Drops the oldest half, so that this is not done for every line.
    private mutating func shorten() {
        while size > limit / 2, lines.count > 1 { size -= lines.removeFirst().text.utf8.count + 1 }
        mustRewrite = true
    }

    private mutating func rewrite() {
        let text = lines.map { $0.text + "\n" }.joined()
        guard (try? Data(text.utf8).write(to: file, options: .atomic)) != nil else { return }
        size = text.utf8.count
        mustRewrite = false
    }

    private mutating func append(_ line: Line) {
        do {
            if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line.text + "\n").utf8))
        } catch {
            mustRewrite = true
        }
    }
}

/// Texts of the system can hold names, IDs and addresses. The log leaves the phone, so they are taken out.
enum LogText {
    /// A name like "Pendant" says nothing about the person, and hiding it would spoil most lines.
    static func isPrivate(_ name: String) -> Bool {
        !name.lowercased().split(separator: " ").allSatisfy { ["pendant", "limitless"].contains($0) }
    }

    static func clean(_ text: String, hiding names: some Sequence<String>) -> String {
        var text = text
        for name in names where !name.isEmpty { text = text.replacingOccurrences(of: name, with: "<name>") }
        for (pattern, word) in [(#"[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}"#, "<id>"),
                                (#"[0-9]{1,3}(\.[0-9]{1,3}){3}(:[0-9]+)?"#, "<address>"),
                                (#"[0-9A-Fa-f]{32,}"#, "<hex>")] {
            text = text.replacingOccurrences(of: pattern, with: word, options: .regularExpression)
        }
        return text
    }
}

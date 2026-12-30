#if canImport(AVFoundation)
import AVFoundation
import Crypto
import Foundation

/// What a sound file says about itself, before it is imported. The file is only read.
public struct SoundFile: Equatable, Sendable {
    public enum Problem: Error, Equatable { case notReadable, noSound, changed, tooLong }

    public var name: String
    public var seconds: TimeInterval
    /// Nil when the file does not say when the recording began. Then a person must say it.
    public var start: Date?
    /// A start for the person to look at: the date of the file. It can be the time of an export, so it is never used by itself.
    public var suggestedStart: Date?
    /// The file shows that it comes from a Plaud recorder.
    public var isPlaud: Bool
    public var sha256: String

    public static func look(at url: URL, zone: TimeZone = .current, now: Date = Date()) async throws -> SoundFile {
        var facts = try await Task.detached(priority: .userInitiated) { try read(url, zone: zone, now: now) }.value
        if facts.start == nil, let date = try? await AVURLAsset(url: url).load(.creationDate)?.load(.dateValue), date < now { facts.suggestedStart = date }
        return facts
    }

    private static func read(_ url: URL, zone: TimeZone, now: Date) throws -> SoundFile {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { throw Problem.notReadable }
        guard file.length > 0 else { throw Problem.noSound }
        let name = url.lastPathComponent, notes = WAVNotes(url)
        return SoundFile(name: name, seconds: Double(file.length) / file.processingFormat.sampleRate,
                         start: start(inName: name, zone: zone, now: now) ?? notes.start.flatMap { start(inName: $0, zone: zone, now: now) },
                         suggestedStart: try? url.resourceValues(forKeys: [.creationDateKey]).creationDate,
                         isPlaud: notes.isPlaud || name.lowercased().contains("plaud"), sha256: try hash(url))
    }

    static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        // Without the pool, a long file stays in memory as a whole.
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            hash.update(data: data)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Digits after the day can also be the number of a recording or the first word of a title. So a time has six digits, or a
    /// separator between the hour and the minute. When the name is not clear, a person must say it.
    ///
    /// Only a name with a day and a time of day, or a name that is only the seconds since 1970, as a Plaud Note writes it.
    public static func start(inName name: String, zone: TimeZone = .current, now: Date = Date()) -> Date? {
        let ending = (name as NSString).pathExtension
        // "at 9.05" ends with a dot and digits, which is no file ending.
        let text = !ending.isEmpty && ending.allSatisfy(\.isNumber) ? name : (name as NSString).deletingPathExtension
        let latest = now.addingTimeInterval(86_400)
        if text.utf8.count == 10, let seconds = UInt64(text) {
            let date = Date(timeIntervalSince1970: TimeInterval(seconds))
            return date > Date(timeIntervalSince1970: 1_262_304_000) && date <= latest ? date : nil // from the year 2010
        }
        guard let day = text.firstMatch(of: #/(?:^|[^0-9])(20[0-9]{2})[\-_.]?([0-9]{2})[\-_.]?([0-9]{2})(?:[ T_\-]+(?:at )?)?/#) else { return nil }
        let rest = text[day.range.upperBound...], hourText, minuteText, after: Substring, secondText, half: Substring?
        if let match = rest.prefixMatch(of: #/([0-9]{1,2})[\-_.:]([0-9]{2})(?:[\-_.:]([0-9]{2}))?(?![0-9])(?:\s?([AaPp])[Mm])?/#) {
            (hourText, minuteText, secondText, half, after) = (match.1, match.2, match.3, match.4, rest[match.range.upperBound...])
        } else if let match = rest.prefixMatch(of: #/([0-9]{2})([0-9]{2})([0-9]{2})(?![0-9])/#), match.1 != "00" || match.2 != "00" { // "000012" is a number
            (hourText, minuteText, secondText, half, after) = (match.1, match.2, match.3, nil, rest[match.range.upperBound...])
        } else { return nil }
        var zone = zone
        if let match = after.prefixMatch(of: #/(?:[.,][0-9]{1,9})?\s?(?:([Zz]|UTC|GMT)(?![A-Za-z0-9+\-])|\+([0-9]{2}):?([0-9]{2})(?![0-9]))/#) {
            let seconds = (match.2.flatMap { Int($0) } ?? 0) * 3_600 + (match.3.flatMap { Int($0) } ?? 0) * 60
            guard let other = TimeZone(secondsFromGMT: seconds) else { return nil }
            zone = other
        } else if after.prefixMatch(of: #/(?:[.,][0-9]{1,9})?\s?(?:UTC|GMT|[+\-][0-9])/#) != nil { return nil } // a zone, or a number
        var parts = DateComponents()
        (parts.year, parts.month, parts.day) = (Int(day.1), Int(day.2), Int(day.3))
        var hour = Int(hourText) ?? 99
        if let half = half?.lowercased() {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half == "p" ? 12 : 0)
        }
        (parts.hour, parts.minute, parts.second) = (hour, Int(minuteText), secondText.flatMap { Int($0) } ?? 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard parts.isValidDate(in: calendar), let date = calendar.date(from: parts), date <= latest else { return nil }
        return date
    }
}

/// The two chunks of a WAV file that say where it comes from.
private struct WAVNotes {
    var isPlaud = false
    /// The time that a recorder wrote, as "2026-12-28 10:30:05".
    var start: String?

    init(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count == 12, head.prefix(4) == Data("RIFF".utf8), head.suffix(4) == Data("WAVE".utf8) else { return }
        var place: UInt64 = 12
        for _ in 0..<64 { // a file has a few
            guard (try? handle.seek(toOffset: place)) != nil, let top = try? handle.read(upToCount: 8), top.count == 8 else { return }
            let size = top.suffix(4).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            switch String(decoding: top.prefix(4), as: UTF8.self) {
            case "pad ":
                if let body = try? handle.read(upToCount: Int(min(size, 4_096))), body.range(of: Data("SN:".utf8)) != nil { isPlaud = true }
            case "bext":
                if size >= 338, let body = try? handle.read(upToCount: 338), body.count == 338 {
                    start = String(decoding: body[320..<330], as: UTF8.self) + " " + String(decoding: body[330..<338], as: UTF8.self)
                }
            case "data": return
            default: break
            }
            place += 8 + size + size % 2
        }
    }
}
#endif

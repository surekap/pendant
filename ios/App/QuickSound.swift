import AVFAudio
import Domain
import Foundation
import PendantKit

/// The sound of some pages for the speech engine, and the clock of each page.
struct QuickSound: Sendable {
    let file: URL
    let anchors: [ClockAnchor]
    let seconds: TimeInterval

    /// The folder is only for this: the sound of the part before is removed.
    static func make(_ pages: [PendantPageIdentity], from ledger: PendantPageLedger, in folder: URL, free: Int64?) throws -> QuickSound {
        let (anchors, seconds) = try clock(of: pages, in: ledger)
        return QuickSound(file: try LocalRecordings.export(pages, from: ledger, to: folder, free: free), anchors: anchors, seconds: seconds)
    }
}

extension QuickSound {
    static func clock(of pages: [PendantPageIdentity], in ledger: PendantPageLedger) throws -> (anchors: [ClockAnchor], seconds: TimeInterval) {
        var anchors: [ClockAnchor] = [], seconds: TimeInterval = 0
        for fact in try LocalRecordings.facts(of: pages, in: ledger) where fact.audio > 0 {
            if let time = fact.time { anchors.append(ClockAnchor(audioOffset: seconds, wallTime: time)) }
            seconds += fact.audio
        }
        return (anchors, seconds)
    }

    /// Where the start of a line is in the sound.
    static func place(of time: Date, in anchors: [ClockAnchor]) -> TimeInterval {
        anchors.last { $0.wallTime <= time }.map { $0.audioOffset + time.timeIntervalSince($0.wallTime) } ?? 0
    }

    static func place(of line: QuickText.Line, in anchors: [ClockAnchor]) -> TimeInterval { exactPlace(of: line, in: anchors) ?? place(of: line.start, in: anchors) }

    /// By the page of the line. The iPhone and the Mac have the same time for a page. Nil when that page is not there.
    static func exactPlace(of line: QuickText.Line, in anchors: [ClockAnchor]) -> TimeInterval? {
        guard let page = line.page else { return nil }
        return place(ofPage: page, in: anchors).map { $0 + line.start.timeIntervalSince(page) }
    }

    static func place(ofPage time: Date, in anchors: [ClockAnchor]) -> TimeInterval? { anchors.first { abs($0.wallTime.timeIntervalSince(time)) < 0.002 }?.audioOffset }
}

enum QuickLines {
    /// Lines from what the engine heard. A line ends at a pause and where the clock jumps. `skip`: the words before this
    /// time, in the first page, belong to a line that is already there.
    static func make(_ pieces: [LivePiece], pauses: [Range<TimeInterval>], anchors: [ClockAnchor], skip: Date?) -> [QuickText.Line] {
        guard let recognizer = pieces.first?.recognizer, let first = anchors.first else { return [] }
        let from = skip.map { max(0, $0.timeIntervalSince(first.wallTime)) } ?? 0
        // With this origin, a date is a place in the sound.
        var lines = LiveLines(origin: Date(timeIntervalSince1970: 0), recognizers: [recognizer])
        for pause in pauses { lines.pause(pause) }
        for (old, new) in zip(anchors, anchors.dropFirst()) where abs(new.wallTime.timeIntervalSince(old.wallTime) - (new.audioOffset - old.audioOffset)) > 1 {
            lines.pause(new.audioOffset - 0.01..<new.audioOffset + 0.01)
        }
        for piece in pieces {
            let words = piece.words.filter { ($0.start + $0.end) / 2 >= from }
            lines.take(LivePiece(recognizer: piece.recognizer, words: words, end: piece.end, isFinal: piece.isFinal))
        }
        lines.finish()
        return lines.finished.map { line in
            let start = line.start.timeIntervalSince1970, end = max(start, line.end.timeIntervalSince1970)
            let anchor = anchors.last { $0.audioOffset <= start + 0.001 } ?? first
            let begin = anchor.wallTime.addingTimeInterval(start - anchor.audioOffset)
            return QuickText.Line(id: UUID(), start: begin, end: begin.addingTimeInterval(end - start), text: line.text, page: anchor.wallTime)
        }
    }

    static func pauses(in file: URL) throws -> [Range<TimeInterval>] {
        let sound = try AVAudioFile(forReading: file), rate = sound.processingFormat.sampleRate
        guard let buffer = AVAudioPCMBuffer(pcmFormat: sound.processingFormat, frameCapacity: 160_000) else { return [] }
        var finder = PauseFinder(), found: [Range<TimeInterval>] = []
        while sound.framePosition < sound.length {
            let place = Double(sound.framePosition) / rate
            try sound.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { break }
            found += finder.take(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))), at: place)
        }
        return found
    }
}

enum QuickPart {
    /// Five minutes of sound at a time: after each part, the lines are on the disk.
    static let pages = 200
    /// A line that ends so near to the end of the sound can go on in the next part.
    static let nearTheEnd: TimeInterval = 2

    /// Where the next part begins, and the lines that stay. Nil when all is done. `times`: the clock of the last done pages.
    static func next(_ text: QuickText?, all: [PendantPageIdentity], times: [PendantPageIdentity: Date]) -> (keep: [QuickText.Line], from: Int, skip: Date?)? {
        guard let text else { return all.isEmpty ? nil : ([], 0, nil) }
        if text.pages.starts(with: all) { return nil }
        guard all.starts(with: text.pages) else { return ([], 0, nil) }
        if let last = text.lines.last, abs(text.through.timeIntervalSince(last.end)) <= nearTheEnd,
           let page = text.pages.lastIndex(where: { times[$0].map { last.page == nil ? $0 <= last.start : $0 == last.page } ?? false }) {
            return (text.lines.dropLast(), page, last.start)
        }
        return (text.lines, text.pages.count, nil)
    }
}

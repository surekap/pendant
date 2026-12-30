import Domain
import Foundation

public extension LocalTranscriptionEngine {
    /// Files in one process. `Process` takes 4096 arguments at most, and whisper logs about 1 KB for each file.
    private static var batch: Int { 200 }

    /// Transcribes the audio from `start` seconds on. With `-l auto`, every part of it is written in the language that is
    /// spoken there. A recording in one language is one run of whisper over the whole file, with its context. One with
    /// several is cut where the language changes, and all parts in one language share a process. The line times are those
    /// of the whole file. When any process or piece fails, all of it fails: a transcript never has a silent hole. `answers` keeps
    /// what was found out about the languages, for a second attempt.
    func transcribeByLanguage(
        _ job: LocalTranscriptionJob, from start: TimeInterval = 0, answers: LanguageAnswers = LanguageAnswers(),
        onProgress: (@Sendable (TranscriptionProgress) -> Void)? = nil, isCancelled: @escaping () -> Bool = { false }
    ) throws -> LocalTranscriptionResult {
        func whole(_ language: String?) throws -> LocalTranscriptionResult {
            var arguments = job.arguments
            if let language { arguments.set("-l", to: language) }
            if start > 0 { arguments += ["-ot", String(Int(start * 1000))] }
            return try transcribe(job.with(arguments: arguments), onProgress: { onProgress?(.transcribing($0)) }, isCancelled: isCancelled)
        }
        guard job.arguments.value(of: "-l") == "auto", let model = job.arguments.value(of: "-m") else { return try whole(nil) }
        // A model that knows only English cannot tell languages apart.
        if model.hasSuffix(".en.bin") { return try whole("en") }
        try validate(job)

        let (runs, strays) = try languageRuns(of: job, model: model, from: start, answers: answers, onProgress: { onProgress?(.detecting($0)) }, isCancelled: isCancelled)
        let result = runs.count > 1
            ? try transcribe(job, runs: runs, onProgress: { onProgress?(.transcribing($0)) }, isCancelled: isCancelled)
            : try whole(runs.first?.language)
        return try rewritingStrays(strays, in: result, of: job, from: start, isCancelled: isCancelled)
    }

    /// The pieces whose language `LanguagePlan.withoutStrays` changed, and the language of every piece as whisper heard it there.
    private struct Strays {
        var pieces: [SpeechPiece] = []
        var changed: [Int] = []
        var languages: [String?] = []
    }

    /// A stray piece that got a loop or no text in the language around it is written again on its own, in the language whisper
    /// heard, and takes the place of the lines there. When that gives no text at all, the lines stay.
    private func rewritingStrays(
        _ strays: Strays, in result: LocalTranscriptionResult, of job: LocalTranscriptionJob, from start: TimeInterval, isCancelled: @escaping () -> Bool
    ) throws -> LocalTranscriptionResult {
        let (again, gone) = LanguagePlan.toRewrite(changed: strays.changed, pieces: strays.pieces, lines: result.segments)
        guard !again.isEmpty else { return result }
        let runs = LanguagePlan.runs(for: again, pieces: strays.pieces, languages: strays.languages, from: start, to: WAVInfo.seconds(of: job.audioURL) ?? start)
        let redone = try transcribe(job, runs: runs, onProgress: { _ in }, isCancelled: isCancelled)
        guard !redone.segments.isEmpty else { return result }
        let kept = result.segments.indices.filter { !gone.contains($0) }.map { result.segments[$0] }
        return .init(lines: kept + redone.segments, provenance: result.provenance)
    }

    /// Finds which language is spoken where.
    private func languageRuns(
        of job: LocalTranscriptionJob, model: String, from start: TimeInterval, answers: LanguageAnswers,
        onProgress: @escaping @Sendable (Double) -> Void, isCancelled: @escaping () -> Bool
    ) throws -> (runs: [LanguageRun], strays: Strays) {
        let end = WAVInfo.seconds(of: job.audioURL) ?? start, spoken = job.spokenLanguages
        let pieces = try SpeechPieces.pieces(of: job.audioURL, from: start)
        guard !pieces.isEmpty else { return ([], Strays()) }
        // In the worst case every piece is unsure and is written once per language, which takes longer than the audio. The
        // limit is there for a process that hangs: a recording with noise or many languages must not fail every time.
        let session = session(for: job, limit: job.timeout + Double(pieces.count * (2 + 4 * spoken.count)), isCancelled: isCancelled)

        // whisper stops with an error on a few milliseconds. No word is that short: such a bit goes with its neighbour.
        let checked = pieces.indices.filter { pieces[$0].end - pieces[$0].start >= 0.1 }
        var heard = [WhisperLanguageDetector.Detection?](repeating: nil, count: pieces.count)
        for (first, batch) in checked.batches(of: Self.batch) {
            try withTemporaryFolder { folder in
                let files = try write(batch.map { (pieces[$0].start, pieces[$0].end) }, of: job.audioURL, in: folder)
                let keys = try files.map { try LanguageAnswers.key(of: $0, model: model) }
                let open = files.indices.filter { answers.detection(keys[$0]) == nil }
                if !open.isEmpty {
                    let counter = DetectionCounter { onProgress(0.5 * Double(first + $0) / Double(checked.count)) }
                    let output = try run(["-m", model, "-dl"] + open.flatMap { ["-f", files[$0].path] }, in: session, onStandardError: counter.feed)
                    let found = WhisperLanguageDetector.parseDetections(String(decoding: output.stderr, as: UTF8.self))
                    guard found.count == open.count else { throw LocalTranscriptionError.malformedTranscript }
                    for (index, answer) in zip(open, found) { answers.save(answer, for: keys[index]) }
                }
                for (index, key) in zip(batch, keys) { heard[index] = answers.detection(key) }
            }
        }

        // The unsure pieces are written in the language whisper heard, and in others only when that fits badly.
        let unsure = LanguagePlan.unsure(pieces: pieces, heard: heard, spoken: spoken)
        let plans = heard.map { $0.map { LanguagePlan.comparison(heard: $0, spoken: spoken) } ?? (first: [], others: []) }
        var scores = [[String: Double]](repeating: [:], count: pieces.count)
        for (first, batch) in unsure.batches(of: Self.batch) {
            try withTemporaryFolder { folder in
                let files = try write(batch.map { (pieces[$0].start, pieces[$0].end) }, of: job.audioURL, in: folder)
                let keys = try files.map { try LanguageAnswers.key(of: $0, model: model) }
                let begin = 0.5 + 0.5 * Double(first) / Double(unsure.count), share = 0.5 * Double(batch.count) / Double(unsure.count)
                // `languages(of:)` says in what a piece is written in this round. One process for each language.
                func compare(from: Double, to: Double, _ languages: (Int) -> [String]) throws {
                    let total = max(1, batch.reduce(0) { $0 + languages($1).count })
                    var done = 0
                    for language in spoken {
                        let wanted = batch.indices.filter { languages(batch[$0]).contains(language) }
                        let open = wanted.filter { answers.score(keys[$0], language) == nil }
                        if !open.isEmpty {
                            let before = Double(done), count = Double(open.count)
                            let scanner = WhisperProgressScanner(weights: open.map { _ in 1 }) { onProgress(begin + share * (from + (to - from) * (before + $0 * count) / Double(total))) }
                            let own = open.map { files[$0] }
                            // Without `-nf` whisper writes a piece that fits badly up to six times.
                            _ = try run(["-m", model, "-l", language, "-ojf", "-mc", "0", "-nf", "-pp"] + own.flatMap { ["-f", $0.path] }, in: session, onStandardError: scanner.feed)
                            for (index, file) in zip(open, own) {
                                let piece = pieces[batch[index]]
                                let voices = piece.voices.map { $0.lowerBound - piece.start..<$0.upperBound - piece.start }
                                answers.save(try LanguagePlan.score(ofFullJSON: Self.takeSidecar(of: file), voices: voices), for: keys[index], language)
                            }
                        }
                        for index in wanted { scores[batch[index]][language] = answers.score(keys[index], language) ?? nil }
                        done += wanted.count
                    }
                }
                try compare(from: 0, to: 0.4) { plans[$0].first }
                try compare(from: 0.4, to: 1) { piece in
                    plans[piece].first.contains { LanguagePlan.isEnough(scores[piece][$0]) } ? [] : plans[piece].others
                }
            }
        }
        onProgress(1)

        let languages = heard.enumerated().map { index, answer -> String? in
            // An unsure answer for a sound with hardly any speech has no say, also when no comparison is needed.
            guard let answer, answer.probability >= LanguagePlan.sure || pieces[index].speech >= LanguagePlan.enoughSpeech else { return nil }
            return LanguagePlan.choose(heard: answer, spoken: spoken, scores: scores[index])
        }
        let believed = LanguagePlan.withoutNoise(languages, pieces: pieces)
        let written = LanguagePlan.withoutStrays(believed, pieces: pieces, spoken: spoken)
        let changed = pieces.indices.filter { believed[$0] != written[$0] }
        let strays = Strays(pieces: pieces, changed: changed, languages: pieces.indices.map { changed.contains($0) ? believed[$0] : written[$0] })
        let runs = LanguagePlan.runs(pieces: pieces, languages: written, from: start, to: end)
        // No piece could say anything: the only language the user speaks, or else the best guess if there is a fair one.
        guard runs.count == 1, runs[0].language == nil else { return (runs, strays) }
        let guess = Set(spoken).count == 1 ? spoken[0] : WhisperLanguageDetector.choose(from: heard.compactMap { $0 }.max { $0.probability < $1.probability })
        return ([LanguageRun(start: start, end: end, language: guess)], strays)
    }

    private func transcribe(
        _ job: LocalTranscriptionJob, runs: [LanguageRun], onProgress: @escaping @Sendable (Double) -> Void, isCancelled: @escaping () -> Bool
    ) throws -> LocalTranscriptionResult {
        // whisper works on 30 s at a time, so a run of one sentence takes as long as half a minute.
        let session = session(for: job, limit: job.timeout + Double(runs.count * 5), isCancelled: isCancelled)
        let total = runs.reduce(0) { $0 + $1.end - $1.start }
        var order: [String?] = []
        for run in runs where !order.contains(run.language) { order.append(run.language) }
        var lines: [TranscriptSegment] = [], last: LocalTranscriptionProcessOutput?, done = 0.0
        for language in order {
            for (_, own) in runs.filter({ $0.language == language }).batches(of: Self.batch) {
                try withTemporaryFolder { folder in
                    let files = try write(own.map { ($0.start, $0.end) }, of: job.audioURL, in: folder)
                    var arguments = job.arguments
                    arguments.remove("-f")
                    if let language { arguments.set("-l", to: language) }
                    let before = done, seconds = own.map { $0.end - $0.start }
                    let scanner = WhisperProgressScanner(weights: seconds) { onProgress((before + $0 * seconds.reduce(0, +)) / total) }
                    last = try self.run(arguments + files.flatMap { ["-f", $0.path] }, in: session, onStandardError: scanner.feed)
                    for (run, file) in zip(own, files) {
                        let written = try self.lines(of: file, arguments: arguments + ["-f", file.path], in: session)
                        lines += written.segments.placed(in: run)
                    }
                    done += seconds.reduce(0, +)
                }
            }
        }
        return .init(lines: lines, provenance: job.provenance(last!))
    }

    internal func session(for job: LocalTranscriptionJob, limit: TimeInterval, isCancelled: @escaping () -> Bool) -> Session {
        let deadline = Date().addingTimeInterval(limit)
        return Session(executable: job.executableURL.standardizedFileURL, maximumOutputBytes: job.maximumOutputBytes, timeLeft: {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw LocalTranscriptionError.timedOut }
            return left
        }, isCancelled: isCancelled)
    }

    /// Each range of `audio` as a WAV of its own.
    private func write(_ ranges: [(TimeInterval, TimeInterval)], of audio: URL, in folder: URL) throws -> [URL] {
        try ranges.enumerated().map { index, range in
            let file = folder.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(index).wav")
            guard try WAVSlicer.write(audio, from: range.0, to: range.1, into: file) else { throw LocalTranscriptionError.invalidAudio(audio) }
            return file
        }
    }
}

private extension LocalTranscriptionResult {
    /// The result for lines from several runs, in any order.
    init(lines: [TranscriptSegment], provenance: LocalTranscriptionProvenance) {
        let lines = lines.sorted { $0.startTime < $1.startTime }
        self.init(text: lines.map(\.text).joined(separator: " "), segments: lines, language: lines.languages(fallback: nil).first, provenance: provenance)
    }
}

extension Array where Element == TranscriptSegment {
    /// The lines of a part of the recording, on the time of the whole recording. whisper pads a short file with silence and
    /// can end a line in there, so a line ends with its run at the latest. No line is left out.
    func placed(in run: LanguageRun) -> [TranscriptSegment] {
        shifted(by: run.start).map { line in
            TranscriptSegment(id: line.id, startTime: Swift.min(line.startTime, run.end), endTime: Swift.min(line.endTime, run.end),
                              text: line.text, speaker: line.speaker, language: line.language)
        }
    }
}

extension Array {
    /// Parts of at most `size`, each with the number of elements before it.
    func batches(of size: Int) -> [(first: Int, elements: [Element])] {
        stride(from: 0, to: count, by: size).map { ($0, Array(self[$0..<Swift.min($0 + size, count)])) }
    }
}

extension LocalTranscriptionJob {
    func with(arguments: [String]) -> LocalTranscriptionJob {
        var job = LocalTranscriptionJob(executableURL: executableURL, audioURL: audioURL, arguments: arguments, timeout: timeout,
                                        maximumOutputBytes: maximumOutputBytes, expectsTimestampedJSON: expectsTimestampedJSON)
        job.spokenLanguages = spokenLanguages
        return job
    }
}

/// Counts the answers of `-dl` as they arrive.
private final class DetectionCounter: @unchecked Sendable {
    private let report: @Sendable (Int) -> Void
    private let lock = NSLock()
    private var lines = LineBuffer()
    private var count = 0

    init(report: @escaping @Sendable (Int) -> Void) { self.report = report }

    @Sendable func feed(_ data: Data) {
        lock.lock()
        let found = lines.add(data).filter { WhisperLanguageDetector.parseDetection($0) != nil }.count
        count += found
        let total = count
        lock.unlock()
        if found > 0 { report(total) }
    }
}

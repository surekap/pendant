import Domain
import Foundation

public extension LocalTranscriptionEngine {
    /// Files in one process. whisper logs about 1 KB for each, and the command line has a limit of 1 MB.
    private static var detectionBatch: Int { 200 }
    private static var comparisonBatch: Int { 2_000 }

    /// Transcribes the audio from `start` seconds on. With `-l auto`, every part of it is written in the language that is
    /// spoken there. A recording in one language is one run of whisper over the whole file, with its context. One with
    /// several is cut where the language changes, and all parts in one language share a process. The line times are those
    /// of the whole file. When any process or piece fails, all of it fails: a transcript never has a silent hole.
    func transcribeByLanguage(
        _ job: LocalTranscriptionJob, from start: TimeInterval = 0,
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

        let runs = try languageRuns(of: job, model: model, from: start, onProgress: { onProgress?(.detecting($0)) }, isCancelled: isCancelled)
        guard runs.count > 1 else { return try whole(runs.first?.language) }
        return try transcribe(job, runs: runs, onProgress: { onProgress?(.transcribing($0)) }, isCancelled: isCancelled)
    }

    /// Finds which language is spoken where.
    private func languageRuns(
        of job: LocalTranscriptionJob, model: String, from start: TimeInterval,
        onProgress: @escaping @Sendable (Double) -> Void, isCancelled: @escaping () -> Bool
    ) throws -> [LanguageRun] {
        let end = WAVInfo.seconds(of: job.audioURL) ?? start
        let pieces = try SpeechPieces.pieces(of: job.audioURL, from: start)
        guard !pieces.isEmpty else { return [] }
        // In the worst case every piece is unsure and is written once per language, which takes longer than the audio. The
        // limit is there for a process that hangs: a recording with noise or many languages must not fail every time.
        let limit = job.timeout + (end - start) * Double(1 + job.spokenLanguages.count)
        let session = session(for: job, limit: limit, isCancelled: isCancelled)

        // whisper stops with an error on a few milliseconds. No word is that short: such a bit goes with its neighbour.
        let checked = pieces.indices.filter { pieces[$0].end - pieces[$0].start >= 0.1 }
        var heard = [WhisperLanguageDetector.Detection?](repeating: nil, count: pieces.count)
        for first in stride(from: 0, to: checked.count, by: Self.detectionBatch) {
            let batch = checked[first..<min(first + Self.detectionBatch, checked.count)]
            let answers = try withTemporaryFolder { folder in
                let files = try write(batch.map { (pieces[$0].start, pieces[$0].end) }, of: job.audioURL, in: folder)
                let counter = DetectionCounter { onProgress(0.5 * Double(first + $0) / Double(checked.count)) }
                let output = try run(["-m", model, "-dl"] + files.flatMap { ["-f", $0.path] }, in: session, onStandardError: counter.feed)
                let found = WhisperLanguageDetector.parseDetections(String(decoding: output.stderr, as: UTF8.self))
                guard found.count == files.count else { throw LocalTranscriptionError.malformedTranscript }
                return found
            }
            for (index, answer) in zip(batch, answers) { heard[index] = answer }
        }

        // Steady noise is left out of the comparison: whisper invents text for it in every language, with any probability
        // ("* Musik *" 0.98), and takes a minute to do so. Such a piece is written together with its neighbour.
        func isUnsure(_ index: Int) -> Bool { heard[index].map { LanguagePlan.needsComparison(heard: $0, spoken: job.spokenLanguages) } ?? false }
        let unsure = checked.filter { pieces[$0].speech >= 0.5 && isUnsure($0) }
        var scores = [[String: Double]](repeating: [:], count: pieces.count)
        let steps = Double(unsure.count * job.spokenLanguages.count)
        var done = 0
        for first in stride(from: 0, to: unsure.count, by: Self.comparisonBatch) {
            let batch = unsure[first..<min(first + Self.comparisonBatch, unsure.count)]
            try withTemporaryFolder { folder in
                let files = try write(batch.map { (pieces[$0].start, pieces[$0].end) }, of: job.audioURL, in: folder)
                for language in job.spokenLanguages {
                    let before = Double(done)
                    let scanner = WhisperProgressScanner(weights: batch.map { _ in 1 }) { onProgress(0.5 + 0.5 * (before + $0 * Double(files.count)) / steps) }
                    _ = try run(["-m", model, "-l", language, "-ojf", "-mc", "0", "-pp"] + files.flatMap { ["-f", $0.path] }, in: session, onStandardError: scanner.feed)
                    for (index, file) in zip(batch, files) { scores[index][language] = try LanguagePlan.score(ofFullJSON: Self.takeSidecar(of: file)) }
                    done += files.count
                }
            }
        }
        onProgress(1)

        let languages = pieces.indices.map { index -> String? in
            guard let answer = heard[index], pieces[index].speech >= 0.5 || !isUnsure(index) else { return nil }
            return LanguagePlan.choose(heard: answer, spoken: job.spokenLanguages, scores: scores[index])
        }
        let runs = LanguagePlan.runs(pieces: pieces, languages: languages, from: start, to: end)
        // No piece could say anything: the best guess for all of it, if there is a fair one.
        guard runs.count == 1, runs[0].language == nil else { return runs }
        let best = WhisperLanguageDetector.choose(from: heard.compactMap { $0 }.max { $0.probability < $1.probability })
        return [LanguageRun(start: start, end: end, language: best)]
    }

    private func transcribe(
        _ job: LocalTranscriptionJob, runs: [LanguageRun], onProgress: @escaping @Sendable (Double) -> Void, isCancelled: @escaping () -> Bool
    ) throws -> LocalTranscriptionResult {
        let session = session(for: job, limit: job.timeout, isCancelled: isCancelled)
        let total = runs.reduce(0) { $0 + $1.end - $1.start }
        var order: [String?] = []
        for run in runs where !order.contains(run.language) { order.append(run.language) }
        var lines: [TranscriptSegment] = [], last: LocalTranscriptionProcessOutput?, done = 0.0
        try withTemporaryFolder { folder in
            for language in order {
                let own = runs.filter { $0.language == language }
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
                    try? FileManager.default.removeItem(at: file)
                }
                done += seconds.reduce(0, +)
            }
        }
        lines.sort { $0.startTime < $1.startTime }
        return LocalTranscriptionResult(text: lines.map(\.text).joined(separator: " "), segments: lines, language: lines.languages(fallback: nil).first,
                                        provenance: job.provenance(last!))
    }

    private func session(for job: LocalTranscriptionJob, limit: TimeInterval, isCancelled: @escaping () -> Bool) -> Session {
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

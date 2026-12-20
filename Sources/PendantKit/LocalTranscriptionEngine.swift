import Foundation
import Domain
#if os(Linux)
import Glibc
#else
import Darwin
#endif

public struct LocalTranscriptionProcessOutput: Sendable, Equatable {
    public let exitStatus: Int32
    public let stdout: Data
    public let stderr: Data
    public let stdoutWasTruncated: Bool
    public let stderrWasTruncated: Bool

    public init(exitStatus: Int32, stdout: Data, stderr: Data, stdoutWasTruncated: Bool = false, stderrWasTruncated: Bool = false) {
        self.exitStatus = exitStatus
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutWasTruncated = stdoutWasTruncated
        self.stderrWasTruncated = stderrWasTruncated
    }
}

/// Allows callers to substitute a deterministic runner in tests. The executable
/// URL and arguments are kept separate, so implementations must not use a shell.
public protocol LocalTranscriptionProcessRunning {
    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        isCancelled: @escaping () -> Bool
    ) throws -> LocalTranscriptionProcessOutput

    /// The same, and `onStandardError` gets what the process writes there as it arrives, to follow its progress.
    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        onStandardError: (@Sendable (Data) -> Void)?,
        isCancelled: @escaping () -> Bool
    ) throws -> LocalTranscriptionProcessOutput
}

public extension LocalTranscriptionProcessRunning {
    func run(
        executableURL: URL, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int,
        onStandardError: (@Sendable (Data) -> Void)?, isCancelled: @escaping () -> Bool
    ) throws -> LocalTranscriptionProcessOutput {
        try run(executableURL: executableURL, arguments: arguments, timeout: timeout, maximumOutputBytes: maximumOutputBytes, isCancelled: isCancelled)
    }
}

public enum LocalTranscriptionError: Error, Equatable, Sendable {
    case invalidExecutable(URL)
    case invalidAudio(URL)
    case invalidConfiguration
    case timedOut
    case cancelled
    case processFailed(exitStatus: Int32, stderr: String)
    case malformedTranscript
    case launchFailed(String)
    case tooManyArguments(Int)
}

/// How far a transcription is, 0...1 in each step.
public enum TranscriptionProgress: Equatable, Sendable {
    case detecting(Double)
    case transcribing(Double)
}

public final class LocalTranscriptionEngine {
    private let runner: any LocalTranscriptionProcessRunning
    private let temporaryFolder: URL

    public init(runner: any LocalTranscriptionProcessRunning = FoundationLocalTranscriptionProcessRunner(),
                temporaryFolder: URL = FileManager.default.temporaryDirectory) {
        self.runner = runner
        self.temporaryFolder = temporaryFolder
    }

    /// What every process of one transcription shares.
    struct Session {
        let executable: URL
        let maximumOutputBytes: Int
        /// The time the next process may take. Throws when there is none left.
        let timeLeft: () throws -> TimeInterval
        let isCancelled: () -> Bool
    }

    /// Runs `job` as it is: one file, one language.
    public func transcribe(
        _ job: LocalTranscriptionJob, onProgress: (@Sendable (Double) -> Void)? = nil, isCancelled: @escaping () -> Bool = { false }
    ) throws -> LocalTranscriptionResult {
        try validate(job)
        let session = Session(executable: job.executableURL.standardizedFileURL, maximumOutputBytes: job.maximumOutputBytes,
                              timeLeft: { job.timeout }, isCancelled: isCancelled)
        let output = try run(job.arguments, in: session, onStandardError: onProgress.map { WhisperProgressScanner(report: $0).feed })
        if !job.expectsTimestampedJSON {
            return LocalTranscriptionResult(text: String(decoding: output.stdout, as: UTF8.self), segments: [], language: nil, provenance: job.provenance(output))
        }
        let written = try lines(of: job.audioURL.standardizedFileURL, arguments: job.arguments, in: session)
        return LocalTranscriptionResult(text: written.text, segments: written.segments, language: written.language, provenance: job.provenance(output))
    }

    /// Reads what whisper just wrote for `audio`, cleans it up, and does the stretches where it got stuck again.
    /// `arguments` are those of a run over that one file.
    func lines(of audio: URL, arguments: [String], in session: Session) throws -> (text: String, segments: [TranscriptSegment], language: String?) {
        let parsed = try Self.readSidecar(of: audio)
        let requested = arguments.value(of: "-l")
        let language = parsed.language ?? (requested == "auto" ? nil : requested)
        func clean(_ raw: [TranscriptSegment]) -> [TranscriptSegment] {
            raw.collapsingHallucinatedRepeats().droppingKnownHallucinations().droppingWrongScriptGibberish(language: language)
        }
        var segments = clean(parsed.segments)
        // A repeat loop is primed by whisper's own earlier text, so those stretches are done again without context.
        for range in parsed.segments.stuckRanges(cleaned: segments) {
            var arguments = arguments
            for flag in ["-ot", "-d", "-mc"] { arguments.remove(flag) }
            arguments += ["-mc", "0", "-ot", String(Int(range.lowerBound * 1000)), "-d", String(Int((range.upperBound - range.lowerBound) * 1000))]
            _ = try run(arguments, in: session)
            let redone = clean(try Self.readSidecar(of: audio).segments).filter { range.contains($0.startTime) }
            guard !redone.isEmpty else { continue }
            segments.removeAll { range.contains($0.startTime) }
            segments += redone
            segments.sort { $0.startTime < $1.startTime }
        }
        for index in segments.indices { segments[index].language = language }
        return (parsed.text, segments, parsed.language)
    }

    func run(_ arguments: [String], in session: Session, onStandardError: (@Sendable (Data) -> Void)? = nil) throws -> LocalTranscriptionProcessOutput {
        if session.isCancelled() { throw LocalTranscriptionError.cancelled }
        let output = try runner.run(
            executableURL: session.executable,
            arguments: arguments,
            timeout: try session.timeLeft(),
            maximumOutputBytes: session.maximumOutputBytes,
            onStandardError: onStandardError,
            isCancelled: session.isCancelled
        )
        if session.isCancelled() { throw LocalTranscriptionError.cancelled }
        guard output.exitStatus == 0 else {
            throw LocalTranscriptionError.processFailed(
                exitStatus: output.exitStatus,
                stderr: String(decoding: output.stderr, as: UTF8.self)
            )
        }
        return output
    }

    /// whisper.cpp's -oj flag writes JSON to a "<audio path>.json" sidecar file next to the input rather than printing
    /// it to stdout. It is read once and removed, so an old answer can never stand in for a missing one.
    static func takeSidecar(of audio: URL) throws -> Data {
        let sidecarURL = audio.appendingPathExtension("json")
        guard let data = try? Data(contentsOf: sidecarURL) else { throw LocalTranscriptionError.malformedTranscript }
        try? FileManager.default.removeItem(at: sidecarURL)
        return data
    }

    private static func readSidecar(of audio: URL) throws -> (text: String, segments: [TranscriptSegment], language: String?) {
        try parseTimestampedJSON(takeSidecar(of: audio).repairedUTF8)
    }

    /// `body` gets an empty folder of its own, which is gone afterwards whatever happens.
    func withTemporaryFolder<T>(_ body: (URL) throws -> T) throws -> T {
        let folder = temporaryFolder.appendingPathComponent("\(Self.folderPrefix)\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try body(folder)
    }

    private static let folderPrefix = "pendant-pieces-"

    /// Removes the folders with sound of earlier runs that were cut off: the app was closed, or it crashed. The name of a
    /// folder says which process made it. One whose process still runs stays. For the launch of the app.
    public static func removeAbandonedFolders(in folder: URL = FileManager.default.temporaryDirectory) {
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for url in found where url.lastPathComponent.hasPrefix(folderPrefix) {
            guard let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate else { continue }
            let parts = url.lastPathComponent.dropFirst(folderPrefix.count).split(separator: "-")
            let inUse: Bool
            if parts.count == 6, let process = pid_t(parts[0]) {
                // A number is used again after a while: a process that started later than the folder did not make it.
                inUse = startOfProcess(process).map { $0 <= created.addingTimeInterval(1) } ?? false
            } else {
                inUse = created > Date(timeIntervalSinceNow: -86_400) // the first version had no number in the name
            }
            if !inUse { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Nil when there is no such process.
    private static func startOfProcess(_ process: pid_t) -> Date? {
        #if os(Linux)
        return kill(process, 0) == 0 ? .distantPast : nil
        #else
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, process]
        guard sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
        #endif
    }

    func validate(_ job: LocalTranscriptionJob) throws {
        guard job.timeout > 0, job.maximumOutputBytes > 0 else { throw LocalTranscriptionError.invalidConfiguration }
        try validateRegularFile(job.executableURL, executable: true, error: .invalidExecutable(job.executableURL))
        try validateRegularFile(job.audioURL, executable: false, error: .invalidAudio(job.audioURL))
    }

    private func validateRegularFile(_ url: URL, executable: Bool, error: LocalTranscriptionError) throws {
        guard url.isFileURL else { throw error }
        if executable {
            guard FileManager.default.isExecutableFile(atPath: url.path) else { throw error }
            return
        }
        let resolved = url.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey])
        guard values?.isRegularFile == true, FileManager.default.isReadableFile(atPath: resolved.path) else { throw error }
    }
    private static func parseTimestampedJSON(_ data: Data) throws -> (text: String, segments: [TranscriptSegment], language: String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalTranscriptionError.malformedTranscript
        }
        let result = root["result"] as? [String: Any] ?? root
        let rawSegments = (result["segments"] as? [[String: Any]]) ?? (root["transcription"] as? [[String: Any]])
        guard let rawSegments else { throw LocalTranscriptionError.malformedTranscript }
        // whisper.cpp occasionally emits one malformed segment (missing text or
        // timestamps) in an otherwise-valid transcript, e.g. on very short or
        // near-silent clips. Drop just that segment rather than failing the
        // whole transcription — confirmed on real pendant recordings that
        // reproduce fine standalone but failed in-app with malformedTranscript.
        let segments = rawSegments.compactMap { item -> TranscriptSegment? in
            guard let text = item["text"] as? String else { return nil }
            let timestamps = item["timestamps"] as? [String: Any]
            guard let start = timestamp(item["start"] ?? item["t0"] ?? timestamps?["from"], centiseconds: item["t0"] != nil),
                  let end = timestamp(item["end"] ?? item["t1"] ?? timestamps?["to"], centiseconds: item["t1"] != nil), end >= start else {
                return nil
            }
            return TranscriptSegment(startTime: start, endTime: end, text: text)
        }
        let text = (result["text"] as? String) ?? segments.map(\.text).joined(separator: " ")
        return (text, segments, (result["language"] as? String) ?? (root["language"] as? String))
    }

    private static func timestamp(_ value: Any?, centiseconds: Bool) -> TimeInterval? {
        if let number = value as? NSNumber { return centiseconds ? number.doubleValue / 100 : number.doubleValue }
        guard let string = value as? String else { return nil }
        if let seconds = Double(string) { return seconds }
        let pieces = string.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard pieces.count == 3, let hours = Double(pieces[0]), let minutes = Double(pieces[1]), let seconds = Double(pieces[2]) else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }
}

public final class FoundationLocalTranscriptionProcessRunner: LocalTranscriptionProcessRunning {
    public init() {}

    public func run(executableURL: URL, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int, isCancelled: @escaping () -> Bool) throws -> LocalTranscriptionProcessOutput {
        try run(executableURL: executableURL, arguments: arguments, timeout: timeout, maximumOutputBytes: maximumOutputBytes, onStandardError: nil, isCancelled: isCancelled)
    }

    public func run(executableURL: URL, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int, onStandardError: (@Sendable (Data) -> Void)?, isCancelled: @escaping () -> Bool) throws -> LocalTranscriptionProcessOutput {
        // Above 4096, Process raises an Objective-C exception, which Swift cannot catch: the app would end.
        guard arguments.count <= 4_000 else { throw LocalTranscriptionError.tooManyArguments(arguments.count) }
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let capturedStdout = BoundedData(limit: maximumOutputBytes)
        let capturedStderr = BoundedData(limit: maximumOutputBytes)
        stdout.fileHandleForReading.readabilityHandler = { capturedStdout.append($0.availableData) }
        stderr.fileHandleForReading.readabilityHandler = {
            let chunk = $0.availableData
            capturedStderr.append(chunk)
            onStandardError?(chunk)
        }
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        do { try process.run() } catch { throw LocalTranscriptionError.launchFailed(error.localizedDescription) }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if isCancelled() {
                stop(process)
                throw LocalTranscriptionError.cancelled
            }
            if Date() >= deadline {
                stop(process)
                throw LocalTranscriptionError.timedOut
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        capturedStdout.append(stdout.fileHandleForReading.readDataToEndOfFile())
        capturedStderr.append(stderr.fileHandleForReading.readDataToEndOfFile())
        return LocalTranscriptionProcessOutput(exitStatus: process.terminationStatus, stdout: capturedStdout.data, stderr: capturedStderr.data, stdoutWasTruncated: capturedStdout.wasTruncated, stderrWasTruncated: capturedStderr.wasTruncated)
    }

    private func stop(_ process: Process) {
        process.terminate()
        let graceDeadline = Date().addingTimeInterval(1)
        while process.isRunning, Date() < graceDeadline { Thread.sleep(forTimeInterval: 0.01) }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }
}

/// Reads whisper.cpp's "progress =  45%" lines (it prints them with `-pp`) out of its stderr as they arrive, and reports
/// each rise once. With several files in one process, each counts for its weight: the seconds of audio in it.
final class WhisperProgressScanner: @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private let weights: [Double]
    private let lock = NSLock()
    private var lines = LineBuffer()
    private var file = -1
    private var last = 0.0

    init(weights: [Double] = [1], report: @escaping @Sendable (Double) -> Void) {
        self.weights = weights
        self.report = report
    }

    @Sendable func feed(_ data: Data) {
        lock.lock()
        var rises: [Double] = []
        for line in lines.add(data) {
            if line.contains(": processing '") { file += 1 }
            guard let percent = Self.percent(in: line) else { continue }
            let current = min(max(0, file), weights.count - 1)
            let value = (weights[..<current].reduce(0, +) + weights[current] * percent) / max(weights.reduce(0, +), .leastNonzeroMagnitude)
            if value > last { last = value; rises.append(value) }
        }
        lock.unlock()
        rises.forEach(report)
    }

    /// The highest percentage in `text`, as 0...1 (progress only goes up).
    static func percent(in text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"progress\s*=\s*(\d{1,3})\s*%"#) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        let values = regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { Double(text[$0]) }
        }
        return values.max().map { min(100, $0) / 100 }
    }
}

/// Puts lines together that arrive in chunks.
struct LineBuffer {
    private var rest = Data()

    mutating func add(_ chunk: Data) -> [String] {
        var parts = (rest + chunk).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        rest = parts.popLast().map { Data($0) } ?? Data()
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }
}

extension Array where Element == String {
    /// The argument after `flag`.
    func value(of flag: String) -> String? {
        firstIndex(of: flag).flatMap { indices.contains($0 + 1) ? self[$0 + 1] : nil }
    }

    /// Takes `flag` and its value out.
    mutating func remove(_ flag: String) {
        if let index = firstIndex(of: flag) { removeSubrange(index..<Swift.min(index + 2, count)) }
    }

    mutating func set(_ flag: String, to value: String) {
        if let index = firstIndex(of: flag), indices.contains(index + 1) { self[index + 1] = value } else { self += [flag, value] }
    }
}

extension LocalTranscriptionJob {
    func provenance(_ output: LocalTranscriptionProcessOutput) -> LocalTranscriptionProvenance {
        LocalTranscriptionProvenance(executableURL: executableURL.standardizedFileURL, audioURL: audioURL.standardizedFileURL, arguments: arguments,
                                     exitStatus: output.exitStatus, stdoutWasTruncated: output.stdoutWasTruncated, stderrWasTruncated: output.stderrWasTruncated)
    }
}

private final class BoundedData: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private(set) var data = Data()
    private(set) var wasTruncated = false
    init(limit: Int) { self.limit = limit }
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        let remaining = limit - data.count
        guard remaining > 0 else { wasTruncated = wasTruncated || !chunk.isEmpty; return }
        data.append(chunk.prefix(remaining))
        if chunk.count > remaining { wasTruncated = true }
    }
}

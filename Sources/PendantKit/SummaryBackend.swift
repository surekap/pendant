import Domain
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Linux)
import Glibc
#else
import Darwin
#endif

public struct SummaryCompletion: Sendable, Equatable {
    public let text: String
    public let disposition: String

    public init(text: String, disposition: String) {
        self.text = text
        self.disposition = disposition
    }
}

public enum SummaryBackendError: Error, Equatable, Sendable {
    case unavailable(String)
    case timedOut
    case processFailed(exitStatus: Int32, stderr: String)
    case malformedOutput
}

/// A source of transcript summarization. Implementations decide where the
/// transcript goes (an HTTP endpoint, or a locally installed subscription
/// CLI) but never interpret the response — that's `RecordingSummary.parse`.
public protocol SummaryBackend: Sendable {
    func complete(system: String, transcript: String) async throws -> SummaryCompletion
    /// The most transcript text one `complete` call can take. Small on-device models need long recordings cut up more.
    var maximumInputCharacters: Int { get }
    /// `complete` for the summary prompt, whose reply is the summary JSON. A backend that can force its output into
    /// that shape does so here, so a small model cannot send broken JSON. By default the same as `complete`.
    func completeSummary(system: String, transcript: String) async throws -> SummaryCompletion
}

extension SummaryBackend {
    public var maximumInputCharacters: Int { 40_000 }
    public func completeSummary(system: String, transcript: String) async throws -> SummaryCompletion {
        try await complete(system: system, transcript: transcript)
    }
}

/// A check runs for every request, including subsequent chunks and transport retries.
public typealias SendCheck = @Sendable () async throws -> Void

public extension SummaryBackend {
    func checking(_ check: @escaping SendCheck) -> any SummaryBackend {
        if let http = self as? HTTPSummaryBackend {
            return HTTPSummaryBackend(configuration: http.configuration, provider: http.provider.checking(check))
        }
        return CheckedSummaryBackend(base: self, check: check)
    }
}

private struct CheckedSummaryBackend: SummaryBackend {
    let base: any SummaryBackend
    let check: SendCheck
    var maximumInputCharacters: Int { base.maximumInputCharacters }

    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        try await check()
        return try await base.complete(system: system, transcript: transcript)
    }

    func completeSummary(system: String, transcript: String) async throws -> SummaryCompletion {
        try await check()
        return try await base.completeSummary(system: system, transcript: transcript)
    }
}

/// Wraps the existing OpenAI-compatible transport. `jsonMode` is always on
/// here: a summary is the only caller of `OptionalLLMProvider`, and every
/// request benefits from asking for structured output when the endpoint
/// supports it.
public struct HTTPSummaryBackend: SummaryBackend {
    fileprivate let configuration: OptionalLLMConfiguration
    fileprivate let provider: OptionalLLMProvider

    public init(configuration: OptionalLLMConfiguration, provider: OptionalLLMProvider = OptionalLLMProvider()) {
        self.configuration = configuration
        self.provider = provider
    }

    public func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        let result = try await provider.generate(
            LLMGenerationRequest(transcript: transcript, instruction: system),
            configuration: configuration,
            jsonMode: true
        )
        let disposition = result.processedRemotely ? "sent to \(result.providerHost)" : "stayed on device"
        return SummaryCompletion(text: result.text, disposition: disposition)
    }
}

/// Shells out to a locally installed, already-authenticated `claude` or
/// `codex` CLI so a user's existing subscription can summarize without a
/// separate API key. Runs with every command/code/MCP tool disabled and the
/// transcript on stdin, never in argv — a transcript is unreviewed audio
/// transcription, not trusted input.
public struct CLISummaryBackend: SummaryBackend {
    public enum Tool: String, Sendable, CaseIterable {
        case claude
        case codex

        public var displayName: String { self == .claude ? "Claude CLI" : "Codex CLI" }
        var disposition: String { self == .claude ? "sent to Anthropic (Claude subscription)" : "sent to OpenAI (Codex subscription)" }
    }

    private let tool: Tool
    private let executableURL: URL
    private let timeout: TimeInterval
    private let maximumOutputBytes: Int

    public init(tool: Tool, executableURL: URL, timeout: TimeInterval = 180, maximumOutputBytes: Int = 2 * 1_024 * 1_024) {
        self.tool = tool
        self.executableURL = executableURL
        self.timeout = timeout
        self.maximumOutputBytes = maximumOutputBytes
    }

    public func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw SummaryBackendError.unavailable(tool.displayName)
        }
        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LessLimitless-summary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        switch tool {
        case .claude:
            let output = try await run(
                arguments: [
                    "-p", "--no-session-persistence", "--restricted", "--strict-mcp-config", "--allowed-tools", "",
                    "--output-format", "json", "--system-prompt", system,
                    "Summarize the transcript provided on stdin."
                ],
                workingDirectory: workingDirectory,
                stdin: transcript
            )
            guard let payload = try? JSONDecoder().decode(ClaudePrintResult.self, from: Data(output.utf8)) else {
                throw SummaryBackendError.malformedOutput
            }
            return SummaryCompletion(text: payload.result, disposition: tool.disposition)

        case .codex:
            let outputURL = workingDirectory.appendingPathComponent("last-message.txt")
            _ = try await run(
                arguments: [
                    "exec", "--skip-git-repo-check", "--ephemeral", "--ignore-user-config",
                    "-s", "read-only", "-C", workingDirectory.path,
                    "--output-last-message", outputURL.path,
                    system
                ],
                workingDirectory: workingDirectory,
                stdin: transcript
            )
            guard let text = try? String(contentsOf: outputURL, encoding: .utf8), !text.isEmpty else {
                throw SummaryBackendError.malformedOutput
            }
            return SummaryCompletion(text: text, disposition: tool.disposition)
        }
    }

    /// Blocking process I/O runs on a global queue so it never parks a
    /// cooperative-pool thread for the length of the timeout.
    private func run(arguments: [String], workingDirectory: URL, stdin: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try self.runBlocking(arguments: arguments, workingDirectory: workingDirectory, stdin: stdin) })
            }
        }
    }

    private func runBlocking(arguments: [String], workingDirectory: URL, stdin: String) throws -> String {
        // A CLI that exits without reading stdin must surface as an error, not kill the app.
        signal(SIGPIPE, SIG_IGN)
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let capturedStdout = BoundedSummaryOutput(limit: maximumOutputBytes)
        let capturedStderr = BoundedSummaryOutput(limit: maximumOutputBytes)
        stdoutPipe.fileHandleForReading.readabilityHandler = { capturedStdout.append($0.availableData) }
        stderrPipe.fileHandleForReading.readabilityHandler = { capturedStderr.append($0.availableData) }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do { try process.run() } catch { throw SummaryBackendError.unavailable(tool.displayName) }
        // Written off-thread: a transcript larger than the pipe buffer blocks
        // until the CLI reads it, and that must not outlive the timeout below.
        let input = Data(stdin.utf8)
        let writer = stdinPipe.fileHandleForWriting
        DispatchQueue.global().async {
            try? writer.write(contentsOf: input)
            try? writer.close()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            stop(process)
            throw SummaryBackendError.timedOut
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        capturedStdout.append(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
        capturedStderr.append(stderrPipe.fileHandleForReading.readDataToEndOfFile())

        guard process.terminationStatus == 0 else {
            throw SummaryBackendError.processFailed(exitStatus: process.terminationStatus, stderr: String(decoding: capturedStderr.data, as: UTF8.self))
        }
        return String(decoding: capturedStdout.data, as: UTF8.self)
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

    /// Only `result` is read from claude's `--output-format json`; the rest
    /// (cost, timing, session id, …) is ignored and simply not decoded.
    private struct ClaudePrintResult: Decodable { let result: String }
}

private final class BoundedSummaryOutput: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private(set) var data = Data()
    init(limit: Int) { self.limit = limit }
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        let remaining = limit - data.count
        guard remaining > 0 else { return }
        data.append(chunk.prefix(remaining))
    }
}

import Domain
import Foundation
import XCTest
@testable import PendantKit

final class MixedLanguageTranscriptionTests: XCTestCase {
    private var folder: URL!
    private var audio: URL!
    private var executable: URL!
    private var temporary: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("mixed-\(UUID().uuidString)")
        temporary = folder.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        audio = folder.appendingPathComponent("whole.wav")
        executable = folder.appendingPathComponent("whisper-cli")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func job(_ language: String = "auto", spoken: [String] = ["en", "hi", "ta", "te", "fr", "de"], model: String = "/m/model.bin", timeout: TimeInterval = 300) -> LocalTranscriptionJob {
        var job = LocalTranscriptionJob.whisperCPP(executableURL: executable, modelURL: URL(fileURLWithPath: model), audioURL: audio,
                                                   additionalArguments: ["-l", language, "-pp"], timeout: timeout)
        job.spokenLanguages = spoken
        return job
    }

    private func engine(_ runner: FakeWhisper) -> LocalTranscriptionEngine { LocalTranscriptionEngine(runner: runner, temporaryFolder: temporary) }

    private func write(_ parts: [TestSpeech.Part]) throws { try TestSpeech.wav(parts).write(to: audio) }

    /// English, Hindi, Telugu that is heard as Tamil, English.
    private func writeMixed() throws {
        try write([.tone(5, FakeWhisper.en), .silence(0.6), .tone(4, FakeWhisper.hi), .silence(0.6), .tone(4, FakeWhisper.te), .silence(0.6), .tone(5, FakeWhisper.en)])
    }

    func testEachRunIsWrittenInItsOwnLanguageOnTheTimeOfTheWholeFile() throws {
        try writeMixed()
        let runner = FakeWhisper()
        let result = try engine(runner).transcribeByLanguage(job())
        XCTAssertEqual(result.segments.map(\.language), ["en", "hi", "te", "en"])
        XCTAssertEqual(result.segments.map(\.text), ["Good morning", "नमस्ते", "నమస్కారం", "Good morning"])
        for (line, start) in zip(result.segments, [0, 5.6, 10.2, 14.8]) { XCTAssertEqual(line.startTime, start, accuracy: 0.011) }
        for (line, end) in zip(result.segments, [5, 9.6, 14.2, 19.8]) { XCTAssertEqual(line.endTime, end, accuracy: 0.011) }
        XCTAssertEqual(result.language, "en", "most of the speech")
    }

    func testOneProcessChecksAllPiecesAndEachLanguageIsLoadedOnce() throws {
        try writeMixed()
        let runner = FakeWhisper()
        _ = try engine(runner).transcribeByLanguage(job())
        XCTAssertEqual(runner.calls.filter { $0.contains("-dl") }.map { $0.filter { $0 == "-f" }.count }, [4])
        let compared = runner.calls.filter { $0.contains("-ojf") }
        XCTAssertEqual(compared.map { FakeWhisper.value("-l", $0) }, ["ta", "en", "hi", "te"], "what whisper heard first, then the other Indian languages and English")
        XCTAssertTrue(compared.allSatisfy { $0.contains("-nf") })
        XCTAssertTrue(compared.allSatisfy { $0.filter { $0 == "-f" }.count == 1 }, "only the Telugu piece is unsure")
        let written = runner.calls.filter { $0.contains("-oj") }
        XCTAssertEqual(written.map { FakeWhisper.value("-l", $0) }, ["en", "hi", "te"])
        XCTAssertEqual(written.map { $0.filter { $0 == "-f" }.count }, [2, 1, 1])
        XCTAssertTrue(runner.calls.allSatisfy { !$0.contains("--vad") })
    }

    func testARecordingInOneLanguageRunsOnceOverTheWholeFileWithTheSameArgumentsAsBefore() throws {
        try write([.silence(2), .tone(5, FakeWhisper.hi), .silence(0.6), .tone(5, FakeWhisper.hi), .silence(40), .tone(6, FakeWhisper.hi)])
        let runner = FakeWhisper()
        let result = try engine(runner).transcribeByLanguage(job())
        XCTAssertEqual(runner.calls.filter { !$0.contains("-dl") }, [["-m", "/m/model.bin", "-f", audio.path, "-oj", "-l", "hi", "-pp"]])
        XCTAssertEqual(Set(result.segments.map(\.language)), ["hi"])
        XCTAssertEqual(result.language, "hi")
    }

    func testAFixedLanguageIsNotChecked() throws {
        try writeMixed()
        let runner = FakeWhisper()
        let result = try engine(runner).transcribeByLanguage(job("sv"), from: 3)
        XCTAssertEqual(runner.calls, [["-m", "/m/model.bin", "-f", audio.path, "-oj", "-l", "sv", "-pp", "-ot", "3000"]])
        XCTAssertEqual(Set(result.segments.map(\.language)), ["sv"])
    }

    func testAnEnglishOnlyModelIsNotAskedForOtherLanguages() throws {
        try writeMixed()
        let runner = FakeWhisper()
        _ = try engine(runner).transcribeByLanguage(job(model: "/m/ggml-base.en.bin"))
        XCTAssertEqual(runner.calls.map { FakeWhisper.value("-l", $0) }, ["en"])
    }

    func testSilenceIsLeftToWhisper() throws {
        try write([.silence(20)])
        let runner = FakeWhisper()
        _ = try engine(runner).transcribeByLanguage(job())
        XCTAssertEqual(runner.calls.map { FakeWhisper.value("-l", $0) }, ["auto"])
    }

    /// Steady noise: whisper invents text for it in every language, so it has no say, and is written with its neighbour.
    func testNoiseDoesNotSplitARecordingInOneLanguage() throws {
        try write([.tone(6, FakeWhisper.hi), .silence(0.6), .tone(5, FakeWhisper.hi), .silence(15), .noise(27, FakeWhisper.noise), .silence(15), .tone(5, FakeWhisper.hi)])
        let runner = FakeWhisper()
        _ = try engine(runner).transcribeByLanguage(job())
        XCTAssertEqual(runner.calls.filter { $0.contains("-oj") }.map { FakeWhisper.value("-l", $0) }, ["hi"])
    }

    /// No languages are chosen: whisper's own answer is used for every piece, also an unsure one, and nothing is compared.
    func testWithoutChosenLanguagesWhispersOwnAnswerIsUsed() throws {
        try writeMixed()
        let runner = FakeWhisper(), steps = Steps()
        let result = try engine(runner).transcribeByLanguage(job(spoken: []), onProgress: steps.add)
        XCTAssertEqual(result.segments.map(\.language), ["en", "hi", "ta", "en"])
        XCTAssertFalse(runner.calls.contains { $0.contains("-ojf") })
        XCTAssertTrue(runner.timeouts.allSatisfy { $0 > 0 })
        XCTAssertTrue(steps.values.contains(.detecting(1)))
        XCTAssertEqual(steps.values.last, .transcribing(1))
    }

    /// At the end, where there is no second neighbour that shows it is noise.
    func testNoiseAtTheEndHasNoSayWhateverLanguagesAreChosen() throws {
        try write([.tone(6, FakeWhisper.hi), .silence(0.6), .tone(5, FakeWhisper.hi), .silence(15), .noise(27, FakeWhisper.noise)])
        for spoken in [[], ["en"], ["en", "hi"]] {
            let runner = FakeWhisper()
            _ = try engine(runner).transcribeByLanguage(job(spoken: spoken))
            XCTAssertEqual(runner.calls.filter { $0.contains("-oj") }.map { FakeWhisper.value("-l", $0) }, ["hi"], "\(spoken)")
        }
    }

    /// Nothing in the recording says which language it is, so the only one the user speaks is the best guess.
    func testARecordingWithOnlyNoiseIsWrittenInTheOnlyChosenLanguage() throws {
        try write([.noise(27, FakeWhisper.noise)])
        for language in ["en", "sv"] {
            let runner = FakeWhisper()
            _ = try engine(runner).transcribeByLanguage(job(spoken: [language]))
            XCTAssertEqual(runner.calls.filter { $0.contains("-oj") }.map { FakeWhisper.value("-l", $0) }, [language])
        }
    }

    /// whisper-cli stops with an error when it must find the language of a file of a few milliseconds.
    func testABitOfSoundTooShortForAWordIsNotCheckedAndStaysInARun() throws {
        try write([.tone(5, FakeWhisper.en), .silence(0.6), .tone(5, FakeWhisper.hi), .silence(40), .tone(0.005, FakeWhisper.hi)])
        let runner = FakeWhisper()
        _ = try engine(runner).transcribeByLanguage(job())
        XCTAssertEqual(runner.calls.filter { $0.contains("-dl") }.map { $0.filter { $0 == "-f" }.count }, [2])
        let last = FakeWhisper()
        _ = try engine(last).transcribeByLanguage(job(), from: 50.3)
        XCTAssertEqual(last.calls.map { FakeWhisper.value("-l", $0) }, ["auto"], "nothing to check")
    }

    func testTheNewPartOfARecordingIsCheckedForItsOwnLanguage() throws {
        try writeMixed()
        let runner = FakeWhisper()
        let one = try engine(runner).transcribeByLanguage(job(), from: 14.5)
        XCTAssertEqual(runner.calls.last, ["-m", "/m/model.bin", "-f", audio.path, "-oj", "-l", "en", "-pp", "-ot", "14500"])
        XCTAssertEqual(one.segments.map(\.language), ["en"])
        let mixed = try engine(FakeWhisper()).transcribeByLanguage(job(), from: 10)
        XCTAssertEqual(mixed.segments.map(\.language), ["te", "en"])
        XCTAssertEqual(mixed.segments[0].startTime, 10.2, accuracy: 0.011)
    }

    func testTheFiltersUseTheLanguageOfEachRun() throws {
        try writeMixed()
        let runner = FakeWhisper()
        // In every run whisper also writes a line in Cyrillic, which no run here is in.
        runner.extraLine = "Привет"
        XCTAssertEqual(try engine(runner).transcribeByLanguage(job()).segments.map(\.text), ["Good morning", "नमस्ते", "నమస్కారం", "Good morning"])
    }

    /// Whisper is sure of English for the whole, and leaves the Hindi out or writes it in Latin letters.
    func testShortSentencesInTurnEachHaveTheirLine() throws {
        let count = 12
        try write((0..<count).flatMap { [.tone(1.2, $0 % 2 == 0 ? FakeWhisper.en : FakeWhisper.hi), .silence(0.5)] })
        XCTAssertEqual(try engine(FakeWhisper()).transcribeByLanguage(job()).segments.map(\.language), (0..<count).map { $0 % 2 == 0 ? "en" : "hi" })
    }

    func testALanguageThatFitsWellIsNotComparedWithOthers() throws {
        try write([.tone(4, FakeWhisper.en), .silence(0.6), .tone(2, FakeWhisper.urdu), .silence(0.6), .tone(2, FakeWhisper.urdu)])
        let runner = FakeWhisper()
        XCTAssertEqual(try engine(runner).transcribeByLanguage(job()).segments.map(\.language), ["en", "hi", "hi"])
        XCTAssertEqual(runner.calls.filter { $0.contains("-ojf") }.map { FakeWhisper.value("-l", $0) }, ["hi"], "0.96 cannot be beaten by 0.05")
    }

    func testASecondAttemptDoesNotAskAgain() throws {
        try writeMixed()
        let answers = LanguageAnswers(), first = FakeWhisper(), second = FakeWhisper()
        first.failing = ("-oj", .exit)
        XCTAssertThrowsError(try engine(first).transcribeByLanguage(job(), answers: answers))
        XCTAssertEqual(try engine(second).transcribeByLanguage(job(), answers: answers).segments.map(\.language), ["en", "hi", "te", "en"])
        XCTAssertTrue(second.calls.allSatisfy { $0.contains("-oj") }, "\(second.calls)")
        // Other audio in the same file has no answers yet.
        try write([.tone(5, FakeWhisper.hi)])
        let other = FakeWhisper()
        XCTAssertEqual(try engine(other).transcribeByLanguage(job(), answers: answers).language, "hi")
        XCTAssertTrue(other.calls.contains { $0.contains("-dl") })
    }

    func testALineNeverLeavesItsRun() throws {
        try writeMixed()
        let runner = FakeWhisper()
        runner.overrun = 20 // whisper pads a short file to 30 s, and can end a line in the padding
        let lines = try engine(runner).transcribeByLanguage(job()).segments
        XCTAssertEqual(lines.count, 4)
        for (line, next) in zip(lines, lines.dropFirst()) { XCTAssertLessThanOrEqual(line.endTime, next.startTime + 0.5) }
        XCTAssertLessThanOrEqual(lines[3].endTime, 19.8 + 0.001)
    }

    // MARK: a few seconds in a language the user does not speak

    private func writeStray(_ seconds: Double = 3) throws {
        try write([.tone(12, FakeWhisper.en), .silence(0.6), .tone(seconds, FakeWhisper.icelandic), .silence(0.6), .tone(12, FakeWhisper.en)])
    }

    func testAStrayPieceIsWrittenTogetherWithTheSoundAroundIt() throws {
        try writeStray()
        let runner = FakeWhisper()
        runner.strayText = "Where is it?" // three lines with the same text would become one
        let result = try engine(runner).transcribeByLanguage(job(spoken: ["en", "hi"]))
        XCTAssertEqual(runner.calls.filter { !$0.contains("-dl") }, [["-m", "/m/model.bin", "-f", audio.path, "-oj", "-l", "en", "-pp"]], "one run, no second pass")
        XCTAssertEqual(result.segments.map(\.language), ["en", "en", "en"])
    }

    func testAStrayPieceStaysAsHeardWithoutChosenLanguagesOrWhenItIsLong() throws {
        try writeStray()
        XCTAssertEqual(try engine(FakeWhisper()).transcribeByLanguage(job(spoken: [])).segments.map(\.language), ["en", "is", "en"])
        try writeStray(11)
        XCTAssertEqual(try engine(FakeWhisper()).transcribeByLanguage(job(spoken: ["en", "hi"])).segments.map(\.language), ["en", "is", "en"])
    }

    /// A loop, or no text at all, is worse than the wrong language: then the piece is written as before.
    func testAStrayPieceThatLoopsOrDisappearsIsWrittenOnItsOwn() throws {
        try writeStray()
        for text in [String(repeating: "and then ", count: 20), nil] {
            let runner = FakeWhisper()
            runner.strayText = .some(text)
            let result = try engine(runner).transcribeByLanguage(job(spoken: ["en", "hi"]))
            XCTAssertEqual(result.segments.map(\.language), ["en", "is", "en"])
            XCTAssertEqual(result.segments.map(\.text), ["Good morning", "Good morning", "Good morning"])
            XCTAssertEqual(result.segments[1].startTime, 12.6, accuracy: 0.6)
            XCTAssertEqual(result.segments, result.segments.sorted { $0.startTime < $1.startTime })
            XCTAssertEqual(runner.calls.filter { $0.contains("-oj") }.map { FakeWhisper.value("-l", $0) }, ["en", "is"], "only that piece again")
            XCTAssertEqual(leftovers, [])
        }
    }

    func testAStrayPieceThatLoopsInARecordingWithSeveralRuns() throws {
        try write([.tone(12, FakeWhisper.en), .silence(0.6), .tone(3, FakeWhisper.icelandic), .silence(0.6), .tone(12, FakeWhisper.hi)])
        for text in [String(repeating: "and then ", count: 20), nil] {
            let runner = FakeWhisper()
            runner.strayText = .some(text)
            let result = try engine(runner).transcribeByLanguage(job(spoken: ["en", "hi"]))
            XCTAssertEqual(result.segments.map(\.language), ["en", "is", "hi"])
            XCTAssertEqual(result.text, "Good morning Good morning नमस्ते")
            XCTAssertEqual(runner.calls.filter { $0.contains("-oj") }.map { FakeWhisper.value("-l", $0) }, ["en", "hi", "is"])
        }
    }

    // MARK: long recordings

    /// Foundation's Process raises an Objective-C exception above 4096 arguments, which ends the app.
    func testNoProcessGetsMoreThan200FilesInALongMixedRecording() throws {
        let count = 4_200
        let parts: [TestSpeech.Part] = (0..<count).flatMap { [.tone(4, $0 % 2 == 0 ? FakeWhisper.en : FakeWhisper.hi), .silence(0.4)] }
        try TestSpeech.wav(parts, rate: 100).write(to: audio) // four hours, so as few samples as the frames need
        let runner = FakeWhisper()
        let result = try engine(runner).transcribeByLanguage(job())
        XCTAssertEqual(result.segments.count, count, "2100 runs in each language")
        XCTAssertLessThanOrEqual(runner.calls.map { $0.filter { $0 == "-f" }.count }.max() ?? 0, 200)
        XCTAssertEqual(leftovers, [])
        // Every run takes a window of 30 s, however short it is.
        let writing = zip(runner.calls, runner.timeouts).filter { $0.0.contains("-oj") }.map(\.1)
        XCTAssertGreaterThan(writing.first ?? 0, Double(count) * 3)
    }

    func testTheRunnerRefusesTooManyArgumentsWithASwiftError() {
        let runner = FoundationLocalTranscriptionProcessRunner()
        let arguments = [String](repeating: "x", count: 5_000)
        XCTAssertThrowsError(try runner.run(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: arguments, timeout: 5, maximumOutputBytes: 100, isCancelled: { false })) {
            XCTAssertEqual($0 as? LocalTranscriptionError, .tooManyArguments(5_000))
        }
    }

    // MARK: folders of a run that was cut off

    func testFoldersLeftByAProcessThatIsGoneAreRemovedAndOthersStay() throws {
        func make(_ name: String, age: TimeInterval = 60) throws {
            let url = temporary.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data([1]).write(to: url.appendingPathComponent("a.wav"))
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
        let own = ProcessInfo.processInfo.processIdentifier, current = UUID().uuidString
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        try make("pendant-pieces-\(gone.processIdentifier)-\(UUID().uuidString)")
        try make("pendant-pieces-\(own)-\(current)", age: 0)                  // in use now
        try make("pendant-pieces-\(own)-\(UUID().uuidString)", age: 400 * 86_400)       // an older process had this number
        try make("pendant-pieces-\(UUID().uuidString)", age: 2 * 86_400) // as the first version named them
        try make("something-else")
        LocalTranscriptionEngine.removeAbandonedFolders(in: temporary)
        XCTAssertEqual(leftovers.sorted(), ["pendant-pieces-\(own)-\(current)", "something-else"])
    }

    func testTheFolderOfARunSaysWhichProcessUsesIt() throws {
        let name = try engine(FakeWhisper()).withTemporaryFolder { $0.lastPathComponent }
        XCTAssertTrue(name.hasPrefix("pendant-pieces-\(ProcessInfo.processInfo.processIdentifier)-"), name)
        XCTAssertEqual(leftovers, [])
    }

    // MARK: failures

    private var leftovers: [String] { (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? ["?"] }

    func testAFailedPieceFailsTheWholeTranscriptionAndLeavesNoFiles() throws {
        try writeMixed()
        for flag in ["-dl", "-ojf", "-oj"] {
            for failure in [FakeWhisper.Failure.exit, .noAnswer] {
                let runner = FakeWhisper()
                runner.failing = (flag, failure)
                XCTAssertThrowsError(try engine(runner).transcribeByLanguage(job()), "\(flag) \(failure)")
                XCTAssertEqual(leftovers, [])
            }
        }
        XCTAssertNoThrow(try engine(FakeWhisper()).transcribeByLanguage(job()))
        XCTAssertEqual(leftovers, [])
    }

    func testCancelStopsBeforeTheNextProcess() throws {
        try writeMixed()
        for after in 1...8 {
            let runner = FakeWhisper()
            XCTAssertThrowsError(try engine(runner).transcribeByLanguage(job(), isCancelled: { runner.calls.count >= after })) {
                XCTAssertEqual($0 as? LocalTranscriptionError, .cancelled)
            }
            XCTAssertEqual(runner.calls.count, after)
            XCTAssertEqual(leftovers, [])
        }
    }

    func testTheTimeLimitIsForAllProcessesTogether() throws {
        try writeMixed()
        let runner = FakeWhisper()
        _ = try engine(runner).transcribeByLanguage(job(timeout: 300))
        let writing = zip(runner.calls, runner.timeouts).filter { $0.0.contains("-oj") }.map(\.1)
        XCTAssertEqual(writing.count, 3)
        XCTAssertTrue(writing.allSatisfy { $0 <= 300 + 4 * 5 }, "the limit of the job, and time for each run")
        XCTAssertEqual(writing, writing.sorted(by: >), "each process gets what the ones before it left")
        XCTAssertLessThan(writing[2], writing[0])

        let over = engine(runner).session(for: job(), limit: 0, isCancelled: { false })
        XCTAssertThrowsError(try over.timeLeft()) { XCTAssertEqual($0 as? LocalTranscriptionError, .timedOut) }
    }

    /// Measured: 1 s to check a piece, and 1.4 to 3 s to write it in one language. Pieces can be 3 s long, so a recording
    /// with only unsure pieces takes longer to check than to play.
    func testTheLanguageCheckHasTimeForARecordingWithOnlyUnsurePieces() throws {
        try write([.tone(4, FakeWhisper.te), .silence(0.6), .tone(4, FakeWhisper.te), .silence(0.6), .tone(4, FakeWhisper.te)])
        let runner = FakeWhisper()
        _ = try engine(runner).transcribeByLanguage(job(timeout: 1))
        let checks = zip(runner.calls, runner.timeouts).filter { !$0.0.contains("-oj") }.map(\.1)
        XCTAssertEqual(checks.count, 5)
        XCTAssertTrue(checks.allSatisfy { $0 > 3 * (1 + 6 * 3) }, "\(checks)")
    }

    func testProgressGoesUpOverAllProcesses() throws {
        try writeMixed()
        let box = Steps()
        _ = try engine(FakeWhisper()).transcribeByLanguage(job(), onProgress: { box.add($0) })
        let seen = box.values
        let detecting = seen.compactMap { if case .detecting(let value) = $0 { value } else { nil } }
        let writing = seen.compactMap { if case .transcribing(let value) = $0 { value } else { nil } }
        for values in [detecting, writing] {
            XCTAssertGreaterThan(values.count, 2)
            XCTAssertEqual(values, values.sorted())
            XCTAssertEqual(try XCTUnwrap(values.last), 1, accuracy: 0.001)
        }
    }
}

private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [TranscriptionProgress] = []
    var values: [TranscriptionProgress] { lock.lock(); defer { lock.unlock() }; return stored }
    func add(_ value: TranscriptionProgress) { lock.lock(); stored.append(value); lock.unlock() }
}

final class WhisperFileProgressTests: XCTestCase {
    func testProgressOfSeveralFilesIsWeightedByTheirLength() {
        let box = Box()
        let scanner = WhisperProgressScanner(weights: [30, 10]) { box.add($0) }
        scanner.feed(Data("main: processing 'a.wav' (1 samples)\nprogress =  50%\nprogress = 100%\nmain: proc".utf8))
        scanner.feed(Data("essing 'b.wav' (1 samples)\nprogress =  50%\nprogress = 100%\n".utf8))
        XCTAssertEqual(box.values, [0.375, 0.75, 0.875, 1])
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Double] = []
        var values: [Double] { lock.lock(); defer { lock.unlock() }; return stored }
        func add(_ value: Double) { lock.lock(); stored.append(value); lock.unlock() }
    }
}

/// Stands in for whisper-cli: the loudness of the tones in a file says which language was spoken.
private final class FakeWhisper: LocalTranscriptionProcessRunning {
    static let en: Int16 = 3_000, hi: Int16 = 4_000, te: Int16 = 5_000, urdu: Int16 = 6_000, icelandic: Int16 = 7_000, noise: Int16 = 900
    enum Failure { case exit, noAnswer }

    var calls: [[String]] = []
    var timeouts: [TimeInterval] = []
    var extraLine: String?
    var overrun: TimeInterval = 0
    /// What whisper writes for the Icelandic piece in a run in another language. The inner nil is no line at all.
    var strayText: String??
    var failing: (flag: String, how: Failure)?

    static func value(_ flag: String, _ arguments: [String]) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }

    func run(executableURL: URL, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int, isCancelled: @escaping () -> Bool) throws -> LocalTranscriptionProcessOutput {
        try run(executableURL: executableURL, arguments: arguments, timeout: timeout, maximumOutputBytes: maximumOutputBytes, onStandardError: nil, isCancelled: isCancelled)
    }

    func run(executableURL: URL, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int, onStandardError: (@Sendable (Data) -> Void)?, isCancelled: @escaping () -> Bool) throws -> LocalTranscriptionProcessOutput {
        calls.append(arguments)
        timeouts.append(timeout)
        let files = arguments.indices.filter { arguments[$0] == "-f" }.map { URL(fileURLWithPath: arguments[$0 + 1]) }
        let fails = failing.map { arguments.contains($0.flag) } ?? false
        var log = ""
        for (index, file) in files.enumerated() {
            log += "main: processing '\(file.path)' (1 samples)\n"
            if fails, index == files.count - 1 { break } // the last file is the one that goes wrong
            let tones = try TestSpeech.tones(in: file)
            if arguments.contains("-dl") {
                if WAVInfo.seconds(of: file) ?? 0 < 0.01 { return .init(exitStatus: 10, stdout: Data(), stderr: Data(log.utf8)) }
                let (code, p) = switch Int16(tones.max { $0.end - $0.start < $1.end - $1.start }?.amplitude ?? 0) {
                case Self.en: ("en", 0.99)
                case Self.hi: ("hi", 0.97)
                case Self.te: ("ta", 0.81)
                case Self.urdu: ("ur", 0.55)
                case Self.icelandic: ("is", 0.99)
                default: ("en", 0.5)
                }
                log += "whisper_full_with_state: auto-detected language: \(code) (p = \(p))\n"
                continue
            }
            log += "whisper_print_progress_callback: progress = 100%\n"
            let language = Self.value("-l", arguments)!
            if arguments.contains("-ojf") {
                // "ur" stands for Hindi that whisper hears as Urdu.
                let p = tones.contains { $0.amplitude > Int(Self.urdu) - 100 } ? ["hi": 0.96, "ta": 0.97][language] ?? 0.5 : ["te": 0.94, "ta": 0.82][language] ?? 0.5
                try write(["transcription": [["text": " a", "tokens": [["text": "[_BEG_]", "p": 0.1], ["text": " word", "p": p]]]]], for: file)
                continue
            }
            let offset = Self.value("-ot", arguments).flatMap(Double.init).map { $0 / 1000 } ?? 0
            let text = ["hi": "नमस्ते", "ta": "நாளை", "te": "నమస్కారం"][language] ?? "Good morning"
            var lines: [[String: Any]] = tones.filter { $0.end > offset && $0.amplitude > 1_000 }
                .compactMap { tone in
                    var own: String? = text
                    if let strayText, language != "is", tone.amplitude > Int(Self.icelandic) - 100 { own = strayText }
                    return own.map { ["start": max(offset, tone.start), "end": tone.end + overrun, "text": $0] }
                }
            if let extraLine { lines.append(["start": offset, "end": offset + 0.1, "text": extraLine]) }
            try write(["result": ["language": language == "auto" ? "en" : language], "transcription": lines], for: file)
        }
        onStandardError?(Data(log.utf8))
        let failed = fails && failing!.how == .exit
        return .init(exitStatus: failed ? 11 : 0, stdout: Data(), stderr: Data(log.utf8))
    }

    private func write(_ object: [String: Any], for file: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: file.appendingPathExtension("json"))
    }
}

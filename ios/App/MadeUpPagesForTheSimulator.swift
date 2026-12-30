#if targetEnvironment(simulator)
import Domain
import Foundation
import PendantKit

/// The simulator has no Bluetooth. Start the app with `-madeUpPages <count> -madeUpFrom <number>` to store made-up pages.
/// They hold silence. After each 400 pages there is a pause of 10 minutes, so that there is more than one recording.
enum MadeUpPagesForTheSimulator {
    static func store(in ledger: PendantPageLedger, pendantID: String) {
        let count = UserDefaults.standard.integer(forKey: "madeUpPages")
        guard count > 0 else { return }
        let first = UserDefaults.standard.integer(forKey: "madeUpFrom"), start = Date.now.addingTimeInterval(-Double(count) * 1.5 - Double(count / 400) * 600)
        for place in 0..<count {
            let number = first + place
            let page = PendantPageIdentity(deviceID: pendantID, sessionID: "1", runID: "2", sequence: number, pageIndex: number)
            guard ledger.record(for: page) == nil else { continue }
            _ = try? ledger.ingest(MadeUpPage.data(at: start.addingTimeInterval(Double(place) * 1.5 + Double(place / 400) * 600)), for: page, receivedAt: .now)
        }
    }
}

/// What a start in the simulator can ask for, because nobody taps there: `-madeUpLink <link code>` and
/// `-madeUpScreen state|link|recording|local`, with `-madeUpTitle <title> -madeUpPart Text|Notes|Tasks` for a recording.
@MainActor
enum MadeUpStart {
    static let link = UserDefaults.standard.string(forKey: "madeUpLink")
    static let screen = UserDefaults.standard.string(forKey: "madeUpScreen")
    static let title = UserDefaults.standard.string(forKey: "madeUpTitle")
    static let part = UserDefaults.standard.string(forKey: "madeUpPart").flatMap(RecordingView.Part.init)
}

/// The simulator has no speech engine. `-madeUpDraft ready|download|english|none` gives one with made-up lines.
struct MadeUpQuickEngine: QuickEngine {
    private let kind: String
    init?() {
        guard let kind = UserDefaults.standard.string(forKey: "madeUpDraft") else { return nil }
        self.kind = kind
    }

    func language() async -> QuickLanguage {
        switch kind {
        case "download": UserDefaults.standard.bool(forKey: "madeUpDownloaded") ? .ready("mul-IN") : .needsDownload("mul-IN")
        case "english": .needsDownload("en-IN")
        case "none": .none
        default: .ready("mul-IN")
        }
    }

    func download(_ language: String) async throws {
        try await Task.sleep(for: .seconds(3))
        UserDefaults.standard.set(true, forKey: "madeUpDownloaded")
    }

    func pieces(in file: URL, language: String) async throws -> [LivePiece] {
        try await Task.sleep(for: .seconds(2))
        let lines = ["We can send the revised price on Monday.", "Hum kal payment bhej denge, but the invoice is not ready.", "Then we need the drawings before Friday."]
        return lines.enumerated().map { place, line in
            let start = 5 + Double(place) * 60
            let words = line.split(separator: " ").enumerated().map { LiveWord(text: " \($1)", start: start + Double($0) * 0.4, end: start + Double($0) * 0.4 + 0.3, confidence: 0.9) }
            return LivePiece(recognizer: LiveRecognizer(locale: language, languages: ["en"]), words: words, end: start + 10, isFinal: true)
        }
    }
}

enum MadeUpPage {
    /// A page in the form of the Pendant, with `frames` times 20 ms of silence.
    static func data(at time: Date, frames: Int = 75) -> Data {
        func varint(_ value: UInt64) -> Data {
            var value = value, data = Data()
            while value >= 0x80 { data.append(UInt8(value & 0x7F) | 0x80); value >>= 7 }
            data.append(UInt8(value))
            return data
        }
        func field(_ number: UInt64, _ value: UInt64) -> Data { varint(number << 3) + varint(value) }
        func field(_ number: UInt64, _ bytes: Data) -> Data { varint(number << 3 | 2) + varint(UInt64(bytes.count)) + bytes }
        // The shortest Opus packet: only its first byte, which says "20 ms".
        let audio = field(4, Data([0xF8])) + field(10, 1) + field(11, 1)
        return field(1, UInt64(time.timeIntervalSince1970 * 1_000)) + (0..<frames).reduce(into: Data()) { data, _ in data += field(3, field(2, audio)) }
    }
}

/// Live text without a Pendant: `-madeUpLive text|older|silent` starts it, and gives a made-up page each 1.5 seconds.
@MainActor
enum MadeUpLiveStart {
    private static let kind = UserDefaults.standard.string(forKey: "madeUpLive")
    static let isOn = kind != nil

    static func run(_ live: Live) {
        guard let kind else { return }
        Task {
            // `-madeUpLiveWaits YES`: a person taps "Go live".
            if !UserDefaults.standard.bool(forKey: "madeUpLiveWaits") { try? await Task.sleep(for: .seconds(2)); live.start() }
            for number in 0... {
                try? await Task.sleep(for: .milliseconds(1_500))
                guard kind != "silent" else { continue }
                let chunk = LiveChunk(number: number, previous: number - 1, start: .now.addingTimeInterval(-1.5), samples: 24_000, packets: Array(repeating: Data([0xF8]), count: 75))
                live.take(kind == "older" ? .older(seconds: 720 - number) : .chunk(chunk), of: PendantPageIdentity(deviceID: "made-up", sessionID: "1", runID: "2", sequence: number, pageIndex: number), now: .now)
            }
        }
    }
}

/// One made-up word for each piece of sound.
actor MadeUpLiveEngine: LiveTranscriber {
    private static let text = "We can send the revised price on Monday. Hum kal payment bhej denge, but the invoice is not ready. Then we need the drawings before Friday. Theek hai, I will call them after lunch.".split(separator: " ")
    private var output: AsyncThrowingStream<LivePiece, Error>.Continuation?
    private var recognizer = LiveRecognizer(locale: "mul-IN", languages: ["en"])
    private var words: [LiveWord] = [], said = 0

    func start(_ recognizers: [LiveRecognizer]) async throws -> AsyncThrowingStream<LivePiece, Error> {
        (recognizer, words) = (recognizers[0], [])
        let (pieces, output) = AsyncThrowingStream.makeStream(of: LivePiece.self)
        self.output = output
        return pieces
    }

    func hear(_ samples: [Float], at time: TimeInterval) async {
        let end = time + Double(samples.count) / 16_000
        let count = max(1, Int((end - time) * 2)) // two words in a second
        for place in 0..<count {
            let start = time + (end - time) * Double(place) / Double(count)
            words.append(LiveWord(text: " \(Self.text[said % Self.text.count])", start: start, end: start + 0.3, confidence: 0.9))
            said += 1
        }
        let isFinal = words.last?.text.hasSuffix(".") == true || words.count > 12
        output?.yield(LivePiece(recognizer: recognizer, words: words, end: end, isFinal: isFinal))
        if isFinal { words = [] }
    }

    func finish() async {
        if let last = words.last { output?.yield(LivePiece(recognizer: recognizer, words: words, end: last.end, isFinal: true)) }
        output?.finish()
        (output, words) = (nil, [])
    }
}
#else
/// Only in the simulator.
enum MadeUpLiveStart { static let isOn = false }
#endif

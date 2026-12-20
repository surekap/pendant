import Crypto
import Foundation

/// What whisper said about the languages of one recording, for a second attempt after a failure: the check takes most of
/// the time. Only in memory. An answer belongs to the sound itself, so it can never be used for other audio.
public final class LanguageAnswers: @unchecked Sendable {
    struct Key: Hashable { let sound: Data; let model: String }
    private struct Written: Hashable { let key: Key; let language: String }

    private let lock = NSLock()
    private var detections: [Key: WhisperLanguageDetector.Detection] = [:]
    private var scores: [Written: Double?] = [:]

    public init() {}

    static func key(of file: URL, model: String) throws -> Key {
        Key(sound: Data(SHA256.hash(data: try Data(contentsOf: file))), model: model)
    }

    func detection(_ key: Key) -> WhisperLanguageDetector.Detection? { lock.withLock { detections[key] } }
    func save(_ detection: WhisperLanguageDetector.Detection, for key: Key) { lock.withLock { detections[key] = detection } }

    /// Nil when it was never written in `language`; `.some(nil)` when that gave no words.
    func score(_ key: Key, _ language: String) -> Double?? { lock.withLock { scores[Written(key: key, language: language)] } }
    func save(_ score: Double?, for key: Key, _ language: String) { lock.withLock { scores[Written(key: key, language: language)] = .some(score) } }
}

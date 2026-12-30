#if canImport(AVFoundation)
import Domain
import Foundation

/// One file on the import screen of both apps, before the person says yes.
public struct ImportDraft: Identifiable, Equatable, Sendable {
    /// What the app knows about this file from before.
    public enum Before: Equatable, Sendable {
        case new
        /// The same file is here already. It is not imported a second time.
        case here
        /// The person deleted it. It comes back only when they say so.
        case deleted
        /// The person deleted the audio and kept the text.
        case textOnly
    }

    public let id: UUID
    public let url: URL
    public var file: SoundFile?
    /// In plain words. Then the file cannot be imported.
    public var problem: String?
    /// The last try failed, in plain words. The person can try again.
    public var failure: String?
    /// Nil until the file or the person says it.
    public var start: Date?
    public var isPlaud = false
    public var before = Before.new
    /// The person wants a deleted recording back.
    public var again = false

    public static func look(at url: URL) async -> ImportDraft {
        do {
            let file = try await SoundFile.look(at: url)
            guard file.seconds <= ImportPlan.longest else { throw SoundFile.Problem.tooLong }
            return ImportDraft(url: url, file: file)
        } catch { return ImportDraft(url: url, problem: text(error)) }
    }

    init(id: UUID = UUID(), url: URL, file: SoundFile) { (self.id, self.url, self.file, start, isPlaud) = (id, url, file, file.start, file.isPlaud) }
    init(id: UUID = UUID(), url: URL, problem: String) { (self.id, self.url, self.problem) = (id, url, problem) }

    /// The file does not say when it began, so the person must.
    public var needsTime: Bool { file != nil && file?.start == nil }

    /// Nil while something is missing, or when there is nothing to do.
    public var plan: ImportPlan? {
        guard let file, let start, problem == nil else { return nil }
        switch before {
        case .new: break
        case .deleted: guard again else { return nil }
        case .here, .textOnly: return nil
        }
        return ImportPlan(file: file, start: start, timeFrom: start == file.start ? .file : .person, device: isPlaud ? "Plaud" : "Imported")
    }

    /// For this file, something is still open.
    public var waitsForThePerson: Bool { file != nil && problem == nil && start == nil && (before == .new || (before == .deleted && again)) }

    /// From the inbox of the Mac. Nil when it does not know the file. Only a complete recording is "here": the file completes
    /// one that was cut off.
    public static func before(_ state: RecordingState?, of sha256: String) -> Before {
        switch state?.place {
        case RecordingState.Place.deleted?: .deleted
        case RecordingState.Place.textOnly?: .textOnly
        case RecordingState.Place.library? where state?.isComplete == true && state?.originals.contains { $0.sha256 == sha256 } == true: .here
        default: .new // also a row that an older app removed: the import brings it back
        }
    }

    public static func text(_ error: any Error) -> String {
        switch error as? SoundFile.Problem {
        case .notReadable?: return "This file has no sound that can be read, or it is damaged."
        case .noSound?: return "This file is empty."
        case .tooLong?: return "This file has more than 36 hours of sound. Cut it into shorter files first."
        case .changed?: return "This file changed while it was read. Try again."
        case nil: break
        }
        #if os(macOS)
        switch error as? RecordingInbox.Problem {
        case .isDeleted?: return "You deleted this recording."
        case .notStored?: return "The disk did not take the file. Is it full?"
        default: break
        }
        #endif
        if let code = (error as? CocoaError)?.code, [.fileWriteOutOfSpace, .fileWriteUnknown].contains(code) { return "The disk did not take the file. Is it full?" }
        return "The file could not be imported. Try again."
    }
}
#endif

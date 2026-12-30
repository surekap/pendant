import Foundation

// The messages of `/v1/recordings`: sound parts and originals of all devices, from the iPhone to the Mac. The contract stays
// version 1. An older Mac answers 404, and then everything waits on the iPhone.

public extension PageAnswer.Problem {
    /// A person deleted this recording on one of the two devices. Do not send it again.
    static let deleted = "deleted"
    /// A person deleted its audio and kept its text. Do not send it again.
    static let textOnly = "textOnly"
    /// The Mac has this part already, made from the same original by another app. Its bytes are not the same. Nothing is lost.
    static let alreadyHere = "alreadyHere"
    /// The bytes came as they were sent, but they are no good part. The Mac kept them, apart from the others.
    static let damaged = "damaged"
}

/// What the Mac has of one recording.
public struct RecordingState: Codable, Equatable, Sendable, Identifiable {
    public enum Place {
        /// Not in the library yet.
        public static let arriving = "arriving"
        public static let library = "library"
        /// A person deleted the audio on the Mac. The text stays.
        public static let textOnly = "textOnly"
        public static let deleted = "deleted"
        /// It was in the library, and its row is gone without the mark "deleted". That is never a reason to delete anything.
        public static let notInLibrary = "notInLibrary"
        /// The Mac cannot read its note about this recording.
        public static let problem = "problem"
    }

    public struct Original: Codable, Equatable, Sendable {
        public var sha256: String
        /// The numbers of the first missing pieces.
        public var missing: [Int]
        /// All of it is on the Mac's disk, and its hash is right.
        public var isWhole: Bool
        public init(sha256: String, missing: [Int], isWhole: Bool) { (self.sha256, self.missing, self.isWhole) = (sha256, missing, isWhole) }
    }

    public var id: UUID
    /// One of `Place`. A newer Mac can send another text.
    public var place: String
    /// The numbers of the first missing parts, before the last one that the Mac has, and of parts that went bad there.
    public var missing: [Int]
    public var hasEnd: Bool
    /// Sound that came after the import and is not in the recording, because a person changed it.
    public var hasMoreSound: Bool
    public var originals: [Original]

    public init(id: UUID, place: String, missing: [Int] = [], hasEnd: Bool = false, hasMoreSound: Bool = false, originals: [Original] = []) {
        (self.id, self.place, self.missing, self.hasEnd, self.hasMoreSound, self.originals) = (id, place, missing, hasEnd, hasMoreSound, originals)
    }

    /// The Mac has the sound and every original completely.
    public var isComplete: Bool { hasEnd && missing.isEmpty && originals.allSatisfy { $0.isWhole && $0.missing.isEmpty } }
}

public struct RecordingStates: Codable, Equatable, Sendable {
    public var recordings: [RecordingState]
    public init(recordings: [RecordingState]) { self.recordings = recordings }
}

/// The body of `/v1/recordings/delete` and `/v1/recordings/import-again`.
public struct RecordingIDs: Codable, Equatable, Sendable {
    public var ids: [UUID]
    public init(ids: [UUID]) { self.ids = ids }
}

import Domain
import Foundation

/// The audio of a recording as the user saw it: exactly the pages of its last import, in order. A cut, the delete of a
/// stretch and a merge work only on this. A time in the audio means something else as soon as one of its pages is
/// different, but pages that arrive after the last one change nothing.
public struct ShownAudio: Equatable, Sendable {
    public struct Cut: Equatable, Sendable {
        /// Which of the given times this cut is for.
        public let index: Int
        /// The page where the new piece starts, and where that is in the audio.
        public let pageKey: String
        public let startSeconds: TimeInterval
        /// False when the new piece has no sound yet. Then the import makes no recording of it.
        public var hasSound = true
    }

    /// The transcript that a piece has after a cut.
    public struct PieceTranscript: Equatable, Sendable {
        /// All of its audio is transcribed.
        public let isComplete: Bool
        /// How far its audio is transcribed. Nil when nothing is, or it is not known.
        public let through: TimeInterval?
    }

    public static let changedProblem = "The recording is different now: Pendant pages arrived, or the time between recordings was changed. Nothing was cut, merged or deleted. Look at the recording again, then repeat."
    public static let pagesProblem = "The stored Pendant pages are not exactly the audio of this recording, so nothing was cut, merged or deleted. You can still play or delete the whole recording."
    public static let growingProblem = "A selected recording is still growing. Wait until it ends, or disconnect the Pendant, then merge again."
    public static let shortProblem = "Select a longer stretch. It must have at least one Pendant page (about 1.5 seconds)."

    static let onePageProblem = "This recording has only one Pendant page with sound, and a page cannot be cut."
    static let firstPageProblem = "A cut cannot fall inside the first Pendant page with sound. Move the edge of the stretch to the start of the recording, or to a later time."

    /// Every page that the user saw, also the ones without sound.
    public let pages: [PendantPageIdentity]
    /// Where each page with sound starts in the audio.
    public let offsets: [PendantPageAudioOffset]
    public let seconds: TimeInterval
    /// The pages of the encounter that arrived after the last import the user saw.
    public let newPages: [PendantPageIdentity]
    let newPagesHaveSound: Bool

    /// `count` is how many of the pages the user saw.
    init(_ session: PendantSessionManifest, count: Int? = nil) {
        let count = count ?? session.contributions.count
        let seen = PendantSessionManifest(index: session.index, contributions: Array(session.contributions.prefix(count)), openingBoundary: nil, closingBoundary: nil)
        pages = seen.contributions.map(\.identity)
        offsets = PendantVaultSessionPipeline.audioOffsets(of: seen)
        seconds = Double(seen.contributions.reduce(0) { $0 + $1.sampleCounts.reduce(0, +) }) / Double(OpusDecoder.sampleRate)
        let new = session.contributions.dropFirst(count)
        newPages = new.map(\.identity)
        newPagesHaveSound = new.contains { !$0.sampleCounts.isEmpty }
    }

    /// Why the recordings in `shown` are not what the user saw any more, after an import that gave `now`. Nil when
    /// their audio is the same.
    public static func problem(shown: [LibraryRecording], now: [LibraryRecording]) -> String? {
        let same = shown.allSatisfy { old in now.contains { $0.id == old.id && $0.mediaRelativePath == old.mediaRelativePath } }
        return same ? nil : changedProblem
    }

    /// Why these recordings may not be merged after the import that gave `now`. `audio` is what
    /// `PendantVaultSessionPipeline.stillShown` gives for `shown`: it tells growth from any other change.
    public static func mergeProblem(shown: [LibraryRecording], now: [LibraryRecording], audio: [ShownAudio?]) -> String? {
        guard let problem = problem(shown: shown, now: now) else { return nil }
        let onlyGrew = audio.count == shown.count && audio.allSatisfy { $0 != nil } && shown.allSatisfy { old in now.contains { $0.id == old.id } }
        return onlyGrew ? growingProblem : problem
    }

    /// Why there is no piece between these times.
    public func stretchProblem(from: TimeInterval?, to: TimeInterval?) -> String {
        guard offsets.count > 1 else { return Self.onePageProblem }
        return [from, to].contains { $0.map { $0 < offsets[1].startSeconds } ?? false } ? Self.firstPageProblem : Self.shortProblem
    }

    /// The transcript of each piece after these cuts. `through` is how far the audio before the cut was transcribed, and
    /// `pieces` is what the recordings have after the import. There is one less when the new pages have no sound.
    public func transcripts(after cuts: [Cut], through: TimeInterval?, pieces: [ShownAudio?]) -> [PieceTranscript] {
        let all = pages + newPages
        let starts = [0] + cuts.map { cut in all.firstIndex { $0.stableKey == cut.pageKey } ?? all.count } + [all.count]
        let offsets = [0] + cuts.map(\.startSeconds) + [.infinity]
        return pieces.enumerated().map { index, piece in
            // Another page before or between these ones: the lines are not certain to be at the right place.
            guard let through, let piece, index <= cuts.count, starts[index] < starts[index + 1],
                  piece.pages.starts(with: all[starts[index]..<starts[index + 1]]) else { return PieceTranscript(isComplete: false, through: nil) }
            let done = min(min(through, offsets[index + 1]) - offsets[index], piece.seconds)
            return done > 0.01 ? PieceTranscript(isComplete: done > piece.seconds - 0.01, through: done) : PieceTranscript(isComplete: false, through: nil)
        }
    }

    /// The cuts for these times, in time order. A cut falls at the start of the page that has the time, so it never
    /// goes into the chosen line. A time in the first page, or a second one in the same page, gives no cut.
    /// With `atEnd`, also one at the first new page, if there is one. Its index is the number of times.
    public func cuts(at times: [TimeInterval], atEnd: Bool = false) -> [Cut] {
        var seen = Set<String>()
        var cuts = times.indices.sorted { times[$0] < times[$1] }.compactMap { index -> Cut? in
            guard let page = offsets.dropFirst().last(where: { $0.startSeconds <= times[index] }),
                  seen.insert(page.pageKey).inserted else { return nil }
            return Cut(index: index, pageKey: page.pageKey, startSeconds: page.startSeconds)
        }
        if atEnd, let first = newPages.first {
            cuts.append(Cut(index: times.count, pageKey: first.stableKey, startSeconds: seconds, hasSound: newPagesHaveSound))
        }
        return cuts
    }

    /// The pages between two cuts. Without a time, from the start or to the end. Nil when a time gives no cut of its
    /// own: then there is no such piece.
    public func pages(from: TimeInterval?, to: TimeInterval?) -> [PendantPageIdentity]? {
        let times = [from, to].compactMap { $0 }
        let cuts = cuts(at: times)
        guard cuts.count == times.count else { return nil }
        func place(_ index: Int) -> Int? { pages.firstIndex { $0.stableKey == cuts[index].pageKey } }
        guard let start = from == nil ? 0 : place(0), let end = to == nil ? pages.count : place(cuts.count - 1), start < end else { return nil }
        return Array(pages[start..<end])
    }
}

extension LibraryRecording {
    /// After the new pages were cut off, this is exactly the audio that the user saw, so its summary and its translation
    /// are still true. `whole` is the recording before the cut, and `seconds` is where the cut fell.
    public mutating func keepText(of shown: LibraryRecording, from whole: LibraryRecording, through seconds: TimeInterval) {
        englishSegments = whole.englishSegments.filter { $0.startTime < seconds }
        generatedArtifacts = shown.generatedArtifacts.map { old in whole.generatedArtifacts.first { $0.id == old.id } ?? old }
    }
}

/// How several recordings become one.
public struct JoinPlan: Equatable, Sendable {
    /// The first page of each recording after the first one.
    public let pageKeys: [String]
    /// Where each of them starts in the joined audio.
    public let offsets: [TimeInterval]
}

extension PendantLibraryPages {
    /// The plan to merge these recordings, given in time order. Nil unless the joined audio would be exactly the pages
    /// that each of them showed, one after another.
    public func joinPlan(for recordings: [LibraryRecording]) throws -> JoinPlan? {
        let parts = try pipeline().shownAudio(of: recordings).compactMap { $0 }
        guard parts.count == recordings.count, let first = parts.first?.pages.first else { return nil }
        let keys = parts.dropFirst().compactMap { $0.pages.first?.stableKey }
        guard let joined = try pipeline(joining: keys).encounter(containing: first.stableKey), joined.pages == parts.flatMap(\.pages) else { return nil }
        var offset: TimeInterval = 0
        return JoinPlan(pageKeys: keys, offsets: parts.dropLast().map { offset += $0.seconds; return offset })
    }
}

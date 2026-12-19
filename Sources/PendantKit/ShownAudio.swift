import Domain
import Foundation

/// The audio of a recording as the user saw it: exactly the pages of its last import, in order. A cut, the delete of a
/// stretch and a merge work only on this. A time in the audio means something else as soon as one page is different.
public struct ShownAudio: Equatable, Sendable {
    public struct Cut: Equatable, Sendable {
        /// Which of the given times this cut is for.
        public let index: Int
        /// The page where the new piece starts, and where that is in the audio.
        public let pageKey: String
        public let startSeconds: TimeInterval
    }

    public static let changedProblem = "The recording is different now: Pendant pages arrived, or the time between recordings was changed. Nothing was cut, merged or deleted. Look at the recording again, then repeat."
    public static let pagesProblem = "The stored Pendant pages are not exactly the audio of this recording, so nothing was cut, merged or deleted."

    /// Every page, also the ones without sound.
    public let pages: [PendantPageIdentity]
    /// Where each page with sound starts in the audio.
    public let offsets: [PendantPageAudioOffset]
    public let seconds: TimeInterval

    init(_ session: PendantSessionManifest) {
        pages = session.contributions.map(\.identity)
        offsets = PendantVaultSessionPipeline.audioOffsets(of: session)
        seconds = Double(session.contributions.reduce(0) { $0 + $1.sampleCounts.reduce(0, +) }) / Double(OpusDecoder.sampleRate)
    }

    /// Why the recordings in `shown` are not what the user saw any more, after an import that gave `now`. Nil when
    /// their audio is the same.
    public static func problem(shown: [LibraryRecording], now: [LibraryRecording]) -> String? {
        let same = shown.allSatisfy { old in now.contains { $0.id == old.id && $0.mediaRelativePath == old.mediaRelativePath } }
        return same ? nil : changedProblem
    }

    /// The cuts for these times, in time order. A cut falls at the start of the page that has the time, so it never
    /// goes into the chosen line. A time in the first page, or a second one in the same page, gives no cut.
    public func cuts(at times: [TimeInterval]) -> [Cut] {
        var seen = Set<String>()
        return times.indices.sorted { times[$0] < times[$1] }.compactMap { index in
            guard let page = offsets.dropFirst().last(where: { $0.startSeconds <= times[index] }),
                  seen.insert(page.pageKey).inserted else { return nil }
            return Cut(index: index, pageKey: page.pageKey, startSeconds: page.startSeconds)
        }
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

import Foundation

public extension LibraryRecording {
    /// The transcript with its marks, and its English version, of each piece after these cuts. An English line goes
    /// where its line goes, and has the same times. `deleted` is the piece that is deleted next.
    func text(cutAt cuts: [TranscriptCut], deleting deleted: Int? = nil) -> [(transcript: MarkedTranscript, english: [TranscriptSegment])] {
        let english = Dictionary(englishSegments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return marked.cut(at: cuts, deleting: deleted).map { piece in
            (piece, piece.lines.compactMap { line in english[line.id]?.moved(from: line.startTime, to: line.endTime) })
        }
    }

    /// Takes the title, what the user wrote and what the summary found from a recording that is about to be deleted.
    /// This one is the first part that is left of it.
    mutating func takeNotes(from other: inout LibraryRecording) {
        title = other.title
        tags = other.tags
        notes = other.notes
        actionItems = other.actionItems.map { $0.moved(to: id) }
        decisions = other.decisions
        openQuestions = other.openQuestions
        // If the delete fails, they are not in the library twice.
        other.notes = ""
        other.actionItems = []
        other.decisions = []
        other.openQuestions = []
    }
}

public extension ActionItem {
    /// The same task in another recording.
    func moved(to recording: UUID) -> ActionItem {
        ActionItem(id: id, text: text, owner: owner, state: state, recordingID: recording, sourceSegmentID: sourceSegmentID,
                   editedFrom: editedFrom, sentToReminders: sentToReminders)
    }
}

extension StretchPlan {
    /// The transcript lines that a delete takes. It divides them in the same way as the cut.
    struct Lines: Equatable {
        /// The lines that go.
        var going = 0
        /// Lines that go, but leave part of their sound.
        var leaving = 0
        /// Lines that stay, but lose part of their sound.
        var losing = 0
    }

    func lines(of recording: LibraryRecording) -> Lines {
        let gone = linesThatGo(of: recording), enough = 0.05
        var result = Lines()
        for line in recording.transcriptSegments {
            let start = cutStart ?? 0, end = cutEnd ?? .infinity
            let inside = min(line.endTime, end) - max(line.startTime, start)
            if gone.contains(line.id) {
                result.going += 1
                if line.endTime - line.startTime - inside >= enough { result.leaving += 1 }
            } else if inside >= enough { result.losing += 1 }
        }
        return result
    }

    /// The text of the question before a delete of this stretch of `recording`.
    public func deleteMessage(for recording: LibraryRecording) -> String {
        let lines = lines(of: recording), hasText = !recording.transcriptSegments.isEmpty
        func count(_ number: Int, _ name: String) -> String { "\(number) \(name)\(number == 1 ? "" : "s")" }
        var parts: [String?]
        if isWhole {
            parts = ["This is the whole recording. Its audio, transcript\(hasText ? " (\(count(lines.going, "line")))" : ""), summary, notes and tasks are removed permanently.", difference]
        } else {
            let sound = String(format: "%.1f s of sound", seconds)
            parts = [lines.going > 0 ? "\(sound) and \(count(lines.going, "transcript line")) are removed permanently." : "\(sound) is removed permanently.",
                     hasText && lines.going == 0 ? "No transcript line goes." : nil, difference]
            let partly = [
                lines.losing > 0 ? "\(count(lines.losing, "line")) that \(lines.losing == 1 ? "stays loses part of its" : "stay lose part of their") sound" : nil,
                lines.leaving > 0 ? "\(count(lines.leaving, "line")) that \(lines.leaving == 1 ? "goes leaves part of its" : "go leave part of their") sound" : nil
            ].compactMap { $0 }
            if !partly.isEmpty { parts.append(partly.joined(separator: ", and ") + ".") }
            switch (recording.latestSummary != nil, recording.latestCleanText != nil) {
            case (true, true): parts.append("The summary and the clean text are also removed, because they are about the whole recording.")
            case (true, false): parts.append("The summary is also removed, because it is about the whole recording.")
            case (false, true): parts.append("The clean text is also removed, because it is about the whole recording.")
            case (false, false): break
            }
        }
        parts.append("This can't be undone.")
        if !isWhole { parts.append("What is left stays in the library.") }
        return parts.compactMap { $0 }.joined(separator: " ")
    }
}

/// Why the text was not divided. Nothing was saved then.
public enum CutTextError: Error {
    /// The lines that would go are not those that the user confirmed.
    case linesChanged
    /// There is not one recording for each piece.
    case notThePieces

    public static let linesProblem = "The transcript of this stretch is not the same as when you chose it, so nothing was deleted. Look at it again, then repeat."

    /// What to tell the user when the sound was cut, but the text is not with its parts yet.
    public static func partsProblem(deleting: Bool, then: String? = nil) -> String {
        [deleting ? "Nothing was deleted, but the recording is now in parts." : "The recording is now in parts, but its text was not divided.",
         "All its notes and text are still on the first part. Do not delete that part before you copy them.", then].compactMap { $0 }.joined(separator: " ")
    }
}

public extension StretchPlan {
    /// The delete would take exactly the lines of `shown` that the dialog counted. `now` is the recording as it is
    /// saved, and `grownAt` is where its new sound starts, if it has grown.
    func takesTheLines(of shown: LibraryRecording, in now: LibraryRecording, grownAt: TimeInterval?) -> Bool {
        let end = cutEnd == nil ? grownAt.map { [TranscriptCut(time: $0, audioOffset: $0)] } ?? [] : []
        return goingLines(in: pieces(of: now, cutAt: cuts + end)) == goingLines(in: pieces(of: shown, cutAt: cuts))
    }
}

extension StretchPlan {
    /// The place of the piece that goes.
    private var deletedPiece: Int { cutStart == nil ? 0 : 1 }
    private var cuts: [TranscriptCut] { cutTimes.map { TranscriptCut(time: $0, audioOffset: $0) } }

    typealias Pieces = [(transcript: MarkedTranscript, english: [TranscriptSegment])]

    /// The text of each piece when this stretch is deleted. The dialog, the check and the action all divide it here.
    func pieces(of recording: LibraryRecording, cutAt cuts: [TranscriptCut]) -> Pieces {
        recording.text(cutAt: cuts, deleting: deletedPiece)
    }

    private func goingLines(in pieces: Pieces) -> Set<UUID> {
        deletedPiece < pieces.count ? Set(pieces[deletedPiece].transcript.lines.map(\.id)) : []
    }

    fileprivate func linesThatGo(of recording: LibraryRecording) -> Set<UUID> { goingLines(in: pieces(of: recording, cutAt: cuts)) }

    fileprivate func takes(_ pieces: Pieces, asShownIn shown: LibraryRecording) -> Bool { goingLines(in: pieces) == linesThatGo(of: shown) }
}

public extension [LibraryRecording] {
    /// Gives each piece of a cut recording its text. The first one is the recording as it is saved now, with all of its
    /// text, and the others are the new pieces. With `plan`, that stretch is deleted next: the lines that go must be
    /// those of `shown`, what the user saw, and the notes and tasks move to what is left.
    mutating func divideText(cutAt cuts: [TranscriptCut], deleting plan: StretchPlan? = nil, shown: LibraryRecording? = nil) throws {
        guard let whole = first, count == cuts.count + 1 else { throw CutTextError.notThePieces }
        let pieces = plan?.pieces(of: whole, cutAt: cuts) ?? whole.text(cutAt: cuts)
        if let plan, let shown, !plan.takes(pieces, asShownIn: shown) { throw CutTextError.linesChanged }
        for index in indices {
            self[index].setTranscript(pieces[index].transcript, heard: whole.language)
            self[index].englishSegments = pieces[index].english
            self[index].setTags(whole.tags) // a part that is Private already stays so
        }
        if plan?.leavesNotesBehind == true, count > 1 {
            var gone = self[0]
            self[1].takeNotes(from: &gone)
            self[0] = gone
        }
    }
}

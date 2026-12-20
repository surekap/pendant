import Foundation

public extension LibraryRecording {
    /// The transcript with its marks, and its English version, of each piece after these cuts. An English line goes
    /// where its line goes, and has the same times.
    func text(cutAt cuts: [TranscriptCut]) -> [(transcript: MarkedTranscript, english: [TranscriptSegment])] {
        let english = Dictionary(englishSegments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return marked.cut(at: cuts).map { piece in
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
        let pieces = recording.transcriptSegments.cut(at: cutTimes.map { TranscriptCut(time: $0, audioOffset: $0) })
        let gone = Set(pieces[cutStart == nil ? 0 : 1].map(\.id)), enough = 0.05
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

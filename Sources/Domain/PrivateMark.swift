import Foundation

/// A recording with this tag never goes to another app: not through the gateway, the MCP, export v1 or the command-line
/// tool. It is a tag and not a field, because an older app that saves the library keeps a tag and loses a field.
public enum PrivateMark {
    public static let tag = "Private"

    public static func isMark(_ tag: String) -> Bool {
        tag.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(Self.tag) == .orderedSame
    }
}

extension LibraryRecording {
    public var isPrivate: Bool { tags.contains(where: PrivateMark.isMark) }
    /// The tags to show. The mark has its own switch.
    public var visibleTags: [String] { tags.filter { !PrivateMark.isMark($0) } }

    public mutating func setPrivate(_ on: Bool) {
        if !on { tags = visibleTags } else if !isPrivate { tags.append(PrivateMark.tag) }
    }

    /// From the field for tags: it can add the mark, and never removes it.
    public mutating func setTags(_ new: [String]) {
        let marks = tags.filter(PrivateMark.isMark), adds = new.contains(where: PrivateMark.isMark)
        tags = new.filter { !PrivateMark.isMark($0) } + marks
        if adds { setPrivate(true) }
    }

    /// The tags of a merge, each one time. The mark of one part counts for all.
    public static func joinedTags(of parts: [LibraryRecording]) -> [String] {
        var tags: [String] = []
        for tag in parts.flatMap(\.visibleTags) where !tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) { tags.append(tag) }
        return parts.contains(where: \.isPrivate) ? tags + [PrivateMark.tag] : tags
    }
}

extension PhoneEdit {
    /// The switch of the iPhone, in the message for tags that every version of the Mac app knows.
    public static func privateMark(_ on: Bool, on recording: LibraryRecording) -> PhoneEdit {
        on ? .tags(added: [PrivateMark.tag], removed: []) : .tags(added: [], removed: recording.tags.filter(PrivateMark.isMark))
    }
}

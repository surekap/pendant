import CoreFoundation
import Domain
import Foundation

public typealias MCPObject = [String: Any]

struct MCPToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Recheck the app permission on every call, including subsequent pages and direct ID lookups.
public struct TranscriptTools {
    public enum Access: Sendable {
        /// The switch and the tag in Settings → AI assistants.
        case settings
        /// All recordings without the Private mark. The caller has checked the permission of the client.
        case everything
    }

    let root: URL
    let access: Access

    public init(root: URL, access: Access) { (self.root, self.access) = (root, access) }

    private static let paging: MCPObject = [
        "offset": [
            "type": "integer", "minimum": 0,
            "description": "Use nextOffset from a previous page with the same filters.",
        ],
        "limit": ["type": "integer", "minimum": 1, "maximum": 40],
    ]
    static let search = "search_recordings"
    static let read = "get_transcript"

    private static func definition(_ name: String, _ description: String, _ fields: MCPObject, required: [String] = [])
        -> MCPObject
    {
        let schema: MCPObject = [
            "type": "object", "properties": fields.merging(paging) { a, _ in a },
            "required": required, "additionalProperties": false,
        ]
        return [
            "name": name, "description": description, "inputSchema": schema,
            "annotations": [
                "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false,
            ],
        ]
    }

    static let definitions = [
        definition(
            search,
            """
            Find ready conversations, newest first. Omit query to browse. Dates are inclusive recording start days on the Mac.
            Returns one matching line per recording when available. Use get_transcript for context. Default 10 recordings.
            """,
            [
                "query": [
                    "type": "string",
                    "description": "Literal phrase in the title or a visible line. Use one phrase per search.",
                ],
                "from": ["type": "string", "format": "date"],
                "to": ["type": "string", "format": "date"],
                "tag": ["type": "string", "description": "Exact recording tag."],
                "speaker": [
                    "type": "string",
                    "description": "Exact displayed name or unnamed speaker label. Check speakerGuessed.",
                ],
            ]),
        definition(
            read,
            """
            Read original visible lines of one recording with speaker, language, wall time and audio positions.
            Optional time window in seconds, inclusive start and exclusive end. Page with nextOffset until absent. Default 30 lines.
            """,
            [
                "recordingId": ["type": "string", "format": "uuid"],
                "startSeconds": ["type": "number", "minimum": 0],
                "endSeconds": ["type": "number", "minimum": 0],
            ], required: ["recordingId"]),
    ]

    func call(_ name: String, arguments: MCPObject) throws -> MCPObject {
        guard let tool = Self.definitions.first(where: { $0["name"] as? String == name }),
            let schema = tool["inputSchema"] as? MCPObject, let fields = schema["properties"] as? MCPObject
        else { throw MCPToolError("Unknown tool.") }
        for (key, value) in arguments {
            guard let spec = fields[key] as? MCPObject else { throw MCPToolError("Unsupported argument.") }
            let valid: Bool
            if spec["type"] as? String == "string" {
                valid =
                    (value as? String).map {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 512
                    } ?? false
            } else if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                valid =
                    n.doubleValue.isFinite && n.doubleValue >= 0
                    && (spec["type"] as? String != "integer" || value is Int)
            } else {
                valid = false
            }
            guard valid else { throw MCPToolError("Invalid \(key).") }
        }
        let limit = arguments["limit"] as? Int ?? (name == Self.search ? 10 : 30)
        let offset = arguments["offset"] as? Int ?? 0
        guard (1...40).contains(limit) else { throw MCPToolError("Use a limit of 1 to 40.") }

        let permission = access == .settings ? MCPAccess.load(in: root) : nil
        guard permission?.enabled ?? true else {
            throw MCPToolError("Transcript access is off. See Settings → AI assistants (MCP) in Chinwaggle.")
        }
        let file = root.appendingPathComponent("library.json")
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
            file.resolvingSymlinksInPath().standardizedFileURL == file.standardizedFileURL,
            let library = try? LocalLibraryStore.readOnlyRecordings(in: root),
            let hidden = try? MergedRecordings(root: root).privateIDs(of: library)
        else { throw MCPToolError("Cannot read the configured library.") }
        let scope = LibraryFilter(tag: permission.flatMap { $0.tag.isEmpty ? nil : $0.tag })
        let recordings = library.filter { recording in
            scope.matches(recording) && !hidden.contains(recording.id) && recording.processingState == .ready
                && recording.transcriptSegments.contains { !recording.hiddenSegmentIDs.contains($0.id) }
        }
        if name == Self.search {
            return try search(recordings, arguments, limit: limit, offset: offset)
        }
        guard let rawID = arguments["recordingId"] as? String, let id = UUID(uuidString: rawID),
            let recording = recordings.first(where: { $0.id == id })
        else { throw MCPToolError("Recording unavailable. Use a recordingId from search_recordings.") }

        let start = arguments["startSeconds"] as? Double ?? 0
        let end = arguments["endSeconds"] as? Double ?? .infinity
        guard start < end else { throw MCPToolError("endSeconds must be after startSeconds.") }
        let segments = recording.visibleSegments.filter {
            ($0.endTime > start || $0.startTime >= start) && $0.startTime < end
        }
        var result = metadata(recording)
        var lines: [MCPObject] = []
        var characters = 0
        for segment in segments.dropFirst(offset).prefix(limit) {
            characters += segment.text.count
            if !lines.isEmpty && characters > 16_000 { break }
            lines.append(line(segment, recording))
        }
        result["lines"] = lines
        if offset < segments.count - lines.count { result["nextOffset"] = offset + lines.count }
        return result
    }

    private func search(_ recordings: [LibraryRecording], _ args: MCPObject, limit: Int, offset: Int) throws -> MCPObject {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        func day(_ key: String) throws -> Date? {
            guard let raw = args[key] as? String else { return nil }
            guard let date = formatter.date(from: raw), formatter.string(from: date) == raw else {
                throw MCPToolError("Use a valid YYYY-MM-DD date.")
            }
            return date
        }
        let from = try day("from")
        let until = try day("to").flatMap { formatter.calendar.date(byAdding: .day, value: 1, to: $0) }
        if let from, let until, from >= until { throw MCPToolError("Date range is reversed.") }
        let filter = LibraryFilter(from: from, until: until, tag: args["tag"] as? String)
        let speaker = args["speaker"] as? String
        let query = args["query"] as? String
        func matches(_ text: String) -> Bool {
            guard let query else { return true }
            return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var results: [MCPObject] = []
        var skip = offset
        let candidates = recordings.filter(filter.matches).sorted {
            ($0.startedAt, $0.id.uuidString) > ($1.startedAt, $1.id.uuidString)
        }
        for recording in candidates {
            let titleMatch = matches(recording.title)
            let hit =
                (query == nil && speaker == nil)
                ? nil
                : recording.visibleSegments.first { segment in
                    if let speaker {
                        guard let label = segment.speaker,
                            recording.speakerName(label).caseInsensitiveCompare(speaker) == .orderedSame
                        else {
                            return false
                        }
                    }
                    return matches(segment.text) || (speaker != nil && titleMatch)
                }
            guard hit != nil || (speaker == nil && titleMatch) else { continue }
            if skip > 0 {
                skip -= 1
                continue
            }
            if results.count == limit { return ["recordings": results, "nextOffset": offset + results.count] }
            var item = metadata(recording)
            if let hit { item["match"] = line(hit, recording) }
            results.append(item)
        }
        return ["recordings": results]
    }

    private func metadata(_ recording: LibraryRecording) -> MCPObject {
        [
            "recordingId": recording.id.uuidString, "title": recording.title,
            "startedAt": recording.startedAt.ISO8601Format(), "updatedAt": recording.updatedAt.ISO8601Format(),
            "timeZone": TimeZone.current.identifier,
        ]
    }

    private func line(_ segment: TranscriptSegment, _ recording: LibraryRecording) -> MCPObject {
        var data: MCPObject = [
            "segmentId": segment.id.uuidString, "text": segment.text,
            "spokenAt": recording.wallClock(atOffset: segment.startTime).ISO8601Format(),
            "startSeconds": segment.startTime, "endSeconds": segment.endTime,
        ]
        data["language"] = segment.language ?? recording.language
        if let label = segment.speaker {
            data["speaker"] = recording.speakerName(label)
            data["speakerGuessed"] = recording.guessedSpeakerLabels.contains(label)
        }
        return data
    }
}

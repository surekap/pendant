import Foundation

/// JSON whose shape the app does not know: the schema of a tool, its arguments, and data that a service wants back unchanged.
public enum JSONValue: Hashable, Sendable {
    case null, bool(Bool), int(Int), double(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public subscript(key: String) -> JSONValue? { if case .object(let all) = self { all[key] } else { nil } }
    public var string: String? { if case .string(let value) = self { value } else { nil } }
    public var array: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    public var object: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
    public var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    public var int: Int? {
        switch self {
        case .int(let value): value
        case .double(let value): Int(exactly: value)
        default: nil
        }
    }

    public init(parsing data: Data) throws { self = try JSONDecoder().decode(JSONValue.self, from: data) }
    public init(parsing text: String) throws { try self.init(parsing: Data(text.utf8)) }

    /// The same value always gives the same bytes: the caches of the services need that, and so does the yes for an action.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public var text: String { (try? encoded()).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    public mutating func set(_ key: String, _ value: JSONValue?) {
        guard case .object(var all) = self else { return }
        all[key] = value
        self = .object(all)
    }

    /// The same without a secret: a server can say the token in its answer, and the AI must not get it.
    func hiding(_ secret: String) -> JSONValue {
        switch self {
        case .string(let text): .string(text.replacingOccurrences(of: secret, with: "[token]"))
        case .array(let all): .array(all.map { $0.hiding(secret) })
        case .object(let all): .object(Dictionary(all.map { ($0.replacingOccurrences(of: secret, with: "[token]"), $1.hiding(secret)) }) { first, _ in first })
        default: self
        }
    }

    /// Adds text to a text field, as the streams of the services do.
    mutating func append(_ more: String, to key: String) { set(key, .string((self[key]?.string ?? "") + more)) }
}

extension JSONValue: Codable {
    public init(from decoder: any Decoder) throws {
        let box = try decoder.singleValueContainer()
        if box.decodeNil() { self = .null }
        else if let value = try? box.decode(Bool.self) { self = .bool(value) }
        else if let value = try? box.decode(Int.self) { self = .int(value) }
        else if let value = try? box.decode(Double.self) { self = .double(value) }
        else if let value = try? box.decode(String.self) { self = .string(value) }
        else if let value = try? box.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try box.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .null: try box.encodeNil()
        case .bool(let value): try box.encode(value)
        case .int(let value): try box.encode(value)
        case .double(let value): try box.encode(value)
        case .string(let value): try box.encode(value)
        case .array(let value): try box.encode(value)
        case .object(let value): try box.encode(value)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(elements) { $1 }) }
}

/// Checks the arguments of a tool before it runs. It knows the simple words of JSON Schema. Others do not count: the tool
/// itself has the last word.
enum JSONSchemaCheck {
    static let mostBytes = 20_000, mostDepth = 12

    /// The schema of a server as a service gets it: only known words with the right kind of value. A service refuses a wrong one,
    /// and that would stop each question. Rules that are left out here are checked by the server itself. Nil: it cannot be used.
    static func forService(_ schema: JSONValue) -> JSONValue? {
        guard schema["type"]?.string == "object", schema.text.utf8.count <= mostBytes, let all = cleaned(schema, depth: 0), refersWell(all, in: all) else { return nil }
        return all
    }

    private static func cleaned(_ schema: JSONValue, depth: Int) -> JSONValue? {
        if case .bool = schema { return depth > 0 ? schema : nil }
        guard depth <= mostDepth, let fields = schema.object else { return nil }
        func inner(_ one: JSONValue) -> JSONValue? { cleaned(one, depth: depth + 1) }
        /// Nil when one of them cannot be used.
        func inner(_ all: [String: JSONValue]) -> JSONValue? {
            let new = all.compactMapValues { inner($0) }
            return new.count == all.count ? .object(new) : nil
        }
        var new: [String: JSONValue] = [:]
        for (key, value) in fields {
            switch key {
            case "type":
                let types = value.array ?? [value]
                guard !types.isEmpty, Set(types).count == types.count, types.allSatisfy({ ["null", "boolean", "string", "array", "object", "number", "integer"].contains($0.string ?? "") }) else { return nil }
                new[key] = value
            case "properties":
                guard let all = value.object, all.keys.allSatisfy({ name in (1...64).contains(name.utf8.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) } }), let good = inner(all) else { return nil }
                new[key] = good
            case "$defs", "definitions":
                guard let all = value.object, let good = inner(all) else { return nil }
                new[key] = good
            case "items" where value.array != nil: break // an old form
            case "items", "additionalProperties":
                guard let good = inner(value) else { return nil }
                new[key] = good
            case "anyOf", "oneOf", "allOf":
                // The services take no choice between schemas at the top.
                guard depth > 0, let all = value.array, !all.isEmpty else { break }
                let good = all.compactMap { inner($0) }
                guard good.count == all.count else { return nil }
                new[key] = .array(good)
            case "required":
                let names = (value.array ?? []).compactMap(\.string)
                if !names.isEmpty { new[key] = .array(Set(names).sorted().map { .string($0) }) }
            case "enum": if let all = value.array, !all.isEmpty, Set(all).count == all.count { new[key] = value }
            case "const", "default": new[key] = value
            case "title", "description", "format": if value.string != nil { new[key] = value }
            case "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum":
                switch value { case .int, .double: new[key] = value; default: break }
            case "minLength", "maxLength", "minItems", "maxItems", "minProperties", "maxProperties": if let number = value.int, number >= 0 { new[key] = .int(number) }
            case "uniqueItems": if value.bool != nil { new[key] = value }
            case "$ref":
                guard value.string != nil else { return nil }
                new[key] = value
            default: break
            }
        }
        return .object(new)
    }

    /// Each reference leads to a schema that is there after the cleaning, and not in a circle of references only.
    private static func refersWell(_ schema: JSONValue, in all: JSONValue) -> Bool {
        if schema["$ref"] != nil {
            var place = schema, steps = 0
            while let path = place["$ref"]?.string {
                guard steps < 10, let next = target(path, in: all) else { return false }
                (place, steps) = (next, steps + 1)
            }
        }
        func isWell(_ one: JSONValue?) -> Bool { one.map { refersWell($0, in: all) } ?? true }
        return ["properties", "$defs", "definitions"].allSatisfy { schema[$0]?.object?.values.allSatisfy(isWell) ?? true }
            && ["anyOf", "oneOf", "allOf"].allSatisfy { schema[$0]?.array?.allSatisfy(isWell) ?? true }
            && isWell(schema["items"]) && isWell(schema["additionalProperties"])
    }

    private static func target(_ path: String, in all: JSONValue) -> JSONValue? {
        guard path == "#" || path.hasPrefix("#/") else { return nil }
        let found = path.split(separator: "/").dropFirst().reduce(Optional(all)) { place, piece in
            if let list = place?.array { return Int(piece).flatMap { list.indices.contains($0) ? list[$0] : nil } }
            return place?[piece.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")]
        }
        return switch found { case .object, .bool: found; default: nil }
    }

    static func fits(_ value: JSONValue, _ schema: JSONValue) -> Bool {
        if let allowed = schema["enum"]?.array, !allowed.contains(value) { return false }
        let types = schema["type"].map { $0.array?.compactMap(\.string) ?? [$0.string].compactMap { $0 } } ?? []
        guard types.isEmpty || types.contains(where: { isType(value, $0) }) else { return false }
        if case .object(let fields) = value {
            let known = schema["properties"]?.object ?? [:]
            for case .string(let key) in schema["required"]?.array ?? [] where fields[key] == nil { return false }
            if schema["additionalProperties"]?.bool == false, fields.keys.contains(where: { known[$0] == nil }) { return false }
            return fields.allSatisfy { key, field in known[key].map { fits(field, $0) } ?? true }
        }
        if case .array(let items) = value, let schema = schema["items"] { return items.allSatisfy { fits($0, schema) } }
        return true
    }

    private static func isType(_ value: JSONValue, _ type: String) -> Bool {
        switch (type, value) {
        case ("null", .null), ("boolean", .bool), ("string", .string), ("array", .array), ("object", .object), ("number", .int), ("number", .double): true
        case ("integer", _): value.int != nil
        default: false
        }
    }
}

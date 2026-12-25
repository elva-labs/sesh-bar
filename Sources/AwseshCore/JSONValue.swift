import Foundation

typealias JSONObject = [String: JSONValue]

/// An untyped JSON document. Files shared with awsesh are edited through this
/// type so that fields this app doesn't know about survive a rewrite.
enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode(JSONObject.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var int: Int? {
        switch self {
        case .integer(let value): return Int(value)
        case .number(let value): return Int(exactly: value.rounded(.towardZero))
        default: return nil
        }
    }

    var array: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var object: JSONObject? {
        if case .object(let value) = self { return value }
        return nil
    }
}

extension JSONObject {
    /// The JSON object a value encodes to. Nil optionals are left out.
    init(encoding value: some Encodable) throws {
        self = try AwseshJSON.decoder.decode(JSONObject.self, from: AwseshJSON.encoder.encode(value))
    }

    func decoded<T: Decodable>(as type: T.Type) throws -> T {
        try AwseshJSON.decoder.decode(type, from: AwseshJSON.encoder.encode(self))
    }

    /// This object with `other`'s fields added or replaced.
    func overlaid(with other: JSONObject) -> JSONObject {
        merging(other) { _, new in new }
    }

    /// The string entries of a nested object; entries of other types are skipped.
    func strings(at path: String...) -> [String: String] {
        var current = self
        for key in path { current = current[key]?.object ?? [:] }
        return current.compactMapValues(\.string)
    }

    /// Set a nested value, creating objects on the way. Nil removes the value
    /// along with any object it leaves empty.
    mutating func set(_ value: JSONValue?, at path: String...) {
        set(value, at: path[...])
    }

    private mutating func set(_ value: JSONValue?, at path: ArraySlice<String>) {
        guard let key = path.first else { return }
        let rest = path.dropFirst()
        if rest.isEmpty {
            self[key] = value
            return
        }
        guard value != nil || self[key] != nil else { return }
        var child = self[key]?.object ?? [:]
        child.set(value, at: rest)
        self[key] = value == nil && child.isEmpty ? nil : .object(child)
    }
}

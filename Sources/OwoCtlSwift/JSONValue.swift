import Foundation

/// `Sendable`, `Equatable`, `Codable` JSON value representation for strict Swift 6 concurrency.
public enum JSONValue: Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            guard doubleVal.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite floating point JSON number is disallowed"
                )
            }
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Non-finite floating point JSON number is disallowed"
                    )
                )
            }
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

/// Helper converting an `Encodable` struct into a `[String: JSONValue]` dictionary.
public func encodeToJSONObject<T: Encodable>(_ value: T) throws -> [String: JSONValue] {
    let encoder = JSONEncoder()
    let data = try encoder.encode(value)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    guard case .object(let map) = decoded else {
        throw OwoCtlError.invalidFrame("encoded payload did not produce a JSON object")
    }
    return map
}

/// Helper decoding a `Decodable` struct from a `[String: JSONValue]` dictionary.
public func decodeFromJSONObject<T: Decodable>(_ type: T.Type, from object: [String: JSONValue]) throws -> T {
    let data = try JSONEncoder().encode(JSONValue.object(object))
    do {
        return try JSONDecoder().decode(T.self, from: data)
    } catch {
        throw OwoCtlError.invalidFrame("failed to decode \(T.self): \(error)")
    }
}

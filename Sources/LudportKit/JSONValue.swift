import Foundation

/// An object: the shape of player state, shared state and event data.
public typealias JSONObject = [String: JSONValue]

/// Any value a room carries: what JSON has, plus raw bytes. The same values as in the JavaScript SDK.
///
/// Write values with literals: `room.setMine(["x": 10, "y": 20.5, "name": "Ada", "ready": true])`.
/// Read them with the typed accessors: `player.state["x"]?.doubleValue`.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    /// JSON has one number type. Integers up to 2^53 are exact.
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)
    /// Raw bytes, such as a packed map or a sound. In a room they take their own size plus 2 or 3 bytes; every other
    /// Ludport library reads them too. As JSON text they are `{"$bytes": "<base64>"}`.
    case bytes(Data)

    public var isNull: Bool { if case .null = self { return true } else { return false } }
    public var boolValue: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    public var doubleValue: Double? { if case .number(let n) = self { return n } else { return nil } }
    /// The number as an Int when it is a whole number in Int's range.
    public var intValue: Int? {
        guard case .number(let n) = self, n.rounded() == n, n >= -9_007_199_254_740_992, n <= 9_007_199_254_740_992 else { return nil }
        return Int(n)
    }
    public var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { return a } else { return nil } }
    public var objectValue: JSONObject? { if case .object(let o) = self { return o } else { return nil } }
    public var bytesValue: Data? { if case .bytes(let d) = self { return d } else { return nil } }

    /// `value["key"]` on an object, nil otherwise.
    public subscript(key: String) -> JSONValue? { objectValue?[key] }
    /// `value[0]` on an array, nil when out of range or not an array.
    public subscript(index: Int) -> JSONValue? {
        guard let a = arrayValue, a.indices.contains(index) else { return nil }
        return a[index]
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode(JSONObject.self) { self = .object(o) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a JSON value") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .bytes(let d): try c.encode(["$bytes": d.base64EncodedString()])
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

extension JSONValue {
    public init(_ value: Int) { self = .number(Double(value)) }
    public init(_ value: Double) { self = .number(value) }
    public init(_ value: Float) { self = .number(Double(value)) }
    public init(_ value: Bool) { self = .bool(value) }
    public init(_ value: String) { self = .string(value) }
    public init(_ value: Data) { self = .bytes(value) }

    /// Encodes any Encodable value (a struct of your game state, say) as JSON.
    public init<T: Encodable>(encoding value: T) throws {
        let data = try JSONEncoder().encode(value)
        self = try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Decodes this JSON into a Decodable type.
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(self))
    }
}

extension JSONValue: CustomStringConvertible {
    public var description: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let d = try? enc.encode(self) else { return "null" }
        return String(decoding: d, as: UTF8.self)
    }
}

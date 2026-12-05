import Foundation

/// A JSON value that can be compared, hashed and serialized in a stable form.
/// Ornetic never re-serializes Claude Code's `.claude.json`; this type only
/// carries MCP server definitions and the app's own files.
public enum JSONValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    // MARK: Accessors

    public var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o } else { return nil } }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { return a } else { return nil } }
    public var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
    public var boolValue: Bool? { if case .bool(let b) = self { return b } else { return nil } }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    // MARK: Parsing

    public static func parse(_ data: Data) throws -> JSONValue {
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return try JSONValue(foundation: obj)
    }

    public static func parse(_ string: String) throws -> JSONValue {
        try parse(Data(string.utf8))
    }

    public init(foundation obj: Any) throws {
        switch obj {
        case is NSNull:
            self = .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                self = .bool(n.boolValue)
            } else if CFNumberIsFloatType(n) {
                let d = n.doubleValue
                self = .double(d)
            } else {
                self = .int(n.int64Value)
            }
        case let s as String:
            self = .string(s)
        case let a as [Any]:
            self = .array(try a.map { try JSONValue(foundation: $0) })
        case let d as [String: Any]:
            var out: [String: JSONValue] = [:]
            for (k, v) in d { out[k] = try JSONValue(foundation: v) }
            self = .object(out)
        default:
            throw PDError.invalidJSON("unsupported value \(type(of: obj))")
        }
    }

    // MARK: Serialization

    /// Compact JSON with object keys sorted. Stable: equal values serialize identically.
    public var canonicalString: String {
        var out = ""
        Self.write(self, into: &out, indent: nil, level: 0)
        return out
    }

    /// Pretty JSON (2-space indent, sorted keys) for display and the app's own files.
    public var prettyString: String {
        var out = ""
        Self.write(self, into: &out, indent: "  ", level: 0)
        return out
    }

    public var canonicalData: Data { Data(canonicalString.utf8) }

    public var sha256: String { Hashing.sha256Hex(canonicalData) }

    private static func write(_ v: JSONValue, into out: inout String, indent: String?, level: Int) {
        switch v {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d):
            if d.isFinite, d == d.rounded(), abs(d) < 1e15 { out += String(Int64(d)) + ".0" } else { out += String(d) }
        case .string(let s): writeString(s, into: &out)
        case .array(let a):
            if a.isEmpty { out += "[]"; return }
            out += "["
            for (i, e) in a.enumerated() {
                if i > 0 { out += "," }
                if let indent { out += "\n" + String(repeating: indent, count: level + 1) }
                write(e, into: &out, indent: indent, level: level + 1)
            }
            if let indent { out += "\n" + String(repeating: indent, count: level) }
            out += "]"
        case .object(let o):
            if o.isEmpty { out += "{}"; return }
            out += "{"
            for (i, k) in o.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                if let indent { out += "\n" + String(repeating: indent, count: level + 1) }
                writeString(k, into: &out)
                out += indent == nil ? ":" : ": "
                write(o[k]!, into: &out, indent: indent, level: level + 1)
            }
            if let indent { out += "\n" + String(repeating: indent, count: level) }
            out += "}"
        }
    }

    private static func writeString(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}

// MARK: Codable (for the app's own files)

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int64.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        if let o = try? c.decode([String: JSONValue].self) { self = .object(o); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "not JSON")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b }))
    }
    public init(nilLiteral: ()) { self = .null }
}

// MARK: JSON Pointer (RFC 6901)

public enum JSONPointer {
    public static func tokens(_ pointer: String) throws -> [String] {
        if pointer.isEmpty { return [] }
        guard pointer.hasPrefix("/") else { throw PDError.invalidPointer(pointer) }
        return pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
    }

    public static func escape(_ token: String) -> String {
        token.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    public static func get(_ value: JSONValue, _ pointer: String) throws -> JSONValue? {
        var cur: JSONValue? = value
        for t in try tokens(pointer) {
            guard let c = cur else { return nil }
            switch c {
            case .object(let o): cur = o[t]
            case .array(let a):
                guard let i = Int(t), i >= 0, i < a.count else { return nil }
                cur = a[i]
            default: return nil
            }
        }
        return cur
    }

    /// Sets (creating intermediate objects) or removes (`newValue == nil`) the value at `pointer`.
    public static func set(_ value: JSONValue, _ pointer: String, to newValue: JSONValue?) throws -> JSONValue {
        let toks = try tokens(pointer)
        guard !toks.isEmpty else {
            guard let newValue else { throw PDError.invalidPointer(pointer) }
            return newValue
        }
        return try setRec(value, toks[...], newValue, pointer)
    }

    private static func setRec(_ value: JSONValue, _ toks: ArraySlice<String>, _ newValue: JSONValue?, _ ptr: String) throws -> JSONValue {
        let t = toks.first!
        let rest = toks.dropFirst()
        switch value {
        case .object(var o):
            if rest.isEmpty {
                o[t] = newValue
            } else {
                let child = o[t] ?? .object([:])
                o[t] = try setRec(child, rest, newValue, ptr)
            }
            return .object(o)
        case .array(var a):
            if t == "-", rest.isEmpty, let newValue { a.append(newValue); return .array(a) }
            guard let i = Int(t), i >= 0, i < a.count else { throw PDError.invalidPointer(ptr) }
            if rest.isEmpty {
                if let newValue { a[i] = newValue } else { a.remove(at: i) }
            } else {
                a[i] = try setRec(a[i], rest, newValue, ptr)
            }
            return .array(a)
        default:
            throw PDError.invalidPointer(ptr)
        }
    }
}

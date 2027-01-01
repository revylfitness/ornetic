import Foundation

// TOML 1.0 parser that remembers where everything is, plus the Codex `mcp_servers` layer built on it.
//
// The app edits Codex's config.toml one MCP server at a time and must leave every other byte alone,
// so instead of re-serialising a parsed tree this file works out byte ranges ("sections" and
// "server spans") and edits are single contiguous byte replacements. File I/O lives elsewhere.

// MARK: - Values and errors

public indirect enum TOMLValue: Hashable, Sendable {
    case string(String), integer(Int64), float(Double), bool(Bool)
    /// A date, time or date-time. The shape is validated but the original text is kept, because
    /// nothing in the app needs the parsed instant and writing it back must not change it.
    case datetime(String)
    case array([TOMLValue])
    /// Inline tables and `[table]` sections alike.
    case table([String: TOMLValue])
}

extension TOMLValue {
    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var tableValue: [String: TOMLValue]? { if case .table(let t) = self { return t }; return nil }
    public var arrayValue: [TOMLValue]? { if case .array(let a) = self { return a }; return nil }
    public var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
}

/// Deterministic, NaN-safe canonical encoding of a `TOMLValue`, independent of comments, key order,
/// or inline-table vs section formatting. Shared by `GrokBackend.entryHashes()` and `GPConfig.digest(key:)`.
public enum TOMLCanonical {
    public static func encode(_ value: TOMLValue) -> String {
        switch value {
        case .string(let s): return "s\(s.utf8.count):\(s);"
        case .integer(let i): return "i\(i);"
        case .float(let d): return d.isNaN ? "fNaN;" : "f\(d.bitPattern);"
        case .bool(let b): return b ? "b1;" : "b0;"
        case .datetime(let s): return "d\(s.utf8.count):\(s);"
        case .array(let xs): return "a[\(xs.map(encode).joined())]"
        case .table(let t):
            return "t{\(t.keys.sorted().map { "k\($0.utf8.count):\($0)=\(encode(t[$0]!))" }.joined())}"
        }
    }
}

/// A parse failure. `message` is a fixed description and never quotes the file: keys and values in
/// config.toml can be secrets, and these messages end up in the UI and in logs.
public struct TOMLError: Error, LocalizedError, Equatable, Sendable {
    public var line: Int
    public var message: String
    public init(line: Int, message: String) { self.line = line; self.message = message }
    public var errorDescription: String? { "Line \(line): \(message)" }
}

// MARK: - Sections and documents

/// One `[header]` / `[[header]]` and its body, or the root preamble before the first header.
///
/// Leading lines rule: the run of blank and comment-only lines directly above a header belongs to
/// that header's section (comments usually describe what follows). A section's `range` runs from
/// the first of its leading lines to where the next section's leading lines begin. Blank and
/// comment-only lines after the last key/header line of the file belong to no section. The root
/// preamble has no leading lines and starts at offset 0 (or 3, after a UTF-8 BOM).
public struct TOMLSection: Sendable, Equatable {
    public var path: [String]
    public var isArrayElement: Bool
    public var range: Range<Int>
    /// The header line including its line ending. Empty (at the start of `range`) for the root.
    public var headerRange: Range<Int>
    public var bodyRange: Range<Int>
    /// Key paths assigned directly in this section's body (not keys inside inline tables).
    public var bodyKeys: [[String]]
    /// 1-based. 0 for the root preamble, which has no header.
    public var headerLine: Int
    /// 1-based line of each entry in `bodyKeys`.
    var bodyKeyLines: [Int]
}

public struct TOMLDocument: Sendable {
    public let data: Data
    public let root: [String: TOMLValue]
    public let sections: [TOMLSection]
    public let usesCRLF: Bool
    public let hasFinalNewline: Bool
    /// 3 when the file starts with a UTF-8 BOM, else 0.
    let contentStart: Int

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        var parser = TOMLParser(bytes)
        try parser.parse()
        self.data = Data(bytes)  // zero-based indices, so offsets index `data` directly
        root = parser.root.dictionary()
        sections = parser.makeSections()
        usesCRLF = parser.lfCount > 0 && parser.crlfCount == parser.lfCount
        hasFinalNewline = bytes.count > parser.start && bytes.last == Byte.lf
        contentStart = parser.start
    }
}

// MARK: - Parser

private enum Byte {
    static let lf = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r"), tab = UInt8(ascii: "\t"), space = UInt8(ascii: " ")
    static let hash = UInt8(ascii: "#"), equals = UInt8(ascii: "="), dot = UInt8(ascii: "."), comma = UInt8(ascii: ",")
    static let quote = UInt8(ascii: "\""), apostrophe = UInt8(ascii: "'"), backslash = UInt8(ascii: "\\")
    static let openBracket = UInt8(ascii: "["), closeBracket = UInt8(ascii: "]")
    static let openBrace = UInt8(ascii: "{"), closeBrace = UInt8(ascii: "}")
    static let colon = UInt8(ascii: ":"), minus = UInt8(ascii: "-"), plus = UInt8(ascii: "+"), underscore = UInt8(ascii: "_")

    static func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
    static func isHex(_ c: UInt8) -> Bool { isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66) }
    static func isBareKey(_ c: UInt8) -> Bool {
        isDigit(c) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == underscore || c == minus
    }
    /// Characters that can appear in an unquoted value: numbers, booleans, inf/nan, dates and times.
    static func isToken(_ c: UInt8) -> Bool { isBareKey(c) || c == plus || c == dot || c == colon }
}

/// A table under construction. Tracks how each table came to exist, which is what TOML's
/// "don't define a table twice" rules depend on.
private final class TableBuilder {
    enum Child {
        case table(TableBuilder)
        case tables([TableBuilder])  // array of tables, from [[header]]
        case value(TOMLValue)        // anything else, including inline tables and static arrays
    }
    var children: [String: Child] = [:]
    /// Defined by its own `[header]` (or is a `[[header]]` element).
    var explicit: Bool
    /// Created or extended by dotted keys in this group (a section index, or a negative id per
    /// inline table). Only the same group may add to it later, and no header may define it.
    var dottedGroup: Int?

    init(explicit: Bool = false, dottedGroup: Int? = nil) {
        self.explicit = explicit
        self.dottedGroup = dottedGroup
    }

    func dictionary() -> [String: TOMLValue] {
        children.mapValues { child in
            switch child {
            case .table(let t): .table(t.dictionary())
            case .tables(let ts): .array(ts.map { .table($0.dictionary()) })
            case .value(let v): v
            }
        }
    }
}

private struct RawSection {
    var path: [String]
    var isArrayElement: Bool
    var leadingStart: Int
    var headerStart: Int
    var headerEnd: Int
    var lastContentEnd: Int
    var headerLine: Int
    var bodyKeys: [[String]] = []
    var bodyKeyLines: [Int] = []
}

private struct TOMLParser {
    /// Deeper nesting than this (arrays, inline tables, key parts) is rejected so recursion stays shallow.
    static let maxNesting = 100

    let b: [UInt8]
    let n: Int
    let start: Int
    var i: Int
    var lineStarts: [Int] = [0]
    var lfCount = 0
    var crlfCount = 0
    let root: TableBuilder
    var current: TableBuilder
    var currentGroup = 0
    var nextInlineGroup = -1
    var raw: [RawSection] = []

    init(_ bytes: [UInt8]) {
        b = bytes
        n = bytes.count
        start = (bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) ? 3 : 0
        i = start
        let r = TableBuilder(explicit: true)
        root = r
        current = r
    }

    // MARK: Helpers

    func line(of offset: Int) -> Int {
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo + 1
    }

    func error(_ message: String, at offset: Int) -> TOMLError {
        TOMLError(line: line(of: offset), message: message)
    }

    mutating func skipSpaces() {
        while i < n, b[i] == Byte.space || b[i] == Byte.tab { i += 1 }
    }

    /// Whitespace, newlines and comments (inside arrays).
    mutating func skipBlankSpace() {
        while i < n {
            switch b[i] {
            case Byte.space, Byte.tab, Byte.lf, Byte.cr: i += 1  // a CR here is always part of CRLF (checked in scan)
            case Byte.hash: skipComment()
            default: return
            }
        }
    }

    mutating func skipComment() {
        while i < n, b[i] != Byte.lf, b[i] != Byte.cr { i += 1 }
    }

    func atNewline(_ k: Int) -> Bool { k < n && (b[k] == Byte.lf || b[k] == Byte.cr) }

    /// After a header or key/value: optional spaces and comment, then a line ending or end of file.
    mutating func finishLine() throws {
        skipSpaces()
        if i < n, b[i] == Byte.hash { skipComment() }
        if i >= n { return }
        if b[i] == Byte.lf { i += 1; return }
        if b[i] == Byte.cr, i + 1 < n, b[i + 1] == Byte.lf { i += 2; return }
        throw error("expected the end of the line", at: i)
    }

    // MARK: Whole file

    /// Pre-pass over the raw bytes: line starts, line-ending style, and the checks that apply
    /// everywhere in a TOML file (strict UTF-8, no bare CR, no control characters but tab).
    mutating func scan() throws {
        var k = start
        while k < n {
            let c = b[k]
            if c < 0x80 {
                if c == Byte.lf {
                    lfCount += 1
                    lineStarts.append(k + 1)
                } else if c == Byte.cr {
                    guard k + 1 < n, b[k + 1] == Byte.lf else {
                        throw TOMLError(line: lineStarts.count, message: "carriage return without a line feed")
                    }
                    crlfCount += 1
                } else if (c < 0x20 && c != Byte.tab) || c == 0x7F {
                    throw TOMLError(line: lineStarts.count, message: "control character")
                }
                k += 1
                continue
            }
            let length: Int
            var scalar: UInt32
            switch c {
            case 0xC2...0xDF: length = 2; scalar = UInt32(c & 0x1F)
            case 0xE0...0xEF: length = 3; scalar = UInt32(c & 0x0F)
            case 0xF0...0xF4: length = 4; scalar = UInt32(c & 0x07)
            default: throw TOMLError(line: lineStarts.count, message: "invalid UTF-8")
            }
            guard k + length <= n else { throw TOMLError(line: lineStarts.count, message: "invalid UTF-8") }
            for j in 1..<length {
                let d = b[k + j]
                guard d & 0xC0 == 0x80 else { throw TOMLError(line: lineStarts.count, message: "invalid UTF-8") }
                scalar = scalar << 6 | UInt32(d & 0x3F)
            }
            let overlong = (length == 3 && scalar < 0x800) || (length == 4 && scalar < 0x10000)
            if overlong || (0xD800...0xDFFF).contains(scalar) || scalar > 0x10FFFF {
                throw TOMLError(line: lineStarts.count, message: "invalid UTF-8")
            }
            k += length
        }
    }

    mutating func parse() throws {
        try scan()
        raw = [RawSection(path: [], isArrayElement: false, leadingStart: start, headerStart: start,
                          headerEnd: start, lastContentEnd: start, headerLine: 0)]
        // First blank/comment-only line since the last header or key line: where the leading
        // lines of a following header start.
        var runStart: Int?
        while i < n {
            let lineStart = i
            skipSpaces()
            if i >= n || b[i] == Byte.lf || b[i] == Byte.cr || b[i] == Byte.hash {
                if runStart == nil { runStart = lineStart }
                try finishLine()
                continue
            }
            if b[i] == Byte.openBracket {
                try parseHeader(lineStart: lineStart, leadingStart: runStart ?? lineStart)
            } else {
                try parseKeyValueLine()
            }
            runStart = nil
        }
    }

    func makeSections() -> [TOMLSection] {
        raw.indices.map { k in
            let r = raw[k]
            let lower = k == 0 ? start : r.leadingStart
            let upper = k + 1 < raw.count ? raw[k + 1].leadingStart : r.lastContentEnd
            let header = k == 0 ? start..<start : r.headerStart..<r.headerEnd
            return TOMLSection(path: r.path, isArrayElement: r.isArrayElement, range: lower..<upper,
                               headerRange: header, bodyRange: header.upperBound..<upper,
                               bodyKeys: r.bodyKeys, headerLine: r.headerLine, bodyKeyLines: r.bodyKeyLines)
        }
    }

    // MARK: Headers and key/value lines

    mutating func parseHeader(lineStart: Int, leadingStart: Int) throws {
        let headerLine = line(of: i)
        i += 1
        let isArray = i < n && b[i] == Byte.openBracket  // `[[` must be adjacent
        if isArray { i += 1 }
        skipSpaces()
        let path = try parseKey()
        guard i < n, b[i] == Byte.closeBracket else { throw error("expected ] at the end of a table header", at: i) }
        i += 1
        if isArray {
            guard i < n, b[i] == Byte.closeBracket else { throw error("expected ]] at the end of a table header", at: i) }
            i += 1
        }
        try finishLine()
        try openTable(path, isArray: isArray, at: lineStart)
        currentGroup = raw.count
        raw.append(RawSection(path: path, isArrayElement: isArray, leadingStart: leadingStart, headerStart: lineStart,
                              headerEnd: i, lastContentEnd: i, headerLine: headerLine))
    }

    mutating func parseKeyValueLine() throws {
        let keyStart = i
        let keyLine = line(of: i)
        let key = try parseKey()
        guard i < n, b[i] == Byte.equals else { throw error("expected = after a key", at: i) }
        i += 1
        skipSpaces()
        let value = try parseValue(depth: 1)
        try finishLine()
        try assign(key, value, in: current, group: currentGroup, at: keyStart)
        raw[raw.count - 1].bodyKeys.append(key)
        raw[raw.count - 1].bodyKeyLines.append(keyLine)
        raw[raw.count - 1].lastContentEnd = i
    }

    /// A possibly dotted key. Leaves `i` after trailing spaces.
    mutating func parseKey() throws -> [String] {
        var parts: [String] = []
        while true {
            skipSpaces()
            parts.append(try parseSimpleKey())
            if parts.count > Self.maxNesting { throw error("key has too many parts", at: i) }
            skipSpaces()
            guard i < n, b[i] == Byte.dot else { return parts }
            i += 1
        }
    }

    mutating func parseSimpleKey() throws -> String {
        guard i < n else { throw error("expected a key", at: i) }
        if b[i] == Byte.quote { return try parseBasicString() }
        if b[i] == Byte.apostrophe { return try parseLiteralString() }
        let s = i
        while i < n, Byte.isBareKey(b[i]) { i += 1 }
        guard i > s else { throw error("expected a key", at: i) }
        return String(decoding: b[s..<i], as: UTF8.self)
    }

    // MARK: Table rules

    /// `[path]` or `[[path]]`: find or create the table and make it current.
    mutating func openTable(_ path: [String], isArray: Bool, at offset: Int) throws {
        var t = root
        for (index, part) in path.enumerated() {
            let isLast = index == path.count - 1
            switch t.children[part] {
            case nil:
                let new = TableBuilder(explicit: isLast)
                t.children[part] = isLast && isArray ? .tables([new]) : .table(new)
                t = new
            case .table(let existing):
                if isLast {
                    if isArray || existing.explicit { throw error("table defined more than once", at: offset) }
                    // `[a]` after `a.b = 1` (or `x.a.b = 1` inside [x]) already defined `a`.
                    if existing.dottedGroup != nil { throw error("table already defined by dotted keys", at: offset) }
                    existing.explicit = true
                }
                t = existing
            case .tables(let elements):
                if isLast {
                    guard isArray else { throw error("table defined more than once", at: offset) }
                    let new = TableBuilder(explicit: true)
                    t.children[part] = .tables(elements + [new])
                    t = new
                } else {
                    t = elements[elements.count - 1]  // [a.b] after [[a]] goes into the latest element
                }
            case .value(let v):
                switch v {
                case .table: throw error("cannot extend an inline table", at: offset)
                case .array: throw error("cannot extend a static array", at: offset)
                default: throw error("key already has a value", at: offset)
                }
            }
        }
        current = t
    }

    /// `a.b.c = value` inside table `t`. Intermediate tables created here belong to `group`.
    mutating func assign(_ key: [String], _ value: TOMLValue, in table: TableBuilder, group: Int, at offset: Int) throws {
        var t = table
        for part in key.dropLast() {
            switch t.children[part] {
            case nil:
                let new = TableBuilder(dottedGroup: group)
                t.children[part] = .table(new)
                t = new
            case .table(let existing):
                // A table from a header, or from dotted keys in another section, is closed to dotted keys.
                // Tables that only exist implicitly (as the middle of some header path) may be extended.
                if existing.explicit || (existing.dottedGroup != nil && existing.dottedGroup != group) {
                    throw error("dotted key extends a table defined elsewhere", at: offset)
                }
                existing.dottedGroup = group
                t = existing
            case .tables:
                throw error("dotted key extends a table defined elsewhere", at: offset)
            case .value(let v):
                if case .table = v { throw error("cannot extend an inline table", at: offset) }
                throw error("key already has a value", at: offset)
            }
        }
        let last = key[key.count - 1]
        guard t.children[last] == nil else { throw error("duplicate key", at: offset) }
        t.children[last] = .value(value)
    }

    // MARK: Values

    mutating func parseValue(depth: Int) throws -> TOMLValue {
        guard depth <= Self.maxNesting else { throw error("values are nested too deeply", at: i) }
        guard i < n else { throw error("expected a value", at: i) }
        switch b[i] {
        case Byte.quote:
            if i + 2 < n, b[i + 1] == Byte.quote, b[i + 2] == Byte.quote { return .string(try parseMultilineString(Byte.quote)) }
            return .string(try parseBasicString())
        case Byte.apostrophe:
            if i + 2 < n, b[i + 1] == Byte.apostrophe, b[i + 2] == Byte.apostrophe {
                return .string(try parseMultilineString(Byte.apostrophe))
            }
            return .string(try parseLiteralString())
        case Byte.openBracket:
            return try parseArray(depth: depth)
        case Byte.openBrace:
            return try parseInlineTable(depth: depth)
        default:
            return try parseScalar()
        }
    }

    mutating func parseArray(depth: Int) throws -> TOMLValue {
        let open = i
        i += 1
        var items: [TOMLValue] = []
        while true {
            skipBlankSpace()
            guard i < n else { throw error("unterminated array", at: open) }
            if b[i] == Byte.closeBracket { i += 1; return .array(items) }
            items.append(try parseValue(depth: depth + 1))
            skipBlankSpace()
            guard i < n else { throw error("unterminated array", at: open) }
            if b[i] == Byte.comma { i += 1; continue }  // a trailing comma is fine
            if b[i] == Byte.closeBracket { i += 1; return .array(items) }
            throw error("expected , or ] in an array", at: i)
        }
    }

    mutating func parseInlineTable(depth: Int) throws -> TOMLValue {
        let open = i
        i += 1
        let table = TableBuilder(explicit: true)
        let group = nextInlineGroup
        nextInlineGroup -= 1
        skipSpaces()
        if i < n, b[i] == Byte.closeBrace { i += 1; return .table([:]) }
        while true {
            skipSpaces()
            guard i < n else { throw error("unterminated inline table", at: open) }
            if atNewline(i) { throw error("inline table must be on one line", at: i) }
            if b[i] == Byte.closeBrace { throw error("trailing comma in an inline table", at: i) }
            let keyStart = i
            let key = try parseKey()
            guard i < n, b[i] == Byte.equals else { throw error("expected = after a key", at: i) }
            i += 1
            skipSpaces()
            let value = try parseValue(depth: depth + 1)
            try assign(key, value, in: table, group: group, at: keyStart)
            skipSpaces()
            guard i < n else { throw error("unterminated inline table", at: open) }
            if b[i] == Byte.comma { i += 1; continue }
            if b[i] == Byte.closeBrace { i += 1; return .table(table.dictionary()) }
            if atNewline(i) { throw error("inline table must be on one line", at: i) }
            throw error("expected , or } in an inline table", at: i)
        }
    }

    /// Booleans, numbers, dates and times: an unquoted run of token characters.
    mutating func parseScalar() throws -> TOMLValue {
        let s = i
        while i < n, Byte.isToken(b[i]) { i += 1 }
        // "1979-05-27 07:32:00": a date followed by a space and a time is one value.
        if i - s == 10, Self.looksLikeDate(b, s), i + 3 < n, b[i] == Byte.space,
           Byte.isDigit(b[i + 1]), Byte.isDigit(b[i + 2]), b[i + 3] == Byte.colon {
            i += 1
            while i < n, Byte.isToken(b[i]) { i += 1 }
        }
        let token = Array(b[s..<i])
        guard !token.isEmpty else { throw error("expected a value", at: s) }
        if token == Array("true".utf8) { return .bool(true) }
        if token == Array("false".utf8) { return .bool(false) }
        if Self.looksLikeDate(token, 0) || (token.count >= 3 && Byte.isDigit(token[0]) && Byte.isDigit(token[1]) && token[2] == Byte.colon) {
            guard Self.isValidDateTime(token) else { throw error("invalid date or time", at: s) }
            return .datetime(String(decoding: token, as: UTF8.self))
        }
        switch Self.parseInteger(token) {
        case .value(let v): return .integer(v)
        case .tooLarge: throw error("integer is too large", at: s)
        case .notInteger: break
        }
        if let d = Self.parseFloat(token) { return .float(d) }
        throw error("invalid value", at: s)
    }

    // MARK: Strings

    /// `"…"`, with `i` on the opening quote. Also used for quoted keys.
    mutating func parseBasicString() throws -> String {
        let open = i
        i += 1
        var out: [UInt8] = []
        while true {
            guard i < n, !atNewline(i) else { throw error("unterminated string", at: open) }
            let c = b[i]
            if c == Byte.quote { i += 1; return String(decoding: out, as: UTF8.self) }
            if c == Byte.backslash { try parseEscape(into: &out); continue }
            out.append(c)
            i += 1
        }
    }

    /// `'…'`: no escapes.
    mutating func parseLiteralString() throws -> String {
        let open = i
        i += 1
        let s = i
        while true {
            guard i < n, !atNewline(i) else { throw error("unterminated string", at: open) }
            if b[i] == Byte.apostrophe {
                defer { i += 1 }
                return String(decoding: b[s..<i], as: UTF8.self)
            }
            i += 1
        }
    }

    /// `"""…"""` or `'''…'''`, with `i` on the first delimiter quote.
    mutating func parseMultilineString(_ delimiter: UInt8) throws -> String {
        let open = i
        let basic = delimiter == Byte.quote
        i += 3
        // A newline right after the opening delimiter is trimmed.
        if i < n, b[i] == Byte.lf { i += 1 } else if i + 1 < n, b[i] == Byte.cr, b[i + 1] == Byte.lf { i += 2 }
        var out: [UInt8] = []
        while true {
            guard i < n else { throw error("unterminated string", at: open) }
            let c = b[i]
            if c == delimiter {
                // One or two quotes are content. Three to five close the string, and any quotes
                // beyond the closing three are content ("""a""""" is `a""`).
                var run = 0
                while i + run < n, b[i + run] == delimiter { run += 1 }
                if run < 3 { out.append(contentsOf: repeatElement(delimiter, count: run)); i += run; continue }
                guard run <= 5 else { throw error("too many quotation marks at the end of a string", at: i) }
                out.append(contentsOf: repeatElement(delimiter, count: run - 3))
                i += run
                return String(decoding: out, as: UTF8.self)
            }
            if basic, c == Byte.backslash {
                // Line-ending backslash: skip it, the newline, and all whitespace/newlines after it.
                var j = i + 1
                while j < n, b[j] == Byte.space || b[j] == Byte.tab { j += 1 }
                if atNewline(j) {
                    i = j
                    while i < n, [Byte.space, Byte.tab, Byte.lf, Byte.cr].contains(b[i]) { i += 1 }
                    continue
                }
                try parseEscape(into: &out)
                continue
            }
            if c == Byte.cr { out.append(Byte.lf); i += 2; continue }  // CRLF in the file reads as "\n"
            out.append(c)
            i += 1
        }
    }

    /// A backslash escape in a basic string, with `i` on the backslash.
    mutating func parseEscape(into out: inout [UInt8]) throws {
        let s = i
        i += 1
        guard i < n else { throw error("invalid escape in a string", at: s) }
        let c = b[i]
        i += 1
        switch c {
        case UInt8(ascii: "b"): out.append(0x08)
        case UInt8(ascii: "t"): out.append(Byte.tab)
        case UInt8(ascii: "n"): out.append(Byte.lf)
        case UInt8(ascii: "f"): out.append(0x0C)
        case UInt8(ascii: "r"): out.append(Byte.cr)
        case Byte.quote: out.append(Byte.quote)
        case Byte.backslash: out.append(Byte.backslash)
        case UInt8(ascii: "u"), UInt8(ascii: "U"):
            let count = c == UInt8(ascii: "u") ? 4 : 8
            guard i + count <= n, b[i..<(i + count)].allSatisfy(Byte.isHex),
                  let v = UInt32(String(decoding: b[i..<(i + count)], as: UTF8.self), radix: 16),
                  let scalar = Unicode.Scalar(v)  // nil for surrogates and values past U+10FFFF
            else { throw error("invalid unicode escape", at: s) }
            out.append(contentsOf: Array(String(Character(scalar)).utf8))
            i += count
        default:
            throw error("invalid escape in a string", at: s)
        }
    }

    // MARK: Numbers, dates and times

    enum IntegerResult { case value(Int64), tooLarge, notInteger }

    /// Digits of `radix` with single underscores only between digits. nil if the shape is wrong.
    static func digits(_ t: ArraySlice<UInt8>, radix: Int) -> [Int]? {
        var out: [Int] = []
        var previousWasDigit = false
        for c in t {
            if c == Byte.underscore {
                guard previousWasDigit else { return nil }
                previousWasDigit = false
                continue
            }
            let d: Int
            switch c {
            case 0x30...0x39: d = Int(c - 0x30)
            case 0x41...0x46: d = Int(c - 0x41 + 10)
            case 0x61...0x66: d = Int(c - 0x61 + 10)
            default: return nil
            }
            guard d < radix else { return nil }
            out.append(d)
            previousWasDigit = true
        }
        return previousWasDigit ? out : nil  // non-empty, no trailing underscore
    }

    static func parseInteger(_ t: [UInt8]) -> IntegerResult {
        var radix = 10
        var body = t[...]
        var negative = false
        if t.count > 2, t[0] == UInt8(ascii: "0") {
            switch t[1] {
            case UInt8(ascii: "x"): radix = 16
            case UInt8(ascii: "o"): radix = 8
            case UInt8(ascii: "b"): radix = 2
            default: break
            }
            if radix != 10 { body = t[2...] }
        }
        if radix == 10, let first = body.first, first == Byte.plus || first == Byte.minus {
            negative = first == Byte.minus
            body = body.dropFirst()
        }
        guard let ds = digits(body, radix: radix) else { return .notInteger }
        if radix == 10, ds.count > 1, ds[0] == 0 { return .notInteger }  // no leading zeros
        // Accumulate on the negative side so Int64.min fits.
        var value: Int64 = 0
        for d in ds {
            let (m, o1) = value.multipliedReportingOverflow(by: Int64(radix))
            let (s, o2) = m.subtractingReportingOverflow(Int64(d))
            if o1 || o2 { return .tooLarge }
            value = s
        }
        if negative { return .value(value) }
        if value == Int64.min { return .tooLarge }
        return .value(-value)
    }

    static func parseFloat(_ t: [UInt8]) -> Double? {
        var body = t[...]
        var sign = ""
        if let first = body.first, first == Byte.plus || first == Byte.minus {
            sign = first == Byte.minus ? "-" : ""
            body = body.dropFirst()
        }
        if body.elementsEqual("inf".utf8) { return sign == "-" ? -.infinity : .infinity }
        if body.elementsEqual("nan".utf8) { return .nan }
        // integer part, then a fraction and/or an exponent
        let exponentAt = body.firstIndex { $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E") }
        let mantissa = body[..<(exponentAt ?? body.endIndex)]
        let dotAt = mantissa.firstIndex(of: Byte.dot)
        let integerPart = mantissa[..<(dotAt ?? mantissa.endIndex)]
        guard let intDigits = digits(integerPart, radix: 10), !(intDigits.count > 1 && intDigits[0] == 0) else { return nil }
        if let dotAt {
            guard digits(mantissa[(dotAt + 1)...], radix: 10) != nil else { return nil }
        }
        if let exponentAt {
            var exponent = body[(exponentAt + 1)...]
            if let first = exponent.first, first == Byte.plus || first == Byte.minus { exponent = exponent.dropFirst() }
            guard digits(exponent, radix: 10) != nil else { return nil }  // leading zeros are allowed here
        }
        guard dotAt != nil || exponentAt != nil else { return nil }
        let text = sign + String(decoding: body.filter { $0 != Byte.underscore }, as: UTF8.self)
        return Double(text)
    }

    static func looksLikeDate(_ t: [UInt8], _ s: Int) -> Bool {
        t.count >= s + 5 && t[s..<(s + 4)].allSatisfy(Byte.isDigit) && t[s + 4] == Byte.minus
    }

    /// Local date, local time, local date-time or offset date-time (RFC 3339 with TOML's extras:
    /// a space or lowercase t as separator, lowercase z).
    static func isValidDateTime(_ t: [UInt8]) -> Bool {
        var p = 0
        func number(_ count: Int) -> Int? {
            guard p + count <= t.count, t[p..<(p + count)].allSatisfy(Byte.isDigit) else { return nil }
            defer { p += count }
            return t[p..<(p + count)].reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }
        func take(_ c: UInt8) -> Bool {
            guard p < t.count, t[p] == c else { return false }
            p += 1
            return true
        }
        func time() -> Bool {
            guard let h = number(2), take(Byte.colon), let m = number(2), take(Byte.colon), let s = number(2),
                  h <= 23, m <= 59, s <= 60 else { return false }
            if take(Byte.dot) {
                let fractionStart = p
                while p < t.count, Byte.isDigit(t[p]) { p += 1 }
                if p == fractionStart { return false }
            }
            return true
        }
        if t.count >= 3, t[2] == Byte.colon {
            return time() && p == t.count  // local time
        }
        guard let y = number(4), take(Byte.minus), let mo = number(2), take(Byte.minus), let d = number(2),
              (1...12).contains(mo) else { return false }
        let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][mo - 1]
        guard (1...days).contains(d) else { return false }
        if p == t.count { return true }  // local date
        guard take(UInt8(ascii: "T")) || take(UInt8(ascii: "t")) || take(Byte.space), time() else { return false }
        if p == t.count { return true }  // local date-time
        if take(UInt8(ascii: "Z")) || take(UInt8(ascii: "z")) { return p == t.count }
        guard take(Byte.plus) || take(Byte.minus), let oh = number(2), take(Byte.colon), let om = number(2),
              oh <= 23, om <= 59 else { return false }
        return p == t.count
    }
}

// MARK: - Codex servers

/// Where one standard `[mcp_servers.<name>]` server lives in the file.
public struct CodexServerSpan: Sendable, Equatable {
    public var name: String
    /// Leading lines + header + body + all of the server's sub-table sections.
    public var range: Range<Int>
    public var headerRange: Range<Int>
    public var bodyRange: Range<Int>
    public var value: [String: TOMLValue]
    /// Path of the section just above this span, used to put the server back in the same place:
    /// `["mcp_servers", "prev"]` for a standard server (never a sub-table path), otherwise that
    /// section's exact path, and `[]` for the root preamble.
    public var anchor: [String]?
}

public enum CodexServerEntry: Sendable, Equatable {
    case standard(CodexServerSpan)
    /// Defined in a form we won't edit. `line` is the first line that mentions the server.
    case unsafe(name: String, line: Int)
}

public struct CodexServers: Sendable {
    public var entries: [String: CodexServerEntry] = [:]
    /// File order (by the first line that mentions each server; ties by name).
    public var orderedNames: [String] = []
    /// The bare `[mcp_servers]` section, if present.
    public var tableSection: TOMLSection?
    /// Everything directly in `mcp_servers` that is not a standard server table: unsafe servers and
    /// stray values. A caller compares these before and after an edit.
    public var tableKeys: [String: TOMLValue] = [:]

    public init(_ doc: TOMLDocument) {
        let sections = doc.sections
        tableSection = sections.first { $0.path == ["mcp_servers"] && !$0.isArrayElement }
        guard case .table(let mcp)? = doc.root["mcp_servers"] else { return }

        // `mcp_servers = { … }` or `mcp_servers.x.y = …` in the root: the servers' bytes can't be
        // separated from each other, so none of them is editable.
        let wholeTableUnsafe = sections[0].bodyKeys.contains { $0.first == "mcp_servers" }

        var headerIndex: [String: Int] = [:]
        var arrayHeader: Set<String> = []
        var subIndices: [String: [Int]] = [:]
        var setFromOutside: Set<String> = []
        var firstLine: [String: Int] = [:]
        func saw(_ name: String, _ line: Int) { firstLine[name] = min(firstLine[name] ?? .max, line) }

        for (index, section) in sections.enumerated() {
            let path = section.path
            if path.count >= 2, path[0] == "mcp_servers" {
                saw(path[1], section.headerLine)
                if path.count > 2 {
                    subIndices[path[1], default: []].append(index)
                } else if section.isArrayElement {
                    arrayHeader.insert(path[1])
                } else {
                    headerIndex[path[1]] = index
                }
            }
            // Any key that reaches into a server from outside that server's own sections:
            // `name = {…}` or `name.x = 1` in [mcp_servers], `mcp_servers.name.x = 1` in the root.
            for (key, line) in zip(section.bodyKeys, section.bodyKeyLines) {
                let full = path + key
                guard full.first == "mcp_servers" else { continue }
                guard full.count >= 2 else {
                    for name in mcp.keys { saw(name, line) }  // `mcp_servers = {…}`
                    continue
                }
                saw(full[1], line)
                let ownSection = path.count >= 2 && path[0] == "mcp_servers" && path[1] == full[1]
                if !ownSection { setFromOutside.insert(full[1]) }
            }
        }

        // A server is editable when it is exactly: one [mcp_servers.<name>] header, followed directly
        // by all of its sub-table sections, and nothing else defines any part of it.
        var standard: Set<String> = []
        for (name, value) in mcp {
            guard !wholeTableUnsafe, !setFromOutside.contains(name), !arrayHeader.contains(name),
                  case .table = value, let h = headerIndex[name] else { continue }
            let subs = subIndices[name] ?? []
            guard subs == Array((h + 1)..<(h + 1 + subs.count)) else { continue }
            standard.insert(name)
        }

        for (name, value) in mcp {
            guard standard.contains(name), case .table(let table) = value, let h = headerIndex[name] else {
                entries[name] = .unsafe(name: name, line: firstLine[name] ?? tableSection?.headerLine ?? 1)
                tableKeys[name] = value
                continue
            }
            let header = sections[h]
            let last = sections[h + (subIndices[name]?.count ?? 0)]
            let range = header.range.lowerBound..<last.range.upperBound
            let previous = sections[h - 1].path  // h >= 1: the root preamble is always sections[0]
            let anchor = previous.count >= 2 && previous[0] == "mcp_servers" && standard.contains(previous[1])
                ? Array(previous.prefix(2)) : previous
            entries[name] = .standard(CodexServerSpan(
                name: name, range: range, headerRange: header.headerRange,
                bodyRange: header.headerRange.upperBound..<range.upperBound, value: table, anchor: anchor))
        }
        orderedNames = entries.keys.sorted { (firstLine[$0] ?? 0, $0) < (firstLine[$1] ?? 0, $1) }
    }

    public var standardSpans: [CodexServerSpan] {
        orderedNames.compactMap { if case .standard(let s)? = entries[$0] { return s }; return nil }
    }
}

// MARK: - Edits

/// One contiguous replacement: `data` is the whole new file, equal to the old file with
/// `replacedRange` replaced by `inserted`.
public struct TOMLEdit: Sendable, Equatable {
    public var data: Data
    public var replacedRange: Range<Int>
    public var inserted: Data
    /// `inserted` starts with a line ending that ends the old file's unterminated last line.
    public var addedFinalNewline: Bool
    public init(data: Data, replacedRange: Range<Int>, inserted: Data, addedFinalNewline: Bool) {
        self.data = data
        self.replacedRange = replacedRange
        self.inserted = inserted
        self.addedFinalNewline = addedFinalNewline
    }
}

public enum CodexServerEditor {
    /// A blank line, then "[mcp_servers.<name>]", then key lines; uses CRLF iff crlf. Name written
    /// bare iff it matches ^[A-Za-z0-9_-]+$, else as a basic quoted string. Ends with a line ending.
    public static func serverText(name: String, keys: [(String, TOMLValue)], crlf: Bool) -> String {
        let nl = crlf ? "\r\n" : "\n"
        return nl + "[mcp_servers.\(formatKey(name))]" + nl + bodyText(keys: keys, crlf: crlf)
    }

    /// "key = value" lines, each ending with a line ending.
    public static func bodyText(keys: [(String, TOMLValue)], crlf: Bool) -> String {
        let nl = crlf ? "\r\n" : "\n"
        return keys.map { "\(formatKey($0.0)) = \(formatValue($0.1))" + nl }.joined()
    }

    /// Single-line TOML for a value. Inline-table keys are sorted so output is deterministic.
    public static func formatValue(_ v: TOMLValue) -> String {
        switch v {
        case .string(let s): return quoted(s)
        case .integer(let i): return String(i)
        case .float(let d):
            if d.isNaN { return "nan" }
            if d.isInfinite { return d < 0 ? "-inf" : "inf" }
            let text = "\(d)"  // shortest form that reads back as the same Double
            return text.contains(".") || text.contains("e") ? text : text + ".0"
        case .bool(let b): return b ? "true" : "false"
        case .datetime(let text): return text
        case .array(let items): return "[" + items.map(formatValue).joined(separator: ", ") + "]"
        case .table(let t):
            if t.isEmpty { return "{}" }
            return "{ " + t.keys.sorted().map { "\(formatKey($0)) = \(formatValue(t[$0]!))" }.joined(separator: ", ") + " }"
        }
    }

    /// A key, bare when it can be, otherwise as a basic quoted string.
    public static func formatKey(_ key: String) -> String {
        let bare = !key.isEmpty && key.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2D
        }
        return bare ? key : quoted(key)
    }

    static func quoted(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += "\\u" + String(format: "%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// Insert `text` after the anchor:
    /// - `["mcp_servers", n]` → right after server n's span; if n has no span, after the section
    ///   with that exact path if there is one (an unsafe server's header);
    /// - `["mcp_servers"]` → after the bare [mcp_servers] section;
    /// - any other path (or `[]`, the root preamble) → after the last section with that path;
    /// - otherwise, or for a nil anchor: after the last server's span, else after the [mcp_servers]
    ///   section, else at the very end of the file (after any trailing blank/comment lines).
    /// Inserting at the end of a non-empty file without a final newline first adds a line ending
    /// (`addedFinalNewline`). Inserting before other content appends a line ending to `text` if it
    /// lacks one, so the next line is never glued onto it.
    public static func insert(_ doc: TOMLDocument, servers: CodexServers, text: Data, anchor: [String]?) -> TOMLEdit {
        let at = insertionOffset(doc, servers, anchor)
        var inserted = Data()
        var added = false
        if at == doc.data.count {
            if !text.isEmpty, doc.data.count > doc.contentStart, !doc.hasFinalNewline {
                inserted.append(lineEnding(doc))
                added = true
            }
            inserted.append(text)
        } else {
            inserted.append(text)
            if let last = text.last, last != Byte.lf { inserted.append(lineEnding(doc)) }
        }
        return apply(doc, at..<at, inserted, addedFinalNewline: added)
    }

    /// Delete the whole span: its leading lines, header, body and sub-tables.
    public static func remove(_ doc: TOMLDocument, span: CodexServerSpan) -> TOMLEdit {
        apply(doc, span.range, Data(), addedFinalNewline: false)
    }

    /// Keep leading lines and header bytes; replace bodyRange (keys and sub-tables) with `body`.
    public static func replaceBody(_ doc: TOMLDocument, span: CodexServerSpan, body: Data) -> TOMLEdit {
        var inserted = Data()
        var added = false
        // A header that is the file's unterminated last line needs a line ending before the body.
        if !body.isEmpty, doc.data[span.headerRange].last != Byte.lf {
            inserted.append(lineEnding(doc))
            added = true
        }
        inserted.append(body)
        if let last = body.last, last != Byte.lf, span.bodyRange.upperBound < doc.data.count {
            inserted.append(lineEnding(doc))
        }
        return apply(doc, span.bodyRange, inserted, addedFinalNewline: added)
    }

    static func insertionOffset(_ doc: TOMLDocument, _ servers: CodexServers, _ anchor: [String]?) -> Int {
        if let anchor {
            if anchor.count == 2, anchor[0] == "mcp_servers", case .standard(let span)? = servers.entries[anchor[1]] {
                return span.range.upperBound
            }
            if anchor == ["mcp_servers"], let table = servers.tableSection { return table.range.upperBound }
            // Several sections share a path only for arrays of tables; the last one is used.
            if let section = doc.sections.last(where: { $0.path == anchor }) { return section.range.upperBound }
        }
        if let lastSpan = servers.standardSpans.max(by: { $0.range.upperBound < $1.range.upperBound }) {
            return lastSpan.range.upperBound
        }
        if let table = servers.tableSection { return table.range.upperBound }
        return doc.data.count
    }

    static func lineEnding(_ doc: TOMLDocument) -> Data { Data((doc.usesCRLF ? "\r\n" : "\n").utf8) }

    static func apply(_ doc: TOMLDocument, _ range: Range<Int>, _ inserted: Data, addedFinalNewline: Bool) -> TOMLEdit {
        var bytes = doc.data
        bytes.replaceSubrange(range, with: inserted)
        return TOMLEdit(data: bytes, replacedRange: range, inserted: inserted, addedFinalNewline: addedFinalNewline)
    }
}

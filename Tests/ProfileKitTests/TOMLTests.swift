import Foundation
import Testing
@testable import ProfileKit

// MARK: - Helpers

private func parse(_ source: String) throws -> TOMLDocument {
    try TOMLDocument(data: Data(source.utf8))
}

private func text(_ doc: TOMLDocument, _ range: Range<Int>) -> String {
    String(decoding: doc.data[range], as: UTF8.self)
}

private func span(_ servers: CodexServers, _ name: String) -> CodexServerSpan? {
    if case .standard(let s)? = servers.entries[name] { return s }
    return nil
}

/// Checks an edit is exactly one contiguous replacement, that the result parses, and that every
/// standard server not named in `changing` still has the same bytes. Returns the new document.
@discardableResult
private func verify(_ old: TOMLDocument, _ edit: TOMLEdit, changing: Set<String>) throws -> TOMLDocument {
    var expected = old.data
    expected.replaceSubrange(edit.replacedRange, with: edit.inserted)
    #expect(expected == edit.data)
    let new = try TOMLDocument(data: edit.data)
    let oldServers = CodexServers(old), newServers = CodexServers(new)
    for name in oldServers.orderedNames where !changing.contains(name) {
        guard let before = span(oldServers, name) else { continue }
        let after = try #require(span(newServers, name), "server \(name) is no longer standard")
        #expect(old.data[before.range] == new.data[after.range], "server \(name) changed")
    }
    return new
}

/// Removes server `name`, then re-inserts exactly the removed bytes at the span's anchor.
private func removeAndReinsert(_ source: String, _ name: String) throws -> (removed: TOMLEdit, reinserted: TOMLEdit) {
    let doc = try parse(source)
    let target = try #require(span(CodexServers(doc), name))
    let removed = CodexServerEditor.remove(doc, span: target)
    let afterRemove = try verify(doc, removed, changing: [name])
    #expect(CodexServers(afterRemove).entries[name] == nil)
    let reinserted = CodexServerEditor.insert(afterRemove, servers: CodexServers(afterRemove),
                                              text: Data(doc.data[target.range]), anchor: target.anchor)
    try verify(afterRemove, reinserted, changing: [name])
    return (removed, reinserted)
}

struct BadInput: Sendable, CustomTestStringConvertible {
    var source: String
    var line: Int
    var message: String
    var testDescription: String { "\(line): \(message)" }
    init(_ source: String, _ line: Int, _ message: String) {
        self.source = source
        self.line = line
        self.message = message
    }
}

// MARK: - Values

@Suite struct TOMLValueTests {
    @Test func strings() throws {
        let doc = try parse(#"""
        basic = "tab\there \"q\" \\ \u00E9 \U0001F600 \b\f\r\n"
        literal = 'C:\path\no escapes'
        empty = ""
        ml = """
        one
        two \
            three"""
        quotes = """a""b"""""
        mll = '''
        raw \n ''text'''''
        tab = "a	b"
        """#)
        #expect(doc.root["basic"] == .string("tab\there \"q\" \\ é 😀 \u{08}\u{0C}\r\n"))
        #expect(doc.root["literal"] == .string(#"C:\path\no escapes"#))
        #expect(doc.root["empty"] == .string(""))
        #expect(doc.root["ml"] == .string("one\ntwo three"))
        #expect(doc.root["quotes"] == .string(#"a""b"""#))
        #expect(doc.root["mll"] == .string(#"raw \n ''text''"#))
        #expect(doc.root["tab"] == .string("a\tb"))
    }

    @Test func multilineStringsReadCRLFAsNewline() throws {
        let doc = try parse("a = \"\"\"\r\none\r\ntwo\"\"\"\r\nb = '''\r\nx\r\n'''\r\n")
        #expect(doc.root["a"] == .string("one\ntwo"))
        #expect(doc.root["b"] == .string("x\n"))
    }

    @Test func integers() throws {
        let doc = try parse("""
        a = [1, +2, -3, 0, +0, -0, 1_000, 0xDEAD_beef, 0o755, 0b1101]
        max = 9223372036854775807
        min = -9223372036854775808
        """)
        #expect(doc.root["a"] == .array([1, 2, -3, 0, 0, 0, 1000, 0xDEADBEEF, 0o755, 0b1101].map { .integer($0) }))
        #expect(doc.root["max"] == .integer(.max))
        #expect(doc.root["min"] == .integer(.min))
    }

    @Test func floats() throws {
        let doc = try parse("""
        a = [1.5, -0.25, 6.626e-34, 1e6, 1E+2, 1_000.000_1, 0e0, +3.0]
        neg0 = -0.0
        inf = [inf, +inf, -inf]
        nan = -nan
        """)
        #expect(doc.root["a"] == .array([1.5, -0.25, 6.626e-34, 1e6, 100, 1000.0001, 0, 3].map { .float($0) }))
        guard case .float(let neg0)? = doc.root["neg0"], case .float(let nan)? = doc.root["nan"] else {
            Issue.record("expected floats")
            return
        }
        #expect(neg0 == 0 && neg0.sign == .minus)
        #expect(nan.isNaN)
        #expect(doc.root["inf"] == .array([.float(.infinity), .float(.infinity), .float(-.infinity)]))
    }

    @Test func booleansAndDatetimes() throws {
        let doc = try parse("""
        t = true
        f = false
        odt = 1979-05-27T07:32:00Z
        odt2 = 1979-05-27T00:32:00.999999-07:00
        odt3 = 1979-05-27 07:32:00z
        ldt = 1979-05-27t07:32:00
        ld = 2000-02-29
        lt = 00:32:00.5
        leap = 1990-12-31T23:59:60Z
        """)
        #expect(doc.root["t"] == .bool(true))
        #expect(doc.root["f"] == .bool(false))
        #expect(doc.root["odt"] == .datetime("1979-05-27T07:32:00Z"))
        #expect(doc.root["odt2"] == .datetime("1979-05-27T00:32:00.999999-07:00"))
        #expect(doc.root["odt3"] == .datetime("1979-05-27 07:32:00z"))
        #expect(doc.root["ldt"] == .datetime("1979-05-27t07:32:00"))
        #expect(doc.root["ld"] == .datetime("2000-02-29"))
        #expect(doc.root["lt"] == .datetime("00:32:00.5"))
        #expect(doc.root["leap"] == .datetime("1990-12-31T23:59:60Z"))
    }

    @Test func arraysAndInlineTables() throws {
        let doc = try parse("""
        mixed = [ "x", 1, 1.5, [true], { b = 1 } ]
        multi = [
          1,  # one
          # a comment line

          2,
        ]
        empty = [ ]
        it = { x = 1, y.z = "q", "w" = [1, 2], e = {} }
        long = { list = [
          1,
          2] }
        """)
        #expect(doc.root["mixed"] == .array([.string("x"), .integer(1), .float(1.5), .array([.bool(true)]), .table(["b": .integer(1)])]))
        #expect(doc.root["multi"] == .array([.integer(1), .integer(2)]))
        #expect(doc.root["empty"] == .array([]))
        #expect(doc.root["it"] == .table([
            "x": .integer(1), "y": .table(["z": .string("q")]), "w": .array([.integer(1), .integer(2)]), "e": .table([:]),
        ]))
        #expect(doc.root["long"] == .table(["list": .array([.integer(1), .integer(2)])]))
    }

    @Test func keysAndTables() throws {
        let doc = try parse(#"""
        "quoted key" = 1
        'literal key' = 2
        "" = 3
        a . b . "c.d" = 4
        a.b.e = 5

        [ table . "with space" ]
        x = 1

        [fruit]
        apple.color = "red"
        apple.taste.sweet = true

        [fruit.apple.texture]
        smooth = true

        [x.y.z]
        [x]
        y.w = 1

        [[products]]
        name = "Hammer"

        [[products]]

        [[products]]
        name = "Nail"
        [products.size]
        mm = 3
        """#)
        let root = doc.root
        #expect(root["quoted key"] == .integer(1))
        #expect(root["literal key"] == .integer(2))
        #expect(root[""] == .integer(3))
        #expect(root["a"] == .table(["b": .table(["c.d": .integer(4), "e": .integer(5)])]))
        #expect(root["table"] == .table(["with space": .table(["x": .integer(1)])]))
        #expect(root["fruit"] == .table(["apple": .table([
            "color": .string("red"), "taste": .table(["sweet": .bool(true)]), "texture": .table(["smooth": .bool(true)]),
        ])]))
        #expect(root["x"] == .table(["y": .table(["z": .table([:]), "w": .integer(1)])]))
        #expect(root["products"] == .array([
            .table(["name": .string("Hammer")]), .table([:]),
            .table(["name": .string("Nail"), "size": .table(["mm": .integer(3)])]),
        ]))
    }

    @Test func byteOrderMarkAndLineEndings() throws {
        let bom = try TOMLDocument(data: Data([0xEF, 0xBB, 0xBF] + Array("a = 1\n".utf8)))
        #expect(bom.root["a"] == .integer(1))
        #expect(bom.sections[0].range == 3..<9)
        #expect(bom.hasFinalNewline)

        #expect(try parse("a = 1\r\nb = 2\r\n").usesCRLF)
        #expect(try !parse("a = 1\r\nb = 2\n").usesCRLF)
        #expect(try !parse("a = 1").usesCRLF)
        #expect(try !parse("a = 1").hasFinalNewline)
        #expect(try !parse("").hasFinalNewline)
        #expect(try parse("a = 1\r\n").hasFinalNewline)
    }

    static let badInputs: [BadInput] = [
        .init("a = 1\na = 2\n", 2, "duplicate key"),
        .init("a.b = 1\na = 2\n", 2, "duplicate key"),
        .init("a = { x = 1, x = 2 }\n", 1, "duplicate key"),
        .init("a = 1\na.b = 2\n", 2, "key already has a value"),
        .init("[a]\nb = 1\n[a]\n", 3, "table defined more than once"),
        .init("[a]\n[a.b]\n[a]\n", 3, "table defined more than once"),
        .init("[[a]]\n[a]\n", 2, "table defined more than once"),
        .init("[a]\n[[a]]\n", 2, "table defined more than once"),
        .init("x = 1\na.b = 1\n[a]\n", 3, "table already defined by dotted keys"),
        .init("[a]\nb.c = 1\n[a.b]\n", 3, "table already defined by dotted keys"),
        .init("[x]\na.b = 1\n[y]\n[x.a]\n", 4, "table already defined by dotted keys"),
        .init("[[a.b]]\n[a]\nb.c = 1\n", 3, "dotted key extends a table defined elsewhere"),
        .init("[a]\nb = 1\n[c]\n[a]\n", 4, "table defined more than once"),
        .init("a = { x = 1 }\na.y = 2\n", 2, "cannot extend an inline table"),
        .init("a = { x = 1 }\n[a.b]\n", 2, "cannot extend an inline table"),
        .init("a = { x = { y = 1 }, x.z = 2 }\n", 1, "cannot extend an inline table"),
        .init("a = [1]\n[[a]]\n", 2, "cannot extend a static array"),
        .init("a = \"x\n", 1, "unterminated string"),
        .init("\n\na = \"\"\"x\"\"\n", 3, "unterminated string"),
        .init("a = 'x", 1, "unterminated string"),
        .init("a = \"\\x41\"\n", 1, "invalid escape in a string"),
        .init("a = \"\\uD800\"\n", 1, "invalid unicode escape"),
        .init("a = \"\\U00110000\"\n", 1, "invalid unicode escape"),
        .init("a = \"\"\"a\"\"\"\"\"\"\n", 1, "too many quotation marks at the end of a string"),
        .init("a = \"x\u{01}\"\n", 1, "control character"),
        .init("# comment \u{7F}\n", 1, "control character"),
        .init("a = 1\n\nb = 2\rc = 3\n", 3, "carriage return without a line feed"),
        .init("a = 01\n", 1, "invalid value"),
        .init("a = 1__0\n", 1, "invalid value"),
        .init("a = 0X1F\n", 1, "invalid value"),
        .init("a = 1.\n", 1, "invalid value"),
        .init("a = .5\n", 1, "invalid value"),
        .init("a = True\n", 1, "invalid value"),
        .init("a = 9223372036854775808\n", 1, "integer is too large"),
        .init("a = 1979-02-29\n", 1, "invalid date or time"),
        .init("a = 24:00:00\n", 1, "invalid date or time"),
        .init("a = 1979-05-27T07:32\n", 1, "invalid date or time"),
        .init("a = [1 2]\n", 1, "expected , or ] in an array"),
        .init("a = [1,\n2\n", 1, "unterminated array"),
        .init("a = [,]\n", 1, "expected a value"),
        .init("a =\n", 1, "expected a value"),
        .init("a = { x = 1, }\n", 1, "trailing comma in an inline table"),
        .init("a = { x = 1\n}\n", 1, "inline table must be on one line"),
        .init("a = { x = 1 y = 2 }\n", 1, "expected , or } in an inline table"),
        .init("a = 1 b = 2\n", 1, "expected the end of the line"),
        .init("[a]]\n", 1, "expected the end of the line"),
        .init("[a\n", 1, "expected ] at the end of a table header"),
        .init("[[a] ]\n", 1, "expected ]] at the end of a table header"),
        .init("[]\n", 1, "expected a key"),
        .init("a..b = 1\n", 1, "expected a key"),
        .init("a\n", 1, "expected = after a key"),
    ]

    @Test(arguments: badInputs) func rejects(_ bad: BadInput) {
        #expect(throws: TOMLError(line: bad.line, message: bad.message)) { try parse(bad.source) }
    }

    @Test func rejectsInvalidUTF8() {
        for bytes: [UInt8] in [[0x61, 0x3D, 0x22, 0xC3, 0x28, 0x22], [0x61, 0x3D, 0x22, 0xED, 0xA0, 0x80, 0x22],
                               [0x61, 0x3D, 0x22, 0xC0, 0x80, 0x22], [0x61, 0x3D, 0x22, 0xE2, 0x82]] {
            #expect(throws: TOMLError(line: 1, message: "invalid UTF-8")) { try TOMLDocument(data: Data(bytes)) }
        }
    }

    @Test func errorsNeverQuoteTheFile() throws {
        let secret = "sk-SECRET-123"
        let sources = [
            "token = \"\(secret)\"\ntoken = \"\(secret)\"\n",
            "token = \"\(secret)\n",
            "\(secret) 1\n",
            "token = \(secret)\n",
            "[\(secret)]\n[\(secret)]\n",
            "token = \"\(secret)\\q\"\n",
            "token = { \"\(secret)\" = 1, \"\(secret)\" = 2 }\n",
        ]
        for source in sources {
            do {
                _ = try parse(source)
                Issue.record("expected an error")
            } catch let error as TOMLError {
                let description = try #require(error.errorDescription)
                #expect(description.hasPrefix("Line \(error.line): "))
                #expect(!description.contains("SECRET"))
            }
        }
        #expect(TOMLError(line: 12, message: "duplicate key").localizedDescription == "Line 12: duplicate key")
    }

    @Test func limitsNesting() {
        let deep = "a = " + String(repeating: "[", count: 200) + String(repeating: "]", count: 200) + "\n"
        #expect(throws: TOMLError(line: 1, message: "values are nested too deeply")) { try parse(deep) }
        let longKey = (0...100).map { "k\($0)" }.joined(separator: ".") + " = 1\n"
        #expect(throws: TOMLError(line: 1, message: "key has too many parts")) { try parse(longKey) }
    }
}

// MARK: - Sections

@Suite struct TOMLSectionTests {
    @Test func leadingLinesBelongToTheNextHeader() throws {
        let doc = try parse("""
        # top comment
        model = "x"

        # about features
        [features]
        a = 1
        # inside the body
        b.c = 2

        [empty]

        # trailing comment


        """)
        #expect(doc.sections.map(\.path) == [[], ["features"], ["empty"]])
        let root = doc.sections[0], features = doc.sections[1], empty = doc.sections[2]
        #expect(text(doc, root.range) == "# top comment\nmodel = \"x\"\n")
        #expect(root.headerRange == 0..<0)
        #expect(root.headerLine == 0)
        #expect(root.bodyKeys == [["model"]])
        #expect(text(doc, features.range) == "\n# about features\n[features]\na = 1\n# inside the body\nb.c = 2\n")
        #expect(text(doc, features.headerRange) == "[features]\n")
        #expect(text(doc, features.bodyRange) == "a = 1\n# inside the body\nb.c = 2\n")
        #expect(features.headerLine == 5)
        #expect(features.bodyKeys == [["a"], ["b", "c"]])
        #expect(text(doc, empty.range) == "\n[empty]\n")
        #expect(empty.bodyRange.isEmpty)
        // The trailing comment and blank lines belong to nobody.
        #expect(empty.range.upperBound < doc.data.count)
        #expect(text(doc, empty.range.upperBound..<doc.data.count) == "\n# trailing comment\n\n")
    }

    @Test func topCommentsWithoutRootKeysBelongToTheFirstHeader() throws {
        let doc = try parse("# about a\n\n[a]\nx = 1\n")
        #expect(doc.sections[0].range == 0..<0)
        #expect(text(doc, doc.sections[1].range) == "# about a\n\n[a]\nx = 1\n")
        #expect(doc.sections[1].headerLine == 3)
    }

    @Test func headerShapes() throws {
        let doc = try parse("  [ a . \"b.c\" ]  # note\nx = 1\n[[ arr ]]\n[['quoted']]\n")
        #expect(doc.sections.map(\.path) == [[], ["a", "b.c"], ["arr"], ["quoted"]])
        #expect(doc.sections.map(\.isArrayElement) == [false, false, true, true])
        #expect(text(doc, doc.sections[1].headerRange) == "  [ a . \"b.c\" ]  # note\n")
    }

    @Test func multilineValuesStayInTheirSection() throws {
        let doc = try parse("[a]\nx = [\n  1,\n\n  # c\n  2,\n]\ns = \"\"\"\n\n[b]\n\"\"\"\n[c]\n")
        #expect(doc.sections.map(\.path) == [[], ["a"], ["c"]])
        #expect(doc.root["a"]?.tableValue?["s"] == .string("\n[b]\n"))
        #expect(text(doc, doc.sections[1].bodyRange).hasSuffix("[b]\n\"\"\"\n"))
    }

    @Test func crlfRanges() throws {
        let doc = try parse("a = 1\r\n\r\n# c\r\n[t]\r\nx = 1\r\n")
        #expect(text(doc, doc.sections[0].range) == "a = 1\r\n")
        #expect(text(doc, doc.sections[1].range) == "\r\n# c\r\n[t]\r\nx = 1\r\n")
        #expect(text(doc, doc.sections[1].headerRange) == "[t]\r\n")
    }

    @Test func realisticCodexConfig() throws {
        let doc = try parse(Fixtures.realistic)
        #expect(doc.root["model"] == .string("gpt-5.5"))
        #expect(doc.root["model_reasoning_effort"] == .string("high"))
        #expect(doc.sections.map(\.path) == [
            [], ["features"], ["projects", "/Users/me/Developer/app"], ["notice"], ["mcp_servers", "a"], ["mcp_servers", "b"],
            ["mcp_servers", "c"], ["mcp_servers", "c", "env"], ["skills", "config"], ["skills", "config"], ["model_providers", "x"],
        ])
        #expect(doc.root["projects"] == .table(["/Users/me/Developer/app": .table(["trust_level": .string("trusted")])]))
        #expect(doc.root["skills"] == .table(["config": .array([
            .table(["path": .string("/skills/one"), "enabled": .bool(false)]),
            .table(["path": .string("/skills/two"), "enabled": .bool(true)]),
        ])]))

        let servers = CodexServers(doc)
        #expect(servers.orderedNames == ["a", "b", "c"])
        #expect(servers.tableSection == nil)
        #expect(servers.tableKeys.isEmpty)
        let a = try #require(span(servers, "a")), b = try #require(span(servers, "b")), c = try #require(span(servers, "c"))
        #expect(a.anchor == ["notice"])
        #expect(b.anchor == ["mcp_servers", "a"])
        #expect(c.anchor == ["mcp_servers", "b"])
        #expect(text(doc, a.range).hasPrefix("\n# Tools\n[mcp_servers.a]\n"))
        #expect(text(doc, c.range) == "\n[mcp_servers.c]\ncommand = \"/usr/local/bin/c\"\n\n[mcp_servers.c.env]\nHOME_DIR = \"/tmp\"\n")
        #expect(text(doc, c.bodyRange) == "command = \"/usr/local/bin/c\"\n\n[mcp_servers.c.env]\nHOME_DIR = \"/tmp\"\n")

        #expect(CodexServer.toClaude(name: "a", a.value).map(\.def) == .success([
            "command": "npx", "args": ["-y", "@acme/server"], "env": ["API_KEY": "abc", "DEBUG.LEVEL": "1"],
        ]))
        #expect(CodexServer.toClaude(name: "b", b.value).map(\.def) == .success([
            "type": "http", "url": "https://mcp.example.com/mcp", "headers": ["Authorization": "Bearer ${B_TOKEN}"],
        ]))
        #expect(CodexServer.toClaude(name: "c", c.value).map(\.def) == .success([
            "command": "/usr/local/bin/c", "env": ["HOME_DIR": "/tmp"],
        ]))
    }
}

enum Fixtures {
    static let realistic = """
    model = "gpt-5.5"
    model_reasoning_effort = "high"

    [features]
    web_search_request = true

    [projects."/Users/me/Developer/app"]
    trust_level = "trusted"

    [notice]
    hide_full_access_warning = true

    # Tools
    [mcp_servers.a]
    command = "npx"
    args = ["-y", "@acme/server"]
    env = { API_KEY = "abc", "DEBUG.LEVEL" = "1" }

    [mcp_servers.b]
    url = "https://mcp.example.com/mcp"
    bearer_token_env_var = "B_TOKEN"

    [mcp_servers.c]
    command = "/usr/local/bin/c"

    [mcp_servers.c.env]
    HOME_DIR = "/tmp"

    [[skills.config]]
    path = "/skills/one"
    enabled = false

    [[skills.config]]
    path = "/skills/two"
    enabled = true

    [model_providers.x]
    name = "X"
    base_url = "https://x.example/v1"

    """

    static let threeServers = """
    model = "gpt"

    [mcp_servers.first]
    command = "one"

    # second's comment
    # (two lines)
    [mcp_servers.second]
    command = "two"
    args = ["a"]

    [mcp_servers.second.env]
    K = "v"

    [mcp_servers.third]
    url = "https://x"

    """
}

// MARK: - Codex servers

@Suite struct CodexServersTests {
    @Test func unsafeForms() throws {
        func entry(_ source: String, _ name: String) throws -> CodexServerEntry? {
            CodexServers(try parse(source)).entries[name]
        }
        // Inline in [mcp_servers], dotted in [mcp_servers], a non-table value.
        #expect(try entry("[mcp_servers]\nx = { command = \"a\" }\n", "x") == .unsafe(name: "x", line: 2))
        #expect(try entry("[mcp_servers]\n\nx.command = \"a\"\n", "x") == .unsafe(name: "x", line: 3))
        #expect(try entry("[mcp_servers]\nx = 5\n", "x") == .unsafe(name: "x", line: 2))
        // [[mcp_servers.x]]
        #expect(try entry("[[mcp_servers.x]]\ncommand = \"a\"\n", "x") == .unsafe(name: "x", line: 1))
        // Sub-table before the header, sub-table without a header, sections not contiguous.
        #expect(try entry("[mcp_servers.x.env]\nA = \"1\"\n[mcp_servers.x]\ncommand = \"a\"\n", "x") == .unsafe(name: "x", line: 1))
        #expect(try entry("[mcp_servers.x.env]\nA = \"1\"\n", "x") == .unsafe(name: "x", line: 1))
        #expect(try entry("[mcp_servers.x]\ncommand = \"a\"\n[other]\n[mcp_servers.x.env]\nA = \"1\"\n", "x") == .unsafe(name: "x", line: 1))
        // A dotted key from another server's section can't reach x, but one from the root can.
        let mixed = try parse("mcp_servers.x.command = \"a\"\n[mcp_servers.y]\ncommand = \"b\"\n")
        #expect(CodexServers(mixed).entries == ["x": .unsafe(name: "x", line: 1), "y": .unsafe(name: "y", line: 2)])
        // The whole table inline.
        let inline = CodexServers(try parse("mcp_servers = { x = { command = \"a\" }, y = { url = \"u\" } }\n"))
        #expect(inline.entries == ["x": .unsafe(name: "x", line: 1), "y": .unsafe(name: "y", line: 1)])
        #expect(inline.orderedNames == ["x", "y"])
    }

    @Test func dottedKeysInsideTheServersOwnSectionsAreFine() throws {
        let servers = CodexServers(try parse("[mcp_servers.x]\ncommand = \"a\"\nenv.A = \"1\"\n[mcp_servers.x.oauth]\nclient_id = \"c\"\n"))
        let x = try #require(span(servers, "x"))
        #expect(x.value["env"] == .table(["A": .string("1")]))
        #expect(x.value["oauth"] == .table(["client_id": .string("c")]))
    }

    @Test func tableKeysAndAnchorsAroundUnsafeServers() throws {
        let doc = try parse("""
        [mcp_servers]
        inline = { command = "i" }
        stray = 1

        [mcp_servers.u.env]
        A = "1"

        [mcp_servers.s]
        command = "s"

        [mcp_servers.u]
        command = "u"

        [mcp_servers.t]
        command = "t"

        """)
        let servers = CodexServers(doc)
        #expect(servers.orderedNames == ["inline", "stray", "u", "s", "t"])
        #expect(servers.tableSection?.headerLine == 1)
        #expect(Set(servers.tableKeys.keys) == ["inline", "stray", "u"])
        #expect(servers.tableKeys["stray"] == .integer(1))
        #expect(servers.entries["u"] == .unsafe(name: "u", line: 5))
        #expect(span(servers, "s")?.anchor == ["mcp_servers", "u", "env"])  // exact path of an unsafe neighbour
        #expect(span(servers, "t")?.anchor == ["mcp_servers", "u"])
        // Both still round-trip.
        for name in ["s", "t"] {
            #expect(try removeAndReinsert(String(decoding: doc.data, as: UTF8.self), name).reinserted.data == doc.data)
        }
    }

    @Test func quotedNamesAreNeverSubTables() throws {
        let doc = try parse("""
        [mcp_servers.a]
        command = "a"

        [mcp_servers."a.b"]
        command = "ab"

        [mcp_servers.a.env]
        K = "v"

        """)
        let servers = CodexServers(doc)
        #expect(servers.orderedNames == ["a", "a.b"])
        #expect(span(servers, "a.b")?.value == ["command": .string("ab")])
        #expect(servers.entries["a"] == .unsafe(name: "a", line: 1))  // its env sub-table isn't contiguous
    }

    @Test func nonTableMCPServers() throws {
        #expect(CodexServers(try parse("mcp_servers = 1\n")).entries.isEmpty)
        #expect(CodexServers(try parse("[[mcp_servers]]\nx = 1\n")).entries.isEmpty)
        #expect(CodexServers(try parse("model = \"x\"\n")).entries.isEmpty)
    }
}

// MARK: - Editing

@Suite struct CodexEditorTests {
    @Test(arguments: ["first", "second", "third"]) func removeThenReinsertIsIdentical(_ name: String) throws {
        let source = Fixtures.threeServers
        #expect(try removeAndReinsert(source, name).reinserted.data == Data(source.utf8))
        let crlf = source.replacingOccurrences(of: "\n", with: "\r\n")
        let result = try removeAndReinsert(crlf, name)
        #expect(result.reinserted.data == Data(crlf.utf8))
        #expect(!String(decoding: result.removed.data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "").contains("\n"))
    }

    @Test func spansAndAnchorsOfTheSample() throws {
        let doc = try parse(Fixtures.threeServers)
        let servers = CodexServers(doc)
        #expect(span(servers, "first")?.anchor == [])
        #expect(span(servers, "second")?.anchor == ["mcp_servers", "first"])
        #expect(span(servers, "third")?.anchor == ["mcp_servers", "second"])
        let second = try #require(span(servers, "second"))
        #expect(text(doc, second.range).hasPrefix("\n# second's comment\n# (two lines)\n[mcp_servers.second]\n"))
        #expect(text(doc, second.range).hasSuffix("[mcp_servers.second.env]\nK = \"v\"\n"))
    }

    @Test(arguments: ["a", "b"]) func reinsertNextToOtherTables(_ name: String) throws {
        let followed = "[mcp_servers.a]\ncommand = \"a\"\n\n[mcp_servers.b]\ncommand = \"b\"\n\n[model_providers.x]\nname = \"x\"\n"
        #expect(try removeAndReinsert(followed, name).reinserted.data == Data(followed.utf8))
    }

    @Test func reinsertAfterFeatures() throws {
        let source = "[features]\nx = true\n\n# about s\n[mcp_servers.s]\ncommand = \"s\"\n\n[other]\ny = 1\n"
        let doc = try parse(source)
        #expect(span(CodexServers(doc), "s")?.anchor == ["features"])
        #expect(try removeAndReinsert(source, "s").reinserted.data == Data(source.utf8))
    }

    @Test func reinsertBetweenArraysOfTables() throws {
        // The anchor of a server after [[x]] elements is ["x"]; the last element with that path is used.
        let source = "[[skills.config]]\npath = \"1\"\n\n[[skills.config]]\npath = \"2\"\n\n[mcp_servers.s]\ncommand = \"s\"\n"
        #expect(try removeAndReinsert(source, "s").reinserted.data == Data(source.utf8))
    }

    /// The server is the last thing in the file and the file has no final newline. The span starts at
    /// a line start, so removing it leaves a file that ends with a line ending; re-inserting the
    /// removed bytes (which lack a final newline) at the end restores the original exactly.
    @Test(arguments: [
        "[mcp_servers.a]\ncommand = \"a\"\n\n[mcp_servers.b]\ncommand = \"b\"",
        "model = 1\n[mcp_servers.b]\ncommand = \"b\"",
        "[mcp_servers.b]\ncommand = \"b\"",
        "[mcp_servers.b]",
        "[mcp_servers.a]\r\ncommand = \"a\"\r\n\r\n[mcp_servers.b]\r\ncommand = \"b\"",
    ])
    func lastServerWithoutFinalNewline(_ source: String) throws {
        let (removed, reinserted) = try removeAndReinsert(source, "b")
        #expect(try parse(String(decoding: removed.data, as: UTF8.self)).hasFinalNewline || removed.data.isEmpty)
        #expect(!removed.addedFinalNewline)
        #expect(!reinserted.addedFinalNewline)
        #expect(reinserted.data == Data(source.utf8))
    }

    @Test func trailingCommentsStayPutOnRemoveAndReinsert() throws {
        for source in ["[mcp_servers.a]\nx = 1\n[mcp_servers.b]\ny = 2\n\n# end\n", "[mcp_servers.a]\nx = 1\n[mcp_servers.b]\ny = 2\n# end"] {
            #expect(try removeAndReinsert(source, "b").reinserted.data == Data(source.utf8))
        }
    }

    @Test func reinsertLandsAfterTheAnchorEvenWhenItGrew() throws {
        let doc = try parse(Fixtures.threeServers)
        let second = try #require(span(CodexServers(doc), "second"))
        let removedBytes = Data(doc.data[second.range])
        let afterRemove = try verify(doc, CodexServerEditor.remove(doc, span: second), changing: ["second"])

        let first = try #require(span(CodexServers(afterRemove), "first"))
        let body = Data(CodexServerEditor.bodyText(keys: [("command", .string("one")), ("args", .array([.string("--more")]))], crlf: false).utf8)
        let grown = try verify(afterRemove, CodexServerEditor.replaceBody(afterRemove, span: first, body: body), changing: ["first"])

        let edit = CodexServerEditor.insert(grown, servers: CodexServers(grown), text: removedBytes, anchor: second.anchor)
        let final = try verify(grown, edit, changing: ["second"])
        let expected = Fixtures.threeServers.replacingOccurrences(of: "command = \"one\"\n", with: "command = \"one\"\nargs = [\"--more\"]\n")
        #expect(final.data == Data(expected.utf8))
        #expect(CodexServers(final).orderedNames == ["first", "second", "third"])
    }

    @Test(arguments: ["a.b", "x@y", "--zz", "café", "mcp_servers", "has \"quotes\"", "back\\slash", "tab\there", ""])
    func namesRoundTrip(_ name: String) throws {
        let source = "[mcp_servers.a]\ncommand = \"a\"\n\n[other]\nk = 1\n"
        let doc = try parse(source)
        let text = CodexServerEditor.serverText(name: name, keys: [("command", .string("x"))], crlf: false)
        let edit = CodexServerEditor.insert(doc, servers: CodexServers(doc), text: Data(text.utf8), anchor: nil)
        let new = try verify(doc, edit, changing: [name])
        let servers = CodexServers(new)
        #expect(servers.orderedNames == ["a", name])
        let added = try #require(span(servers, name))
        #expect(new.data[added.range] == Data(text.utf8))
        #expect(added.value == ["command": .string("x")])
        #expect(added.anchor == ["mcp_servers", "a"])
        let removed = CodexServerEditor.remove(new, span: added)
        #expect(removed.data == Data(source.utf8))
    }

    @Test func serverTextQuotesNamesThatAreNotBare() {
        #expect(CodexServerEditor.serverText(name: "a.b", keys: [], crlf: false) == "\n[mcp_servers.\"a.b\"]\n")
        #expect(CodexServerEditor.serverText(name: "--zz_9", keys: [], crlf: false) == "\n[mcp_servers.--zz_9]\n")
        #expect(CodexServerEditor.serverText(name: "q\"\\\n", keys: [], crlf: false) == "\n[mcp_servers.\"q\\\"\\\\\\n\"]\n")
    }

    // MARK: Insert placement

    private func insertNew(_ source: String, anchor: [String]?) throws -> (edit: TOMLEdit, new: TOMLDocument, text: Data) {
        let doc = try parse(source)
        let text = Data(CodexServerEditor.serverText(name: "new", keys: [("command", .string("n"))], crlf: doc.usesCRLF).utf8)
        let edit = CodexServerEditor.insert(doc, servers: CodexServers(doc), text: text, anchor: anchor)
        let new = try verify(doc, edit, changing: ["new"])
        return (edit, new, text)
    }

    @Test func insertWithoutAnchorGoesAfterTheLastServer() throws {
        let source = "[mcp_servers.a]\ncommand = \"a\"\n\n[model_providers.x]\nname = \"x\"\n"
        for anchor: [String]? in [nil, ["mcp_servers", "gone"], ["nowhere"]] {
            let (edit, new, text) = try insertNew(source, anchor: anchor)
            #expect(edit.replacedRange == 30..<30)  // right after "command = \"a\"\n"
            let added = try #require(span(CodexServers(new), "new"))
            #expect(new.data[added.range] == text)
            #expect(added.anchor == ["mcp_servers", "a"])
        }
    }

    @Test func insertAfterNamedSections() throws {
        let source = "model = 1\n\n[features]\nx = 1\n\n[mcp_servers]\n\n[other]\ny = 2\n"
        let (afterFeatures, new1, text) = try insertNew(source, anchor: ["features"])
        #expect(String(decoding: new1.data, as: UTF8.self).hasPrefix("model = 1\n\n[features]\nx = 1\n" + String(decoding: text, as: UTF8.self)))
        #expect(!afterFeatures.addedFinalNewline)
        let (_, new2, _) = try insertNew(source, anchor: [])
        #expect(String(decoding: new2.data, as: UTF8.self).hasPrefix("model = 1\n" + String(decoding: text, as: UTF8.self) + "\n[features]"))
        // No servers yet: after the bare [mcp_servers] section, for ["mcp_servers"] and for nil.
        for anchor: [String]? in [["mcp_servers"], nil] {
            let (_, new, _) = try insertNew(source, anchor: anchor)
            #expect(String(decoding: new.data, as: UTF8.self) == "model = 1\n\n[features]\nx = 1\n\n[mcp_servers]\n" + String(decoding: text, as: UTF8.self) + "\n[other]\ny = 2\n")
            #expect(span(CodexServers(new), "new").map { new.data[$0.range] } == text)
        }
    }

    @Test func insertAtEndOfFile() throws {
        // Nothing to anchor to: the very end of the file.
        let (edit, new, text) = try insertNew("model = 1\n", anchor: nil)
        #expect(edit.replacedRange == 10..<10 && !edit.addedFinalNewline)
        #expect(span(CodexServers(new), "new").map { new.data[$0.range] } == text)

        // No final newline: one line ending is added first, in the same edit.
        let (edit2, new2, text2) = try insertNew("model = 1", anchor: nil)
        #expect(edit2.addedFinalNewline)
        #expect(edit2.replacedRange == 9..<9)
        #expect(edit2.inserted == Data("\n".utf8) + text2)
        #expect(span(CodexServers(new2), "new").map { new2.data[$0.range] } == text2)

        // CRLF file without a final newline gets CRLF.
        let (edit3, _, _) = try insertNew("a = 1\r\nmodel = 1", anchor: nil)
        #expect(edit3.inserted.prefix(4) == Data("\r\n\r\n".utf8))

        // Empty file: nothing to terminate.
        let (edit4, _, text4) = try insertNew("", anchor: nil)
        #expect(!edit4.addedFinalNewline && edit4.inserted == text4)

        // Trailing comment lines: the insert goes after them, so they become the new server's
        // leading lines (its span = those lines + the inserted text).
        let (_, new5, text5) = try insertNew("model = 1\n\n# end\n", anchor: nil)
        let added = try #require(span(CodexServers(new5), "new"))
        #expect(new5.data[added.range] == Data("\n# end\n".utf8) + text5)
    }

    @Test func insertedTextAlwaysEndsWithALineEndingBeforeOtherContent() throws {
        let doc = try parse("[mcp_servers.a]\ncommand = \"a\"\n[other]\n")
        let a = try #require(span(CodexServers(doc), "a"))
        let edit = CodexServerEditor.insert(doc, servers: CodexServers(doc), text: Data("[mcp_servers.b]\ncommand = \"b\"".utf8), anchor: a.anchor)
        #expect(edit.inserted == Data("[mcp_servers.b]\ncommand = \"b\"\n".utf8))
        try verify(doc, edit, changing: ["b"])
    }

    // MARK: Replace body

    @Test func replaceBodyKeepsCommentsAndHeader() throws {
        let doc = try parse(Fixtures.threeServers)
        let second = try #require(span(CodexServers(doc), "second"))
        let body = Data(CodexServerEditor.bodyText(keys: [("command", .string("2"))], crlf: false).utf8)
        let edit = CodexServerEditor.replaceBody(doc, span: second, body: body)
        let new = try verify(doc, edit, changing: ["second"])
        let replaced = try #require(span(CodexServers(new), "second"))
        #expect(text(new, replaced.range) == "\n# second's comment\n# (two lines)\n[mcp_servers.second]\ncommand = \"2\"\n")
        #expect(replaced.value == ["command": .string("2")])
        #expect(edit.replacedRange == second.bodyRange && !edit.addedFinalNewline)
    }

    @Test func replaceBodyEdgeCases() throws {
        // The header is the unterminated last line.
        let doc = try parse("[mcp_servers.a]")
        let a = try #require(span(CodexServers(doc), "a"))
        let edit = CodexServerEditor.replaceBody(doc, span: a, body: Data("command = \"x\"\n".utf8))
        #expect(edit.data == Data("[mcp_servers.a]\ncommand = \"x\"\n".utf8))
        #expect(edit.addedFinalNewline)

        // A body without a final line ending, followed by more content.
        let doc2 = try parse("[mcp_servers.a]\nx = 1\n[mcp_servers.b]\ny = 2\n")
        let a2 = try #require(span(CodexServers(doc2), "a"))
        let edit2 = CodexServerEditor.replaceBody(doc2, span: a2, body: Data("command = \"x\"".utf8))
        #expect(edit2.data == Data("[mcp_servers.a]\ncommand = \"x\"\n[mcp_servers.b]\ny = 2\n".utf8))
        try verify(doc2, edit2, changing: ["a"])

        // Last server in a file without a final newline stays without one.
        let doc3 = try parse("[mcp_servers.a]\nx = 1")
        let a3 = try #require(span(CodexServers(doc3), "a"))
        #expect(CodexServerEditor.replaceBody(doc3, span: a3, body: Data("y = 2".utf8)).data == Data("[mcp_servers.a]\ny = 2".utf8))
    }

    @Test func replaceBodyDropsSubTables() throws {
        let source = "[mcp_servers.c]\ncommand = \"c\"\n\n[mcp_servers.c.env]\nA = \"1\"\n\n# next\n[mcp_servers.d]\ncommand = \"d\"\n"
        let doc = try parse(source)
        let c = try #require(span(CodexServers(doc), "c"))
        let body = CodexServerEditor.bodyText(keys: [("command", .string("c")), ("env", .table(["A": .string("1")]))], crlf: false)
        let edit = CodexServerEditor.replaceBody(doc, span: c, body: Data(body.utf8))
        let new = try verify(doc, edit, changing: ["c"])
        #expect(String(decoding: new.data, as: UTF8.self) == "[mcp_servers.c]\ncommand = \"c\"\nenv = { A = \"1\" }\n\n# next\n[mcp_servers.d]\ncommand = \"d\"\n")
        #expect(span(CodexServers(new), "c")?.value == span(CodexServers(doc), "c")?.value)
    }
}

// MARK: - Formatting

@Suite struct TOMLFormatTests {
    @Test func serverAndBodyText() {
        let keys: [(String, TOMLValue)] = [
            ("command", .string("npx")), ("args", .array([.string("-y"), .string("x")])),
            ("env", .table(["B": .string("2"), "A": .string("1")])),
        ]
        #expect(CodexServerEditor.serverText(name: "my-server", keys: keys, crlf: false) ==
            "\n[mcp_servers.my-server]\ncommand = \"npx\"\nargs = [\"-y\", \"x\"]\nenv = { A = \"1\", B = \"2\" }\n")
        #expect(CodexServerEditor.serverText(name: "s", keys: [("url", .string("u"))], crlf: true) == "\r\n[mcp_servers.s]\r\nurl = \"u\"\r\n")
        #expect(CodexServerEditor.bodyText(keys: [], crlf: false) == "")
    }

    @Test func values() {
        let f = CodexServerEditor.formatValue
        #expect(f(.string("a\"b\\c\nd\te\u{01}f\u{7F}é")) == #""a\"b\\c\nd\te\u0001f\u007Fé""#)
        #expect(f(.integer(-42)) == "-42")
        #expect(f(.float(1)) == "1.0")
        #expect(f(.float(0.1)) == "0.1")
        #expect(f(.float(1e300)) == "1e+300")
        #expect(f(.float(-0.0)) == "-0.0")
        #expect(f(.float(.nan)) == "nan")
        #expect(f(.float(-.infinity)) == "-inf")
        #expect(f(.bool(true)) == "true")
        #expect(f(.datetime("1979-05-27 07:32:00Z")) == "1979-05-27 07:32:00Z")
        #expect(f(.array([])) == "[]")
        #expect(f(.table([:])) == "{}")
        #expect(f(.table(["K": .string("v"), "a.b": .string("x")])) == #"{ K = "v", "a.b" = "x" }"#)
        #expect(f(.array([.table(["x": .array([.integer(1)])])])) == "[{ x = [1] }]")
    }

    @Test func formattedValuesParseBack() throws {
        let values: [TOMLValue] = [
            .string("multi\nline \"quoted\" \\ \u{00}\u{1F} 😀"), .integer(.min), .float(6.626e-34), .float(-1.5), .float(.infinity),
            .float(123456789.0), .float(5e-324), .bool(false), .datetime("1979-05-27T00:32:00.999999-07:00"), .datetime("07:32:00"),
            .array([.string("a"), .integer(1), .array([])]),
            .table(["": .string("empty key"), "x y": .table(["z": .bool(true)]), "über": .integer(1)]),
        ]
        for value in values {
            let doc = try parse("k = " + CodexServerEditor.formatValue(value) + "\n")
            #expect(doc.root["k"] == value)
        }
    }
}

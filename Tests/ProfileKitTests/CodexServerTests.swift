import Foundation
import Testing
@testable import ProfileKit

// MARK: - Helpers

/// A Codex server table written as TOML (the body of `[mcp_servers.<name>]`).
private func codex(_ toml: String) throws -> [String: TOMLValue] {
    try TOMLDocument(data: Data(toml.utf8)).root
}

/// The keys of a TOML snippet in file order (first part of each key line).
private func keyOrder(_ toml: String) throws -> [String] {
    var seen: [String] = []
    for path in try TOMLDocument(data: Data(toml.utf8)).sections[0].bodyKeys where !seen.contains(path[0]) {
        seen.append(path[0])
    }
    return seen
}

private struct Entry: Equatable, CustomStringConvertible {
    var key: String
    var value: TOMLValue
    var description: String { "\(key) = \(CodexServerEditor.formatValue(value))" }
}

/// `fromClaude` with Equatable output.
private func fromClaude(_ def: JSONValue) -> Result<[Entry], CodexUnsupported> {
    CodexServer.fromClaude(def).map { $0.map { Entry(key: $0.0, value: $0.1) } }
}

/// What `fromClaude` should produce, written as TOML.
private func entries(_ toml: String) throws -> [Entry] {
    let table = try codex(toml)
    return try keyOrder(toml).map { Entry(key: $0, value: table[$0]!) }
}

private func toClaude(_ toml: String, name: String = "server") throws -> Result<JSONValue, CodexUnsupported> {
    CodexServer.toClaude(name: name, try codex(toml)).map(\.def)
}

private func failure(_ result: Result<some Any, CodexUnsupported>) -> String? {
    if case .failure(let problem) = result { return problem.reason }
    return nil
}

struct Mapping: Sendable, CustomTestStringConvertible {
    var claude: String  // JSON, in the canonical form toClaude produces
    var codex: String   // TOML, keys in fromClaude's order
    var testDescription: String { claude }
}

// MARK: - Mapping

@Suite struct CodexMappingTests {
    /// Each row of the mapping table, as exact inverses.
    static let mappings: [Mapping] = [
        // command, args
        .init(claude: #"{"command": "npx", "args": ["-y", "@acme/server"]}"#,
              codex: #"command = "npx"\#nargs = ["-y", "@acme/server"]"#),
        .init(claude: #"{"command": "/usr/bin/tool"}"#, codex: #"command = "/usr/bin/tool""#),
        // env pass-through → env_vars (sorted)
        .init(claude: #"{"command": "x", "env": {"ZED": "${ZED}", "API_KEY": "${API_KEY}"}}"#,
              codex: #"command = "x"\#nenv_vars = ["API_KEY", "ZED"]"#),
        // other env → env
        .init(claude: #"{"command": "x", "env": {"DEBUG": "1", "HOME_DIR": "/tmp"}}"#,
              codex: #"command = "x"\#nenv = { DEBUG = "1", HOME_DIR = "/tmp" }"#),
        // both kinds at once
        .init(claude: #"{"command": "x", "args": ["a"], "env": {"K": "${K}", "MODE": "fast"}}"#,
              codex: #"command = "x"\#nargs = ["a"]\#nenv_vars = ["K"]\#nenv = { MODE = "fast" }"#),
        // url
        .init(claude: #"{"type": "http", "url": "https://mcp.example.com/mcp"}"#, codex: #"url = "https://mcp.example.com/mcp""#),
        // Authorization: Bearer ${VAR}
        .init(claude: #"{"type": "http", "url": "https://x", "headers": {"Authorization": "Bearer ${TOKEN}"}}"#,
              codex: #"url = "https://x"\#nbearer_token_env_var = "TOKEN""#),
        // header = ${VAR}
        .init(claude: #"{"type": "http", "url": "https://x", "headers": {"X-Api-Key": "${KEY}"}}"#,
              codex: #"url = "https://x"\#nenv_http_headers = { X-Api-Key = "KEY" }"#),
        // plain headers
        .init(claude: #"{"type": "http", "url": "https://x", "headers": {"X-Team": "core", "Accept": "text/plain"}}"#,
              codex: #"url = "https://x"\#nhttp_headers = { Accept = "text/plain", X-Team = "core" }"#),
        // oauth
        .init(claude: #"{"type": "http", "url": "https://x", "oauth": {"clientId": "cid", "callbackPort": 3118}}"#,
              codex: #"url = "https://x"\#noauth = { client_id = "cid", callback_port = 3118 }"#),
        .init(claude: #"{"type": "http", "url": "https://x", "oauth": {"clientId": "cid"}}"#,
              codex: #"url = "https://x"\#noauth = { client_id = "cid" }"#),
        // oauth.scopes → scopes
        .init(claude: #"{"type": "http", "url": "https://x", "oauth": {"scopes": ["read", "write"]}}"#,
              codex: #"url = "https://x"\#nscopes = ["read", "write"]"#),
        // everything an HTTP server can have
        .init(claude: #"""
              {"type": "http", "url": "https://x/mcp",
               "headers": {"Authorization": "Bearer ${TOKEN}", "X-Key": "${KEY}", "X-Plain": "p"},
               "oauth": {"clientId": "cid", "callbackPort": 3118, "scopes": ["a"]}}
              """#,
              codex: #"""
              url = "https://x/mcp"
              bearer_token_env_var = "TOKEN"
              http_headers = { X-Plain = "p" }
              env_http_headers = { X-Key = "KEY" }
              oauth = { client_id = "cid", callback_port = 3118 }
              scopes = ["a"]
              """#),
    ]

    @Test(arguments: mappings) func claudeToCodex(_ m: Mapping) throws {
        #expect(fromClaude(try JSONValue.parse(m.claude)) == .success(try entries(m.codex)))
    }

    @Test(arguments: mappings) func codexToClaude(_ m: Mapping) throws {
        let result = CodexServer.toClaude(name: "server", try codex(m.codex))
        #expect(result.map(\.def) == .success(try JSONValue.parse(m.claude)))
        #expect(result.map(\.literalVariables) == .success([]))
    }

    @Test(arguments: mappings) func throughAConfigFile(_ m: Mapping) throws {
        // Claude → Codex keys → serverText → insert into a file → parse → Claude again.
        let keys = try CodexServer.fromClaude(JSONValue.parse(m.claude)).get()
        let doc = try TOMLDocument(data: Data("model = \"x\"\n".utf8))
        let text = CodexServerEditor.serverText(name: "s", keys: keys, crlf: false)
        let edit = CodexServerEditor.insert(doc, servers: CodexServers(doc), text: Data(text.utf8), anchor: nil)
        let servers = CodexServers(try TOMLDocument(data: edit.data))
        guard case .standard(let span)? = servers.entries["s"] else {
            Issue.record("server s missing")
            return
        }
        #expect(CodexServer.toClaude(name: "s", span.value).map(\.def) == .success(try JSONValue.parse(m.claude)))
    }

    @Test func alternativeSpellingsOnTheClaudeSide() throws {
        // Explicit stdio, streamable-http and a lower-case authorization header map to the same Codex keys.
        #expect(fromClaude(["type": "stdio", "command": "x"]) == .success(try entries(#"command = "x""#)))
        #expect(fromClaude(["type": "streamable-http", "url": "https://x"]) == .success(try entries(#"url = "https://x""#)))
        for header in ["authorization", "AUTHORIZATION", "Authorization"] {
            #expect(fromClaude(["type": "http", "url": "u", "headers": [header: "Bearer ${T}"]])
                == .success(try entries("url = \"u\"\nbearer_token_env_var = \"T\"")))
        }
        // Empty args, env and headers are omitted.
        #expect(fromClaude(["command": "x", "args": [], "env": [:]]) == .success(try entries(#"command = "x""#)))
        #expect(fromClaude(["type": "http", "url": "u", "headers": [:], "oauth": [:]]) == .success(try entries(#"url = "u""#)))
    }

    @Test func alternativeSpellingsOnTheCodexSide() throws {
        // Empty values are omitted.
        #expect(try toClaude("command = \"x\"\nargs = []\nenv = {}\nenv_vars = []") == .success(["command": "x"]))
        #expect(try toClaude("url = \"u\"\nhttp_headers = {}\noauth = {}\nscopes = []") == .success(["type": "http", "url": "u"]))
        // env_vars entries may be tables; a missing source means local.
        #expect(try toClaude(#"""
        command = "x"
        env_vars = ["A", { name = "B", source = "local" }, { name = "C" }, "A"]
        """#) == .success(["command": "x", "env": ["A": "${A}", "B": "${B}", "C": "${C}"]]))
        // env as a sub-table is the same as env inline.
        let sub = try TOMLDocument(data: Data("[mcp_servers.s]\ncommand = \"x\"\n[mcp_servers.s.env]\nK = \"v\"\n".utf8))
        guard case .standard(let span)? = CodexServers(sub).entries["s"] else {
            Issue.record("server s missing")
            return
        }
        #expect(CodexServer.toClaude(name: "s", span.value) == CodexServer.toClaude(name: "s", try codex("command = \"x\"\nenv = { K = \"v\" }")))
    }

    @Test func briefExamples() throws {
        #expect(fromClaude(["command": "npx", "args": ["-y", "x"], "env": ["K": "${K}"]])
            == .success(try entries("command = \"npx\"\nargs = [\"-y\", \"x\"]\nenv_vars = [\"K\"]")))
        #expect(fromClaude([
            "type": "http", "url": "https://mcp.example.com",
            "headers": ["Authorization": "Bearer ${TOKEN}"], "oauth": ["clientId": "abc", "callbackPort": 3118],
        ]) == .success(try entries(#"""
        url = "https://mcp.example.com"
        bearer_token_env_var = "TOKEN"
        oauth = { client_id = "abc", callback_port = 3118 }
        """#)))
    }

    @Test func literalVariables() throws {
        let posthog = CodexServer.toClaude(name: "posthog", try codex(#"""
        command = "npx"
        args = ["-y", "mcp-remote@latest", "https://mcp.posthog.com/sse", "--header", "${POSTHOG_AUTH_HEADER}"]
        env_vars = ["POSTHOG_AUTH_HEADER"]
        """#))
        #expect(posthog.map(\.literalVariables) == .success(["POSTHOG_AUTH_HEADER"]))
        // Copied as written.
        #expect(posthog.map { $0.def["args"] } == .success(["-y", "mcp-remote@latest", "https://mcp.posthog.com/sse", "--header", "${POSTHOG_AUTH_HEADER}"]))

        let everywhere = CodexServer.toClaude(name: "s", try codex(#"""
        url = "https://${HOST}/mcp?a=${HOST}"
        http_headers = { X-One = "${ONE}", X-Two = "a ${TWO} ${ONE:-x}" }
        bearer_token_env_var = "NOT_LITERAL"
        """#))
        #expect(everywhere.map(\.literalVariables) == .success(["HOST", "ONE", "TWO"]))
        #expect(try CodexServer.toClaude(name: "s", codex("command = \"${BIN}/run\"")).map(\.literalVariables) == .success(["BIN"]))
        // ${} and an unclosed ${ are plain text.
        #expect(try CodexServer.toClaude(name: "s", codex(#"command = "a${}b${c""#)).map(\.literalVariables) == .success([]))
    }

    @Test func deterministicOrdering() throws {
        let def: JSONValue = ["command": "x", "env": ["Z": "${Z}", "B": "2", "A": "${A}", "M": "${M}", "C": "3"]]
        let first = try CodexServer.fromClaude(def).get()
        #expect(first.map(\.0) == ["command", "env_vars", "env"])
        #expect(first[1].1 == .array([.string("A"), .string("M"), .string("Z")]))
        let text = CodexServerEditor.bodyText(keys: first, crlf: false)
        #expect(text == "command = \"x\"\nenv_vars = [\"A\", \"M\", \"Z\"]\nenv = { B = \"2\", C = \"3\" }\n")
        for _ in 0..<20 {
            let again = try CodexServer.fromClaude(try JSONValue.parse(JSONValue.parse(def.canonicalString).canonicalString)).get()
            #expect(CodexServerEditor.bodyText(keys: again, crlf: false) == text)
        }
        #expect(CodexServer.keyOrder == ["command", "args", "env_vars", "env", "url", "bearer_token_env_var",
                                         "http_headers", "env_http_headers", "oauth", "scopes"])
    }
}

// MARK: - Unsupported

@Suite struct CodexUnsupportedTests {
    @Test func kindOfServer() {
        for type in ["sse", "ws", "websocket", "sdk", "HTTP"] {
            #expect(failure(fromClaude(["type": .string(type), "url": "https://x"])) == "Codex can't connect to this kind of server.")
        }
        // The kind is reported before anything else.
        #expect(failure(fromClaude(["type": "sse", "headersHelper": "x", "url": "${U:-u}"])) == "Codex can't connect to this kind of server.")
    }

    @Test func defaultValues() {
        let reason = "Codex can't fill in a default value for KEY."
        #expect(failure(fromClaude(["command": "x", "env": ["KEY": "${KEY:-1}"]])) == reason)
        #expect(failure(fromClaude(["command": "x", "args": ["--port", "${KEY:-80}"]])) == reason)
        #expect(failure(fromClaude(["command": "${KEY:-node}"])) == reason)
        #expect(failure(fromClaude(["type": "http", "url": "https://${KEY:-x}"])) == reason)
        #expect(failure(fromClaude(["type": "http", "url": "u", "headers": ["Authorization": "Bearer ${KEY:-t}"]])) == reason)
        #expect(failure(fromClaude(["type": "http", "url": "u", "headers": ["X": "${KEY:-}"]])) == reason)
        // Default values outrank other variable problems.
        #expect(failure(fromClaude(["command": "${BIN}", "env": ["A": "x${KEY:-1}"]])) == reason)
    }

    @Test func variablesInsideOtherText() {
        func reason(_ key: String) -> String { "Codex can't fill in \(key) inside other text." }
        #expect(failure(fromClaude(["command": "x", "env": ["PATH": "/bin:${KEY}"]])) == reason("KEY"))
        #expect(failure(fromClaude(["command": "x", "env": ["FOO": "${BAR}"]])) == reason("BAR"))
        #expect(failure(fromClaude(["command": "x", "env": ["A": "${A}${B}"]])) == reason("A"))
        for (header, value) in [("X-Auth", "Token ${KEY}"), ("Authorization", "Basic ${KEY}"), ("Authorization", "bearer ${KEY}"),
                                ("Authorization", "Bearer  ${KEY}"), ("Authorization", "Bearer ${KEY} "), ("X", "${KEY}${OTHER}")] {
            #expect(failure(fromClaude(["type": "http", "url": "u", "headers": [header: .string(value)]])) == reason("KEY"), "\(value)")
        }
    }

    @Test func variablesInCommandOrAddress() {
        func reason(_ key: String) -> String { "Codex can't fill in \(key) in this server's command or address." }
        #expect(failure(fromClaude(["command": "${KEY}/bin/server"])) == reason("KEY"))
        #expect(failure(fromClaude(["command": "x", "args": ["--token", "${KEY}"]])) == reason("KEY"))
        #expect(failure(fromClaude(["type": "http", "url": "https://${KEY}.example.com"])) == reason("KEY"))
        // These outrank variables inside other text.
        #expect(failure(fromClaude(["command": "x", "args": ["${KEY}"], "env": ["A": "a${B}"]])) == reason("KEY"))
    }

    @Test func codexOnlyFolderAndLogin() throws {
        #expect(failure(try toClaude("command = \"x\"\ncwd = \"/tmp\"")) == "Claude can't choose the folder this server runs in.")
        #expect(failure(try toClaude("url = \"u\"\nauth = \"chatgpt\"")) == "This server logs in with ChatGPT, which only Codex can do.")
        // The ChatGPT login outranks everything else.
        #expect(failure(try toClaude("cwd = \"/\"\nauth = \"chatgpt\"\nhttp_headers_helper = \"h\"", name: "bad name"))
            == "This server logs in with ChatGPT, which only Codex can do.")
    }

    @Test func claudeOnlyOptions() {
        let reason = "This server uses an option only Claude understands."
        #expect(failure(fromClaude(["type": "http", "url": "u", "headersHelper": "/bin/headers"])) == reason)
        #expect(failure(fromClaude(["type": "http", "url": "u", "oauth": ["clientId": "c", "authServerMetadataUrl": "https://a"]])) == reason)
        #expect(failure(fromClaude(["command": "x", "somethingNew": true])) == reason)
        // Claude-only options outrank missing settings.
        #expect(failure(fromClaude(["headersHelper": "h"])) == reason)
    }

    @Test(arguments: [
        "command = \"x\"\nhttp_headers_helper = \"h\"",
        "url = \"u\"\nhttp_headers_helper = \"h\"",
        "url = \"u\"\nclient_secret = \"s\"",
        "url = \"u\"\noauth = { client_id = \"c\", client_secret = \"s\" }",
        "url = \"u\"\noauth = { token_endpoint_auth_method = \"none\" }",
        "url = \"u\"\noauth = { authorization_server_issuer = \"https://a\" }",
        "url = \"u\"\nauthorization_server_issuer = \"https://a\"",
        "url = \"u\"\ntoken_endpoint_auth_method = \"none\"",
        "url = \"u\"\nenvironment_id = \"e\"",
        "command = \"x\"\nenvironment_id = \"e\"",
        "command = \"x\"\nenv_vars = [{ name = \"K\", source = \"remote\" }]",
        "command = \"x\"\nenv_vars = [{ name = \"K\", extra = 1 }]",
        "url = \"u\"\noauth = { something_new = 1 }",
        "command = \"x\"\nsomething_new = 1",
        "url = \"u\"\nauth = \"api_key\"",
    ])
    func codexOnlyOptions(_ toml: String) throws {
        #expect(failure(try toClaude(toml)) == "This server uses an option only Codex understands.")
    }

    @Test func names() throws {
        for name in ["x@y", "--zz", "café", "_x", ".x", "a b", "a/b", "mcp:x", ""] {
            #expect(failure(try toClaude("command = \"x\"", name: name)) == "Claude can't use this server's name.", "\(name)")
        }
        // Every other problem outranks the name.
        #expect(failure(try toClaude("command = 5", name: "x@y")) == "This server's settings aren't complete.")

        for name in ["a", "A9", "0x", "my-server", "a.b_c-d", "mcp_servers", "Z.."] { #expect(CodexServer.validClaudeName(name), "\(name)") }
        for name in ["", "-a", ".a", "_a", "a b", "café", "x@y", "a/b", "a\n"] { #expect(!CodexServer.validClaudeName(name), "\(name)") }
    }

    @Test(arguments: [
        // stdio without a string command
        #"{"args": ["x"]}"#, #"{"command": 5}"#, #"{"type": "stdio", "url": "https://x"}"#, #"{}"#,
        // url server without a string url
        #"{"type": "http"}"#, #"{"type": "http", "url": ["u"]}"#,
        // both
        #"{"command": "x", "url": "https://x"}"#, #"{"type": "http", "url": "u", "command": "x"}"#,
        // wrong types
        #"{"command": "x", "args": "a b"}"#, #"{"command": "x", "args": [1]}"#, #"{"command": "x", "env": ["A"]}"#,
        #"{"command": "x", "env": {"A": 1}}"#, #"{"type": "http", "url": "u", "headers": {"A": true}}"#,
        #"{"type": "http", "url": "u", "headers": []}"#, #"{"type": "http", "url": "u", "oauth": {"callbackPort": "3118"}}"#,
        #"{"type": "http", "url": "u", "oauth": {"clientId": 1}}"#, #"{"type": "http", "url": "u", "oauth": {"scopes": [1]}}"#,
        #"{"type": "http", "url": "u", "oauth": {"scopes": "read"}}"#, #"{"type": "http", "url": "u", "oauth": true}"#,
        #"{"type": 1, "command": "x"}"#, #"["command"]"#, #""x""#,
        // two headers that differ only in case
        #"{"type": "http", "url": "u", "headers": {"X-A": "1", "x-a": "2"}}"#,
    ])
    func incompleteClaude(_ json: String) throws {
        #expect(failure(fromClaude(try JSONValue.parse(json))) == "This server's settings aren't complete.")
    }

    @Test(arguments: [
        "args = [\"x\"]", "", "command = 5", "url = 5", "command = \"x\"\nurl = \"u\"",
        "command = \"x\"\nbearer_token_env_var = \"T\"", "url = \"u\"\nenv_vars = [\"T\"]", "url = \"u\"\nargs = [\"a\"]",
        "command = \"x\"\nargs = \"a\"", "command = \"x\"\nargs = [1]", "command = \"x\"\nenv = { A = 1 }",
        "command = \"x\"\nenv = \"A=1\"", "command = \"x\"\nenv_vars = \"A\"", "command = \"x\"\nenv_vars = [1]",
        "command = \"x\"\nenv_vars = [\"\"]", "command = \"x\"\nenv_vars = [{ source = \"local\" }]",
        "command = \"x\"\nenv_vars = [{ name = \"A\", source = 1 }]",
        "command = \"x\"\nenv_vars = [\"A\"]\nenv = { A = \"literal\" }",
        "url = \"u\"\nbearer_token_env_var = 5", "url = \"u\"\nbearer_token_env_var = \"\"",
        "url = \"u\"\nhttp_headers = { A = 1 }", "url = \"u\"\nenv_http_headers = { A = 1 }",
        "url = \"u\"\nenv_http_headers = { A = \"\" }",
        "url = \"u\"\nbearer_token_env_var = \"T\"\nhttp_headers = { authorization = \"x\" }",
        "url = \"u\"\nhttp_headers = { A = \"1\" }\nenv_http_headers = { a = \"V\" }",
        "url = \"u\"\noauth = { callback_port = \"3118\" }", "url = \"u\"\noauth = { client_id = 1 }", "url = \"u\"\noauth = 1",
        "url = \"u\"\nscopes = \"read\"", "url = \"u\"\nscopes = [1]",
    ])
    func incompleteCodex(_ toml: String) throws {
        #expect(failure(try toClaude(toml)) == "This server's settings aren't complete.")
    }

    @Test func codexRanks() throws {
        // Folder outranks Codex-only options, which outrank missing settings.
        #expect(failure(try toClaude("cwd = \"/\"\nhttp_headers_helper = \"h\"")) == "Claude can't choose the folder this server runs in.")
        #expect(failure(try toClaude("http_headers_helper = \"h\"")) == "This server uses an option only Codex understands.")
    }
}

// MARK: - Comparing and small questions

@Suite struct CodexComparisonTests {
    static let samples: [JSONValue] = [
        ["command": "npx", "args": ["-y", "x"], "env": ["K": "${K}", "B": "2"]],
        ["type": "stdio", "command": "x", "args": []],
        ["type": "streamable-http", "url": "https://x", "headers": ["authorization": "Bearer ${T}", "X": "${X}", "Y": "y"]],
        ["type": "http", "url": "https://x", "oauth": ["clientId": "c", "callbackPort": 1, "scopes": ["a", "b"]], "timeout": 5],
        ["command": "x", "env": [:], "displayName": "X", "alwaysLoad": true, "tools": ["a"]],
    ]

    @Test(arguments: samples) func comparedIsIdempotent(_ def: JSONValue) throws {
        let once = try CodexServer.compared(def).get()
        #expect(CodexServer.compared(once) == .success(once))
    }

    @Test func comparedNormalisesSpellings() {
        #expect(CodexServer.compared(["type": "stdio", "command": "x", "args": [], "env": [:]]) == .success(["command": "x"]))
        #expect(CodexServer.compared(["type": "streamable-http", "url": "u", "headers": ["AUTHORIZATION": "Bearer ${T}"]])
            == .success(["type": "http", "url": "u", "headers": ["Authorization": "Bearer ${T}"]]))
        #expect(CodexServer.compared(["type": "sse", "url": "u"]) == .failure(.kind))
    }

    @Test func ignoredKeysDontAffectComparing() throws {
        let plain: JSONValue = ["type": "http", "url": "u", "oauth": ["clientId": "c"]]
        let decorated: JSONValue = ["type": "http", "url": "u", "oauth": ["clientId": "c"],
                                    "timeout": 30000, "tools": ["*"], "alwaysLoad": true, "displayName": "Pretty"]
        #expect(CodexServer.compared(decorated) == CodexServer.compared(plain))
        // Default values in ignored keys don't matter either.
        #expect(CodexServer.compared(["command": "x", "displayName": "${A:-b}"]) == .success(["command": "x"]))

        let codexPlain = try toClaude("url = \"u\"\noauth = { client_id = \"c\" }")
        let codexDecorated = try toClaude(#"""
        url = "u"
        oauth = { client_id = "c", callback_url = "http://localhost:1/cb" }
        oauth_resource = "https://r"
        startup_timeout_sec = 20
        startup_timeout_ms = 20000
        tool_timeout_sec = 60
        enabled = false
        required = true
        startup_readiness = "lazy"
        enabled_tools = ["a"]
        disabled_tools = ["b"]
        tools = { a = { approval_mode = "approve" } }
        default_tools_approval_mode = "prompt"
        approval_mode = "never"
        """#)
        #expect(codexDecorated == codexPlain)
        #expect(codexPlain == .success(["type": "http", "url": "u", "oauth": ["clientId": "c"]]))
    }

    @Test func disabledServersStillTranslate() throws {
        let table = try codex("command = \"x\"\nenabled = false")
        #expect(CodexServer.toClaude(name: "s", table).map(\.def) == .success(["command": "x"]))
        #expect(!CodexServer.isEnabled(table))
        #expect(CodexServer.isEnabled(try codex("command = \"x\"")))
        #expect(CodexServer.isEnabled(try codex("command = \"x\"\nenabled = true")))
    }

    @Test func chatGPTAppServers() throws {
        #expect(CodexServer.isChatGPTAppServer(try codex(#"command = "/Applications/ChatGPT.app/Contents/Resources/x""#)))
        #expect(CodexServer.isChatGPTAppServer(try codex("command = \"x\"\nenv = { CODEX_HOME = \"/tmp/h\" }")))
        #expect(CodexServer.isChatGPTAppServer(try codex("command = \"x\"\nenv_vars = [\"CODEX_HOME\"]")))
        #expect(CodexServer.isChatGPTAppServer(try codex("command = \"x\"\nenv_vars = [{ name = \"CODEX_HOME\" }]")))
        let sub = try TOMLDocument(data: Data("[mcp_servers.s]\ncommand = \"x\"\n[mcp_servers.s.env]\nCODEX_HOME = \"/h\"\n".utf8))
        guard case .standard(let span)? = CodexServers(sub).entries["s"] else {
            Issue.record("server s missing")
            return
        }
        #expect(CodexServer.isChatGPTAppServer(span.value))
        #expect(!CodexServer.isChatGPTAppServer(try codex("command = \"npx\"\nenv = { HOME = \"/h\" }\nenv_vars = [\"PATH\"]")))
        #expect(!CodexServer.isChatGPTAppServer(try codex("url = \"https://chatgpt.app/x\"")))
    }

    @Test func neededKeys() throws {
        #expect(CodexServer.neededKeys(try codex(#"""
        command = "x"
        env_vars = ["B", { name = "A", source = "local" }, "B", { name = "R", source = "remote" }]
        env = { LITERAL = "not needed" }
        """#)) == ["A", "B", "R"])
        #expect(CodexServer.neededKeys(try codex(#"""
        url = "u"
        bearer_token_env_var = "TOKEN"
        env_http_headers = { X-One = "ONE", X-Two = "TOKEN" }
        http_headers = { X-Plain = "PLAIN" }
        """#)) == ["ONE", "TOKEN"])
        #expect(CodexServer.neededKeys(try codex("command = \"x\"")) == [])
    }

    @Test func keptKeys() throws {
        let old = try codex(#"""
        url = "u"
        oauth = { client_id = "c", callback_url = "http://localhost:9/cb" }
        tool_timeout_sec = 60
        enabled = false
        default_tools_approval_mode = "prompt"
        startup_timeout_sec = 20
        """#)
        let kept = CodexServer.keptCodexKeys(old)
        #expect(kept.map(\.0) == ["default_tools_approval_mode", "enabled", "startup_timeout_sec", "tool_timeout_sec"])
        #expect(kept.map(\.1) == [.string("prompt"), .bool(false), .integer(20), .integer(60)])

        // Replacing with a translated Claude definition carries them over, and oauth.callback_url too.
        let newKeys = try CodexServer.fromClaude(["type": "http", "url": "u2", "oauth": ["clientId": "c2", "scopes": ["s"]]]).get()
        let merged = CodexServer.withKeptKeys(newKeys, from: old)
        #expect(merged.map(\.0) == ["url", "oauth", "scopes", "default_tools_approval_mode", "enabled", "startup_timeout_sec", "tool_timeout_sec"])
        #expect(merged[1].1 == .table(["client_id": .string("c2"), "callback_url": .string("http://localhost:9/cb")]))

        // No oauth in the new definition: callback_url gets its own oauth table in keyOrder position.
        let noOAuth = CodexServer.withKeptKeys(try CodexServer.fromClaude(["type": "http", "url": "u2", "oauth": ["scopes": ["s"]]]).get(), from: old)
        #expect(noOAuth.map(\.0).prefix(3) == ["url", "oauth", "scopes"])
        #expect(noOAuth[1].1 == .table(["callback_url": .string("http://localhost:9/cb")]))

        // A stdio replacement doesn't get oauth; comparing is unaffected by the kept keys.
        let stdio = CodexServer.withKeptKeys(try CodexServer.fromClaude(["command": "x"]).get(), from: old)
        #expect(stdio.map(\.0) == ["command", "default_tools_approval_mode", "enabled", "startup_timeout_sec", "tool_timeout_sec"])
        let table = Dictionary(merged, uniquingKeysWith: { a, _ in a })
        #expect(CodexServer.toClaude(name: "s", table).map(\.def)
            == .success(["type": "http", "url": "u2", "oauth": ["clientId": "c2", "scopes": ["s"]]]))
    }
}

import Foundation

// Translation between a Codex `[mcp_servers.<name>]` table and a Claude Code server definition (JSON).
//
// The two tools express the same things differently. The biggest difference is environment
// variables: Claude Code expands `${NAME}` (and `${NAME:-default}`) in command, args, env, url and
// headers, while Codex never expands anything and instead has dedicated keys that name variables
// (`env_vars`, `bearer_token_env_var`, `env_http_headers`). Only the forms that mean exactly the
// same thing on both sides are translated; everything else is reported as unsupported with a
// user-facing reason.

public struct CodexUnsupported: Error, Equatable, Sendable {
    public var reason: String
    public init(reason: String) { self.reason = reason }

    public static let kind = CodexUnsupported(reason: "Codex can't connect to this kind of server.")
    public static let folder = CodexUnsupported(reason: "Claude can't choose the folder this server runs in.")
    public static let chatGPTLogin = CodexUnsupported(reason: "This server logs in with ChatGPT, which only Codex can do.")
    public static let claudeOnly = CodexUnsupported(reason: "This server uses an option only Claude understands.")
    public static let codexOnly = CodexUnsupported(reason: "This server uses an option only Codex understands.")
    public static let name = CodexUnsupported(reason: "Claude can't use this server's name.")
    public static let incomplete = CodexUnsupported(reason: "This server's settings aren't complete.")
    public static func defaultValue(_ key: String) -> CodexUnsupported {
        CodexUnsupported(reason: "Codex can't fill in a default value for \(key).")
    }
    public static func insideText(_ key: String) -> CodexUnsupported {
        CodexUnsupported(reason: "Codex can't fill in \(key) inside other text.")
    }
    public static func commandOrAddress(_ key: String) -> CodexUnsupported {
        CodexUnsupported(reason: "Codex can't fill in \(key) in this server's command or address.")
    }
}

public struct CodexToClaude: Equatable, Sendable {
    public var def: JSONValue
    /// `${NAME}`s that Codex sends exactly as written but Claude would expand, found in command,
    /// args, url, http_headers and env values. Sorted, unique.
    public var literalVariables: [String]
    public init(def: JSONValue, literalVariables: [String]) {
        self.def = def
        self.literalVariables = literalVariables
    }
}

public enum CodexServer {
    /// Codex keys in the order `fromClaude` writes them.
    public static let keyOrder = ["command", "args", "env_vars", "env", "url", "bearer_token_env_var",
                                  "http_headers", "env_http_headers", "oauth", "scopes"]

    static let ignoredClaudeKeys: Set<String> = ["timeout", "tools", "alwaysLoad", "displayName"]
    static let ignoredCodexKeys: Set<String> = ["startup_timeout_sec", "startup_timeout_ms", "tool_timeout_sec",
                                                "enabled", "required", "startup_readiness", "enabled_tools",
                                                "disabled_tools", "tools", "oauth_resource"]
    static let codexStdioKeys: Set<String> = ["command", "args", "env", "env_vars"]
    static let codexHTTPKeys: Set<String> = ["url", "bearer_token_env_var", "http_headers", "env_http_headers", "oauth", "scopes"]

    /// Codex keys that don't take part in comparisons (and are carried over on replace).
    static func isIgnoredCodexKey(_ key: String) -> Bool {
        ignoredCodexKeys.contains(key) || key.hasSuffix("approval_mode")
    }

    // MARK: Claude → Codex

    public static func fromClaude(_ def: JSONValue) -> Result<[(String, TOMLValue)], CodexUnsupported> {
        guard case .object(let obj) = def else { return .failure(.incomplete) }
        // When several things are wrong, the most fundamental one is reported (lowest rank).
        var problems = Problems()
        let isHTTP: Bool
        switch obj["type"] {
        case nil, .string("stdio")?: isHTTP = false
        case .string("http")?, .string("streamable-http")?: isHTTP = true
        case .string?: return .failure(.kind)  // sse, ws, anything else
        default: return .failure(.incomplete)
        }

        for key in obj.keys.sorted() where key != "type" && !ignoredClaudeKeys.contains(key) {
            switch key {
            case "command", "args", "env": if isHTTP { problems.add(2, .incomplete) }
            case "url", "headers", "oauth": if !isHTTP { problems.add(2, .incomplete) }
            default: problems.add(1, .claudeOnly)  // headersHelper and anything unknown
            }
            // `${KEY:-default}` anywhere can't be expressed in Codex.
            for string in strings(in: obj[key]!) {
                for ref in references(in: string) where ref.hasDefault { problems.add(3, .defaultValue(ref.name)) }
            }
        }

        // `${KEY}` in a command, argument or address: Codex would pass it on literally.
        func checkNoReferences(_ s: String) {
            if let ref = references(in: s).first(where: { !$0.hasDefault }) { problems.add(4, .commandOrAddress(ref.name)) }
        }
        /// A value that mentions variables but isn't one of the exact forms Codex can express.
        func checkInsideText(_ refs: [VariableReference]) {
            if let ref = refs.first(where: { !$0.hasDefault }) { problems.add(5, .insideText(ref.name)) }
        }

        var out: [(String, TOMLValue)] = []
        if !isHTTP {
            guard case .string(let command)? = obj["command"] else { return .failure(problems.best(or: .incomplete, rank: 2)) }
            checkNoReferences(command)
            out.append(("command", .string(command)))

            var args: [TOMLValue] = []
            switch obj["args"] {
            case nil: break
            case .array(let items)?:
                for item in items {
                    guard case .string(let s) = item else { problems.add(2, .incomplete); continue }
                    checkNoReferences(s)
                    args.append(.string(s))
                }
            default: problems.add(2, .incomplete)
            }
            if !args.isEmpty { out.append(("args", .array(args))) }

            var envVars: [String] = []
            var env: [String: TOMLValue] = [:]
            switch obj["env"] {
            case nil: break
            case .object(let entries)?:
                for key in entries.keys.sorted() {
                    guard case .string(let value) = entries[key]! else { problems.add(2, .incomplete); continue }
                    let refs = references(in: value)
                    if refs.isEmpty {
                        env[key] = .string(value)
                    } else if refs.count == 1, refs[0].isWholeValue, !refs[0].hasDefault, refs[0].name == key {
                        envVars.append(key)  // K = "${K}": pass the variable through
                    } else {
                        checkInsideText(refs)  // includes FOO = "${BAR}"
                    }
                }
            default: problems.add(2, .incomplete)
            }
            if !envVars.isEmpty { out.append(("env_vars", .array(envVars.sorted().map(TOMLValue.string)))) }
            if !env.isEmpty { out.append(("env", .table(env))) }
        } else {
            guard case .string(let url)? = obj["url"] else { return .failure(problems.best(or: .incomplete, rank: 2)) }
            checkNoReferences(url)
            out.append(("url", .string(url)))

            var bearer: String?
            var plain: [String: TOMLValue] = [:]
            var fromEnv: [String: TOMLValue] = [:]
            switch obj["headers"] {
            case nil: break
            case .object(let headers)?:
                if Set(headers.keys.map { $0.lowercased() }).count != headers.count { problems.add(2, .incomplete) }
                for name in headers.keys.sorted() {
                    guard case .string(let value) = headers[name]! else { problems.add(2, .incomplete); continue }
                    let refs = references(in: value)
                    if refs.isEmpty {
                        plain[name] = .string(value)
                    } else if name.lowercased() == "authorization", refs.count == 1, !refs[0].hasDefault,
                              value == "Bearer ${\(refs[0].name)}" {
                        bearer = refs[0].name
                    } else if refs.count == 1, refs[0].isWholeValue, !refs[0].hasDefault {
                        fromEnv[name] = .string(refs[0].name)
                    } else {
                        checkInsideText(refs)
                    }
                }
            default: problems.add(2, .incomplete)
            }
            if let bearer { out.append(("bearer_token_env_var", .string(bearer))) }
            if !plain.isEmpty { out.append(("http_headers", .table(plain))) }
            if !fromEnv.isEmpty { out.append(("env_http_headers", .table(fromEnv))) }

            var oauth: [String: TOMLValue] = [:]
            var scopes: [TOMLValue] = []
            switch obj["oauth"] {
            case nil: break
            case .object(let o)?:
                for key in o.keys.sorted() {
                    switch (key, o[key]!) {
                    case ("clientId", .string(let id)): oauth["client_id"] = .string(id)
                    case ("callbackPort", .int(let port)): oauth["callback_port"] = .integer(port)
                    case ("scopes", .array(let items)):
                        for item in items {
                            if case .string(let s) = item { scopes.append(.string(s)) } else { problems.add(2, .incomplete) }
                        }
                    case ("clientId", _), ("callbackPort", _), ("scopes", _): problems.add(2, .incomplete)
                    default: problems.add(1, .claudeOnly)
                    }
                }
            default: problems.add(2, .incomplete)
            }
            if !oauth.isEmpty { out.append(("oauth", .table(oauth))) }
            if !scopes.isEmpty { out.append(("scopes", .array(scopes))) }
        }
        if let problem = problems.best { return .failure(problem) }
        return .success(out)
    }

    // MARK: Codex → Claude

    public static func toClaude(name: String, _ table: [String: TOMLValue]) -> Result<CodexToClaude, CodexUnsupported> {
        var problems = Problems()
        if !validClaudeName(name) { problems.add(4, .name) }
        if let auth = table["auth"] {
            problems.add(auth == .string("chatgpt") ? 0 : 2, auth == .string("chatgpt") ? .chatGPTLogin : .codexOnly)
        }
        if table["cwd"] != nil { problems.add(1, .folder) }
        for key in table.keys where !isIgnoredCodexKey(key) && key != "auth" && key != "cwd"
            && !codexStdioKeys.contains(key) && !codexHTTPKeys.contains(key) {
            // http_headers_helper, environment_id, client_secret, … and anything unknown.
            problems.add(2, .codexOnly)
        }
        let hasCommand = table["command"] != nil, hasURL = table["url"] != nil
        guard hasCommand != hasURL else { return .failure(problems.best(or: .incomplete, rank: 3)) }
        let otherTransportKeys = hasURL ? codexStdioKeys : codexHTTPKeys
        if table.keys.contains(where: otherTransportKeys.contains) { problems.add(3, .incomplete) }

        var def: [String: JSONValue] = [:]
        var literal: Set<String> = []
        func noteLiteral(_ s: String) { for ref in references(in: s) { literal.insert(ref.name) } }

        if hasCommand {
            guard case .string(let command)? = table["command"] else { return .failure(problems.best(or: .incomplete, rank: 3)) }
            def["command"] = .string(command)
            noteLiteral(command)
            switch table["args"] {
            case nil: break
            case .array(let items)?:
                var args: [JSONValue] = []
                for item in items {
                    guard case .string(let s) = item else { problems.add(3, .incomplete); continue }
                    noteLiteral(s)
                    args.append(.string(s))
                }
                if !args.isEmpty { def["args"] = .array(args) }
            default: problems.add(3, .incomplete)
            }

            // `env` may be an inline table or an [mcp_servers.x.env] sub-table: both arrive as a table.
            var env: [String: JSONValue] = [:]
            switch table["env"] {
            case nil: break
            case .table(let entries)?:
                for (key, value) in entries {
                    guard case .string(let s) = value else { problems.add(3, .incomplete); continue }
                    noteLiteral(s)
                    env[key] = .string(s)
                }
            default: problems.add(3, .incomplete)
            }
            var passedThrough: Set<String> = []
            switch table["env_vars"] {
            case nil: break
            case .array(let items)?:
                for item in items {
                    guard let variable = envVarName(item, &problems) else { continue }
                    guard validVariableName(variable) else { problems.add(3, .incomplete); continue }
                    if passedThrough.insert(variable).inserted {
                        if env[variable] != nil { problems.add(3, .incomplete) }  // both a literal and a pass-through
                        env[variable] = .string("${\(variable)}")
                    }
                }
            default: problems.add(3, .incomplete)
            }
            if !env.isEmpty { def["env"] = .object(env) }
        } else {
            guard case .string(let url)? = table["url"] else { return .failure(problems.best(or: .incomplete, rank: 3)) }
            def["type"] = "http"
            def["url"] = .string(url)
            noteLiteral(url)

            var headers: [String: JSONValue] = [:]
            var lowercased: Set<String> = []
            func addHeader(_ name: String, _ value: String) {
                if lowercased.insert(name.lowercased()).inserted { headers[name] = .string(value) } else { problems.add(3, .incomplete) }
            }
            switch table["http_headers"] {
            case nil: break
            case .table(let entries)?:
                for key in entries.keys.sorted() {
                    guard case .string(let value) = entries[key]! else { problems.add(3, .incomplete); continue }
                    noteLiteral(value)
                    addHeader(key, value)
                }
            default: problems.add(3, .incomplete)
            }
            switch table["env_http_headers"] {
            case nil: break
            case .table(let entries)?:
                for key in entries.keys.sorted() {
                    guard case .string(let variable) = entries[key]!, validVariableName(variable) else {
                        problems.add(3, .incomplete)
                        continue
                    }
                    addHeader(key, "${\(variable)}")
                }
            default: problems.add(3, .incomplete)
            }
            switch table["bearer_token_env_var"] {
            case nil: break
            case .string(let variable)? where validVariableName(variable): addHeader("Authorization", "Bearer ${\(variable)}")
            default: problems.add(3, .incomplete)
            }
            if !headers.isEmpty { def["headers"] = .object(headers) }

            var oauth: [String: JSONValue] = [:]
            switch table["oauth"] {
            case nil: break
            case .table(let o)?:
                for key in o.keys.sorted() {
                    switch (key, o[key]!) {
                    case ("client_id", .string(let id)): oauth["clientId"] = .string(id)
                    case ("callback_port", .integer(let port)): oauth["callbackPort"] = .int(port)
                    case ("callback_url", _): break  // ignored when comparing
                    case ("client_id", _), ("callback_port", _): problems.add(3, .incomplete)
                    default: problems.add(2, .codexOnly)  // client_secret, token_endpoint_auth_method, …
                    }
                }
            default: problems.add(3, .incomplete)
            }
            switch table["scopes"] {
            case nil: break
            case .array(let items)?:
                var scopes: [JSONValue] = []
                for item in items {
                    if case .string(let s) = item { scopes.append(.string(s)) } else { problems.add(3, .incomplete) }
                }
                if !scopes.isEmpty { oauth["scopes"] = .array(scopes) }
            default: problems.add(3, .incomplete)
            }
            if !oauth.isEmpty { def["oauth"] = .object(oauth) }
        }
        if let problem = problems.best { return .failure(problem) }
        return .success(CodexToClaude(def: .object(def), literalVariables: literal.sorted()))
    }

    /// An `env_vars` entry: "NAME" or { name = "NAME", source = "local" }.
    private static func envVarName(_ item: TOMLValue, _ problems: inout Problems) -> String? {
        switch item {
        case .string(let s): return s
        case .table(let t):
            if t.keys.contains(where: { $0 != "name" && $0 != "source" }) { problems.add(2, .codexOnly) }
            switch t["source"] {
            case nil, .string("local")?: break
            case .string?: problems.add(2, .codexOnly)  // "remote": the value comes from elsewhere
            default: problems.add(3, .incomplete)
            }
            guard case .string(let name)? = t["name"] else { problems.add(3, .incomplete); return nil }
            return name
        default:
            problems.add(3, .incomplete)
            return nil
        }
    }

    // MARK: Comparing

    /// The form both sides are compared in: fromClaude, then toClaude. Drops ignored keys and
    /// normalises spellings (`streamable-http` → `http`, `authorization` → `Authorization` for
    /// bearer tokens, explicit `"type": "stdio"` → no type).
    public static func compared(_ def: JSONValue) -> Result<JSONValue, CodexUnsupported> {
        fromClaude(def).flatMap { keys in
            toClaude(name: "server", Dictionary(keys, uniquingKeysWith: { first, _ in first })).map(\.def)
        }
    }

    // MARK: Small questions about a Codex table

    /// The ChatGPT desktop app's own server (a command inside an .app bundle, or one that points
    /// Codex at its own home folder). The app treats these as Codex's, not the user's.
    public static func isChatGPTAppServer(_ table: [String: TOMLValue]) -> Bool {
        if case .string(let command)? = table["command"], command.contains(".app/") { return true }
        if case .table(let env)? = table["env"], env["CODEX_HOME"] != nil { return true }
        if case .array(let items)? = table["env_vars"] {
            return items.contains { item in
                item == .string("CODEX_HOME") || item.tableValue?["name"] == .string("CODEX_HOME")
            }
        }
        return false
    }

    public static func isEnabled(_ table: [String: TOMLValue]) -> Bool {
        table["enabled"] != .bool(false)
    }

    /// Names of the environment variables the server reads (never their values): env_vars entries,
    /// bearer_token_env_var and env_http_headers values. Sorted, unique.
    public static func neededKeys(_ table: [String: TOMLValue]) -> [String] {
        var names: Set<String> = []
        for item in table["env_vars"]?.arrayValue ?? [] {
            if let s = item.stringValue ?? item.tableValue?["name"]?.stringValue { names.insert(s) }
        }
        if let bearer = table["bearer_token_env_var"]?.stringValue { names.insert(bearer) }
        for value in (table["env_http_headers"]?.tableValue ?? [:]).values {
            if let s = value.stringValue { names.insert(s) }
        }
        return names.sorted()
    }

    /// The top-level keys that are ignored when comparing, sorted by key: settings that only
    /// Codex has, to carry over when a server is replaced with a translated Claude definition.
    public static func keptCodexKeys(_ table: [String: TOMLValue]) -> [(String, TOMLValue)] {
        table.keys.filter(isIgnoredCodexKey).sorted().map { ($0, table[$0]!) }
    }

    /// `newKeys` (from `fromClaude`) plus the Codex-only settings of the server being replaced:
    /// `keptCodexKeys(old)` appended (unless already present), and `oauth.callback_url` merged back
    /// into `oauth` for a URL server.
    public static func withKeptKeys(_ newKeys: [(String, TOMLValue)], from old: [String: TOMLValue]) -> [(String, TOMLValue)] {
        var keys = newKeys
        if let callbackURL = old["oauth"]?.tableValue?["callback_url"], keys.contains(where: { $0.0 == "url" }) {
            if let index = keys.firstIndex(where: { $0.0 == "oauth" }) {
                var oauth = keys[index].1.tableValue ?? [:]
                oauth["callback_url"] = callbackURL
                keys[index].1 = .table(oauth)
            } else {
                let position = keyOrder.firstIndex(of: "oauth")!
                let index = keys.firstIndex { (keyOrder.firstIndex(of: $0.0) ?? keyOrder.count) > position } ?? keys.count
                keys.insert(("oauth", .table(["callback_url": callbackURL])), at: index)
            }
        }
        for kept in keptCodexKeys(old) where !keys.contains(where: { $0.0 == kept.0 }) {
            keys.append(kept)
        }
        return keys
    }

    /// ^[A-Za-z0-9][A-Za-z0-9._-]*$
    public static func validClaudeName(_ name: String) -> Bool {
        func alphanumeric(_ c: UInt8) -> Bool { (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
        let bytes = Array(name.utf8)
        guard let first = bytes.first, alphanumeric(first) else { return false }
        return bytes.allSatisfy { alphanumeric($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D }
    }

    // MARK: Variable references

    struct VariableReference: Equatable {
        var name: String
        var hasDefault: Bool
        var isWholeValue: Bool
    }

    /// `${…}` references as Claude Code expands them: `${` then one or more characters other than
    /// `}`, then `}`. `${NAME:-default}` splits at the first `:-`. Text that doesn't form a
    /// reference (`${}`, an unclosed `${`) is plain text on both sides.
    static func references(in s: String) -> [VariableReference] {
        var result: [VariableReference] = []
        var index = s.startIndex
        while let open = s[index...].range(of: "${") {
            guard let close = s[open.upperBound...].firstIndex(of: "}") else { break }
            let inner = s[open.upperBound..<close]
            if inner.isEmpty { index = open.upperBound; continue }
            let split = inner.range(of: ":-")
            result.append(VariableReference(
                name: String(split.map { inner[..<$0.lowerBound] } ?? inner),
                hasDefault: split != nil,
                isWholeValue: open.lowerBound == s.startIndex && s.index(after: close) == s.endIndex))
            index = s.index(after: close)
        }
        return result
    }

    /// A name that round-trips through `${NAME}`.
    static func validVariableName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("}") && !name.contains(":-") && !name.contains("${")
    }

    /// Every string inside a JSON value, in a fixed order (object keys sorted).
    static func strings(in value: JSONValue) -> [String] {
        switch value {
        case .string(let s): return [s]
        case .array(let items): return items.flatMap(strings)
        case .object(let o): return o.keys.sorted().flatMap { strings(in: o[$0]!) }
        default: return []
        }
    }
}

/// Collects problems and keeps the most important one: the lowest rank wins, and among equal
/// ranks the first one found (keys are visited in sorted order, so this is deterministic).
///
/// Claude → Codex ranks: 0 kind of server, 1 Claude-only option, 2 incomplete, 3 default value,
/// 4 variable in command/address, 5 variable inside other text.
/// Codex → Claude ranks: 0 ChatGPT login, 1 cwd, 2 Codex-only option, 3 incomplete, 4 name.
private struct Problems {
    private var current: (rank: Int, problem: CodexUnsupported)?
    var best: CodexUnsupported? { current?.problem }

    mutating func add(_ rank: Int, _ problem: CodexUnsupported) {
        if current == nil || rank < current!.rank { current = (rank, problem) }
    }

    func best(or fallback: CodexUnsupported, rank: Int) -> CodexUnsupported {
        if let current, current.rank <= rank { return current.problem }
        return fallback
    }
}

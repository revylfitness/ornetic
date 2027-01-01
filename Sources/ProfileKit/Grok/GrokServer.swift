import Foundation

// Translation between a Grok Build `[mcp_servers.<name>]` table (`config.toml`) and a Claude Code
// server definition (JSON). Grok Build natively expands `${VAR}` and `${VAR:-default}` in command,
// args, url, env, and headers, and supports stdio, Streamable HTTP, and SSE transports.

public struct GrokUnsupported: Error, Equatable, Sendable {
    public var reason: String
    public init(reason: String) { self.reason = reason }

    public static let kind = GrokUnsupported(reason: "Grok Build can't connect to this kind of server.")
    public static let folder = GrokUnsupported(reason: "Claude can't choose the folder this server runs in.")
    public static let claudeOnly = GrokUnsupported(reason: "This server uses an option only Claude understands.")
    public static let grokOnly = GrokUnsupported(reason: "This server uses an option only Grok Build understands.")
    public static let name = GrokUnsupported(reason: "This server's name can't be shared between Claude and Grok Build.")
    public static let incomplete = GrokUnsupported(reason: "This server's settings aren't complete.")
}

/// What a Grok Build server is, beyond its compared (Claude) form. Never holds a value.
public struct GrokServerFacts: Sendable, Equatable {
    /// `enabled = false`: still counts as present ("Turned off in Grok Build").
    public var enabled: Bool = true
    /// Why Claude can't use this server as Grok Build has it (or a form Ornetic can't change safely).
    public var unsupported: String?
    public init(enabled: Bool = true, unsupported: String? = nil) {
        self.enabled = enabled
        self.unsupported = unsupported
    }
}

/// Read-only view of `[compat.*]` in a Grok Build account's `config.toml`.
/// Every key defaults to `true` in Grok Build when omitted.
public struct GrokCompat: Sendable, Equatable {
    public struct Harness: Sendable, Equatable {
        public var agents: Bool
        public var hooks: Bool
        public var mcps: Bool
        public var rules: Bool
        public var skills: Bool
        public init(agents: Bool = true, hooks: Bool = true, mcps: Bool = true, rules: Bool = true, skills: Bool = true) {
            self.agents = agents; self.hooks = hooks; self.mcps = mcps; self.rules = rules; self.skills = skills
        }
        public var anyOn: Bool { agents || hooks || mcps || rules || skills }
    }
    public struct CodexHarness: Sendable, Equatable {
        public var hooks: Bool
        public var skills: Bool
        public init(hooks: Bool = true, skills: Bool = true) {
            self.hooks = hooks; self.skills = skills
        }
        public var anyOn: Bool { hooks || skills }
    }

    public var claude: Harness
    public var cursor: Harness
    public var codex: CodexHarness

    public init(claude: Harness = .init(), cursor: Harness = .init(), codex: CodexHarness = .init()) {
        self.claude = claude; self.cursor = cursor; self.codex = codex
    }

    public static func read(from doc: TOMLDocument) -> GrokCompat {
        let compat = doc.root["compat"]?.tableValue ?? [:]
        func harness(_ name: String) -> Harness {
            let t = compat[name]?.tableValue ?? [:]
            return Harness(
                agents: t["agents"]?.boolValue ?? true,
                hooks: t["hooks"]?.boolValue ?? true,
                mcps: t["mcps"]?.boolValue ?? true,
                rules: t["rules"]?.boolValue ?? true,
                skills: t["skills"]?.boolValue ?? true)
        }
        let codexTable = compat["codex"]?.tableValue ?? [:]
        let codex = CodexHarness(
            hooks: codexTable["hooks"]?.boolValue ?? true,
            skills: codexTable["skills"]?.boolValue ?? true)
        return GrokCompat(claude: harness("claude"), cursor: harness("cursor"), codex: codex)
    }

    public var inheritsAny: Bool { claude.anyOn || cursor.anyOn || codex.anyOn }
}

/// A Grok Build server that can't be compared with Claude's form.
public enum GrokPlaceholder {
    public static let reasonKey = "x-grok-unsupported"
    public static let textKey = "x-grok-span"
    public static func make(reason: String, textHash: String) -> JSONValue {
        .object([reasonKey: .string(reason), textKey: .string(textHash)])
    }
    public static func reason(_ def: JSONValue) -> String? { def.objectValue?[reasonKey]?.stringValue }
    public static func isPlaceholder(_ def: JSONValue) -> Bool { reason(def) != nil }
}

public enum GrokServer {
    public static let keyOrder = ["type", "command", "args", "env", "url", "headers", "oauth_client_id", "oauth_scopes"]

    static let ignoredClaudeKeys: Set<String> = ["timeout", "tools", "alwaysLoad", "displayName"]
    static let ignoredGrokKeys: Set<String> = [
        "enabled", "startup_timeout_sec", "tool_timeout_sec", "tool_timeouts", "expose_image_base64", "setup",
    ]
    static let grokStdioKeys: Set<String> = ["command", "args", "env"]
    static let grokRemoteKeys: Set<String> = ["url", "headers", "oauth_client_id", "oauth_scopes"]

    /// Grok Build catalog admission rule: `[A-Za-z_][A-Za-z0-9_-]*`, no `__`, no trailing `_`.
    public static func validName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard let first = bytes.first else { return false }
        func isAlpha(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
        func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
        guard isAlpha(first) || first == 0x5F else { return false }
        guard bytes.allSatisfy({ isAlpha($0) || isDigit($0) || $0 == 0x5F || $0 == 0x2D }) else { return false }
        guard !name.hasSuffix("_"), !name.contains("__") else { return false }
        return true
    }

    // MARK: Claude → Grok Build

    public static func fromClaude(name: String, _ def: JSONValue) -> Result<[(String, TOMLValue)], GrokUnsupported> {
        guard validName(name) else { return .failure(.name) }
        guard case .object(let obj) = def else { return .failure(.incomplete) }

        enum Transport { case stdio, http, sse }
        let transport: Transport
        switch obj["type"] {
        case nil, .string("stdio")?: transport = .stdio
        case .string("http")?, .string("streamable-http")?: transport = .http
        case .string("sse")?: transport = .sse
        case .string?: return .failure(.kind)
        default: return .failure(.incomplete)
        }

        var problems = Problems()
        for key in obj.keys.sorted() where key != "type" && !ignoredClaudeKeys.contains(key) {
            switch key {
            case "command", "args", "env":
                if transport != .stdio { problems.add(2, .incomplete) }
            case "url", "headers", "oauth":
                if transport == .stdio { problems.add(2, .incomplete) }
            default:
                problems.add(1, .claudeOnly)
            }
        }

        var out: [(String, TOMLValue)] = []
        switch transport {
        case .stdio:
            guard case .string(let command)? = obj["command"] else {
                return .failure(problems.best(or: .incomplete, rank: 2))
            }
            out.append(("command", .string(command)))

            var args: [TOMLValue] = []
            switch obj["args"] {
            case nil: break
            case .array(let items)?:
                for item in items {
                    guard case .string(let s) = item else { problems.add(2, .incomplete); continue }
                    args.append(.string(s))
                }
            default: problems.add(2, .incomplete)
            }
            if !args.isEmpty { out.append(("args", .array(args))) }

            var env: [String: TOMLValue] = [:]
            switch obj["env"] {
            case nil: break
            case .object(let entries)?:
                for key in entries.keys.sorted() {
                    guard case .string(let value) = entries[key]! else { problems.add(2, .incomplete); continue }
                    env[key] = .string(value)
                }
            default: problems.add(2, .incomplete)
            }
            if !env.isEmpty { out.append(("env", .table(env))) }

        case .http, .sse:
            guard case .string(let url)? = obj["url"] else {
                return .failure(problems.best(or: .incomplete, rank: 2))
            }
            if transport == .sse { out.append(("type", .string("sse"))) }
            out.append(("url", .string(url)))

            var headers: [String: TOMLValue] = [:]
            switch obj["headers"] {
            case nil: break
            case .object(let entries)?:
                if Set(entries.keys.map { $0.lowercased() }).count != entries.count { problems.add(2, .incomplete) }
                for key in entries.keys.sorted() {
                    guard case .string(let value) = entries[key]! else { problems.add(2, .incomplete); continue }
                    headers[key] = .string(value)
                }
            default: problems.add(2, .incomplete)
            }
            if !headers.isEmpty { out.append(("headers", .table(headers))) }

            var oauthClientID: String?
            var oauthScopes: [TOMLValue] = []
            switch obj["oauth"] {
            case nil: break
            case .object(let o)?:
                for key in o.keys.sorted() {
                    switch (key, o[key]!) {
                    case ("clientId", .string(let id)): oauthClientID = id
                    case ("scopes", .array(let items)):
                        for item in items {
                            if case .string(let s) = item { oauthScopes.append(.string(s)) } else { problems.add(2, .incomplete) }
                        }
                    case ("clientId", _), ("scopes", _): problems.add(2, .incomplete)
                    default: problems.add(1, .claudeOnly)
                    }
                }
            default: problems.add(2, .incomplete)
            }
            if let oauthClientID { out.append(("oauth_client_id", .string(oauthClientID))) }
            if !oauthScopes.isEmpty { out.append(("oauth_scopes", .array(oauthScopes))) }
        }

        if let problem = problems.best { return .failure(problem) }
        return .success(out)
    }

    // MARK: Grok Build → Claude

    public static func toClaude(name: String, _ table: [String: TOMLValue]) -> Result<JSONValue, GrokUnsupported> {
        var problems = Problems()
        if !CodexServer.validClaudeName(name) || !validName(name) { problems.add(4, .name) }
        if table["cwd"] != nil { problems.add(1, .folder) }

        for key in table.keys where !ignoredGrokKeys.contains(key) && key != "cwd" && key != "type"
            && !grokStdioKeys.contains(key) && !grokRemoteKeys.contains(key) {
            // bearer_token_file, headers_helper, oauth_client_secret_env_var, and unknown Grok options.
            problems.add(2, .grokOnly)
        }

        enum ExplicitType { case none, stdio, http, sse }
        let explicitType: ExplicitType
        switch table["type"] {
        case nil: explicitType = .none
        case .string("stdio")?: explicitType = .stdio
        case .string("http")?, .string("streamable-http")?: explicitType = .http
        case .string("sse")?: explicitType = .sse
        case .string?: return .failure(.kind)
        default: return .failure(.incomplete)
        }

        let hasCommand = table["command"] != nil, hasURL = table["url"] != nil
        guard hasCommand != hasURL else { return .failure(problems.best(or: .incomplete, rank: 3)) }
        if hasCommand && (explicitType == .http || explicitType == .sse) { problems.add(3, .incomplete) }
        if hasURL && explicitType == .stdio { problems.add(3, .incomplete) }
        let otherTransportKeys = hasURL ? grokStdioKeys : grokRemoteKeys
        if table.keys.contains(where: otherTransportKeys.contains) { problems.add(3, .incomplete) }

        var def: [String: JSONValue] = [:]
        if hasCommand {
            guard case .string(let command)? = table["command"] else {
                return .failure(problems.best(or: .incomplete, rank: 3))
            }
            def["command"] = .string(command)

            switch table["args"] {
            case nil: break
            case .array(let items)?:
                var args: [JSONValue] = []
                for item in items {
                    guard case .string(let s) = item else { problems.add(3, .incomplete); continue }
                    args.append(.string(s))
                }
                if !args.isEmpty { def["args"] = .array(args) }
            default: problems.add(3, .incomplete)
            }

            switch table["env"] {
            case nil: break
            case .table(let entries)?:
                var env: [String: JSONValue] = [:]
                for key in entries.keys.sorted() {
                    guard case .string(let s) = entries[key]! else { problems.add(3, .incomplete); continue }
                    env[key] = .string(s)
                }
                if !env.isEmpty { def["env"] = .object(env) }
            default: problems.add(3, .incomplete)
            }
        } else {
            guard case .string(let url)? = table["url"] else {
                return .failure(problems.best(or: .incomplete, rank: 3))
            }
            def["type"] = explicitType == .sse ? "sse" : "http"
            def["url"] = .string(url)

            switch table["headers"] {
            case nil: break
            case .table(let entries)?:
                var headers: [String: JSONValue] = [:]
                var lowercased: Set<String> = []
                for key in entries.keys.sorted() {
                    guard case .string(let value) = entries[key]! else { problems.add(3, .incomplete); continue }
                    if lowercased.insert(key.lowercased()).inserted { headers[key] = .string(value) }
                    else { problems.add(3, .incomplete) }
                }
                if !headers.isEmpty { def["headers"] = .object(headers) }
            default: problems.add(3, .incomplete)
            }

            var oauth: [String: JSONValue] = [:]
            switch table["oauth_client_id"] {
            case nil: break
            case .string(let id)?: oauth["clientId"] = .string(id)
            default: problems.add(3, .incomplete)
            }
            switch table["oauth_scopes"] {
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
        return .success(.object(def))
    }

    // MARK: Comparing & Tuning Keys

    public static func compared(name: String, _ def: JSONValue) -> Result<JSONValue, GrokUnsupported> {
        fromClaude(name: name, def).flatMap { keys in
            toClaude(name: name, Dictionary(keys, uniquingKeysWith: { first, _ in first }))
        }
    }

    public static func compared(_ def: JSONValue) -> Result<JSONValue, GrokUnsupported> {
        compared(name: "server", def)
    }

    public static func isEnabled(_ table: [String: TOMLValue]) -> Bool {
        table["enabled"] != .bool(false)
    }

    public static func keptGrokKeys(_ table: [String: TOMLValue]) -> [(String, TOMLValue)] {
        table.keys.filter(ignoredGrokKeys.contains).sorted().map { ($0, table[$0]!) }
    }

    public static func withKeptKeys(_ newKeys: [(String, TOMLValue)], from old: [String: TOMLValue]) -> [(String, TOMLValue)] {
        var keys = newKeys
        for kept in keptGrokKeys(old) where !keys.contains(where: { $0.0 == kept.0 }) {
            keys.append(kept)
        }
        return keys
    }

    private struct Problems {
        var best: GrokUnsupported?
        var bestRank = Int.max
        mutating func add(_ rank: Int, _ u: GrokUnsupported) {
            if rank < bestRank { bestRank = rank; best = u }
        }
        func best(or fallback: GrokUnsupported, rank: Int) -> GrokUnsupported {
            bestRank < rank ? best! : fallback
        }
    }
}

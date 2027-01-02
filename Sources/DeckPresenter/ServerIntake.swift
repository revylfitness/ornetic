import Foundation
import ProfileKit

/// Reads whatever a server's docs give you to copy (JSON, a `claude mcp add` line, an install link,
/// an address or a command line) into servers ready to add. Pure: no files, no network, no clipboard.
public enum ServerIntake {
    /// A value that must never be printed: descriptions and mirrors show dots.
    public struct Hidden: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        public let value: String
        public init(_ value: String) { self.value = value }
        public var description: String { "•••" }
        public var debugDescription: String { "•••" }
        public var customMirror: Mirror { Mirror(self, children: []) }
    }

    /// A key the server needs: found in the pasted text (`value` set) or still to be typed.
    public struct Key: Equatable, Sendable, Identifiable {
        public var variable: String
        /// Where it goes, in plain words: "Authorization header", "API_KEY", "the address".
        public var place: String
        public var value: Hidden?
        public var optional = false
        public var id: String { variable }

        public init(variable: String, place: String, value: Hidden?, optional: Bool = false) {
            self.variable = variable; self.place = place; self.value = value; self.optional = optional
        }
    }

    public struct Proposal: Equatable, Sendable {
        /// Empty when nothing usable could be worked out.
        public var name: String
        /// The definition with every key in `keys` written as `${VARIABLE}`.
        public var def: JSONValue
        public var keys: [Key]
        /// Why it can't be added as it stands, in the words of the sheet.
        public var blocked: String?

        public init(name: String, def: JSONValue, keys: [Key] = [], blocked: String? = nil) {
            self.name = name; self.def = def; self.keys = keys; self.blocked = blocked
        }

        /// The definition with the named found keys written back in place, as they were pasted.
        public func def(inlining variables: Set<String>) -> JSONValue {
            var out = def
            for k in keys where variables.contains(k.variable) {
                guard let v = k.value?.value else { continue }
                out = ServerIntake.replacing("${\(k.variable)}", with: v, in: out)
            }
            return out
        }

        /// The same proposal with a key's variable renamed everywhere it's used.
        public func renaming(_ old: String, to new: String) -> Proposal {
            guard old != new, let i = keys.firstIndex(where: { $0.variable == old }) else { return self }
            var p = self
            p.keys[i].variable = new
            p.def = ServerIntake.replacing("${\(old)}", with: "${\(new)}", in: def)
            return p
        }
    }

    public enum Reading: Equatable, Sendable {
        case servers([Proposal])
        case unreadable(String)
    }

    public static let cantRead = "Couldn't read that. Paste a server's address, command or JSON."
    static let webPage = "That's a web page. Copy the server's address or install command from it."
    static let badLink = "That install link couldn't be read."

    // MARK: Reading

    public static func read(_ text: String) -> Reading {
        let t = tidy(text)
        guard !t.isEmpty else { return .unreadable(cantRead) }
        if let r = installLink(t) { return r }
        if let r = commandLines(t) { return r }
        if let r = json(t) { return r }
        if let r = address(t) { return r }
        if let r = bareCommand(t) { return r }
        return .unreadable(cantRead)
    }

    /// Trims, drops Markdown code fences and a shell prompt, and joins lines continued with a backslash.
    static func tidy(_ text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        lines.removeAll { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
        var t = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "\\\n", with: " ")
        for prompt in ["$ ", "> ", "% "] where t.hasPrefix(prompt) { t = String(t.dropFirst(2)) }
        return t
    }

    static func finish(_ found: [(name: String?, raw: [String: JSONValue])]) -> Reading? {
        let out = found.compactMap { proposal(name: $0.name, raw: $0.raw) }
        return out.isEmpty ? nil : .servers(out)
    }

    // MARK: JSON

    static func json(_ t: String) -> Reading? {
        guard t.hasPrefix("{") || t.hasPrefix("\"") else { return nil }
        var candidates = [t]
        if t.hasPrefix("\"") { candidates.append("{" + t + "}") }
        for c in candidates {
            guard let o = object(c), let e = entries(o) else { continue }
            if let r = finish(e) { return r }
        }
        return nil
    }

    /// Parses an object, forgiving comments and trailing commas.
    static func object(_ s: String) -> [String: JSONValue]? {
        if let v = try? JSONValue.parse(s), let o = v.objectValue { return o }
        if let v = try? JSONValue.parse(relaxed(s)), let o = v.objectValue { return o }
        return nil
    }

    /// Removes `//` and `/* */` comments and commas before a closing bracket, leaving strings alone.
    static func relaxed(_ s: String) -> String {
        let c = Array(s)
        var out: [Character] = []
        var i = 0
        var inString = false
        while i < c.count {
            let ch = c[i]
            if inString {
                out.append(ch)
                if ch == "\\", i + 1 < c.count { out.append(c[i + 1]); i += 1 }
                else if ch == "\"" { inString = false }
            } else if ch == "\"" {
                inString = true; out.append(ch)
            } else if ch == "/", i + 1 < c.count, c[i + 1] == "/" {
                while i < c.count, c[i] != "\n" { i += 1 }
                continue
            } else if ch == "/", i + 1 < c.count, c[i + 1] == "*" {
                i += 2
                while i + 1 < c.count, !(c[i] == "*" && c[i + 1] == "/") { i += 1 }
                i += 1
            } else {
                out.append(ch)
            }
            i += 1
        }
        var kept: [Character] = []
        inString = false
        i = 0
        while i < out.count {
            let ch = out[i]
            if inString {
                kept.append(ch)
                if ch == "\\", i + 1 < out.count { kept.append(out[i + 1]); i += 1 }
                else if ch == "\"" { inString = false }
            } else if ch == "\"" {
                inString = true; kept.append(ch)
            } else if ch == "," {
                var j = i + 1
                while j < out.count, out[j].isWhitespace { j += 1 }
                if j >= out.count || out[j] == "}" || out[j] == "]" { i += 1; continue }
                kept.append(ch)
            } else {
                kept.append(ch)
            }
            i += 1
        }
        return String(kept)
    }

    static func isDefinition(_ o: [String: JSONValue]) -> Bool {
        if let c = o["command"] { return c.stringValue != nil || c.arrayValue != nil || c.objectValue?["path"] != nil }
        return ["url", "serverUrl", "httpUrl"].contains { o[$0]?.stringValue != nil }
    }

    static func named(_ m: [String: JSONValue]) -> [(name: String?, raw: [String: JSONValue])] {
        m.sorted { $0.key < $1.key }.compactMap { k, v in
            guard let d = v.objectValue, isDefinition(d) else { return nil }
            return (k, d)
        }
    }

    /// The servers in an object: under a known wrapper, as named entries, or the object itself.
    static func entries(_ o: [String: JSONValue]) -> [(name: String?, raw: [String: JSONValue])]? {
        for key in ["mcpServers", "servers", "context_servers", "mcp.servers"] {
            if let m = o[key]?.objectValue { let e = named(m); if !e.isEmpty { return e } }
        }
        if let m = o["mcp"]?.objectValue {
            if let s = m["servers"]?.objectValue { let e = named(s); if !e.isEmpty { return e } }
            let e = named(m)
            if !e.isEmpty { return e }
        }
        if isDefinition(o) { return [(nil, o)] }
        let e = named(o)
        return !e.isEmpty && e.count == o.count ? e : nil
    }

    // MARK: Install links

    static func installLink(_ t: String) -> Reading? {
        guard !t.contains(where: \.isWhitespace) else { return nil }
        let lower = t.lowercased()
        let query = t.firstIndex(of: "?").map { String(t[t.index(after: $0)...]) } ?? ""
        func params() -> [String: String] {
            var out: [String: String] = [:]
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { out[kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
            }
            return out
        }
        func decoded(_ s: String) -> String {
            var d = s.removingPercentEncoding ?? s
            if d.hasPrefix("%7B") || d.hasPrefix("%7b") { d = d.removingPercentEncoding ?? d }
            return d
        }
        func from(_ jsonText: String, name: String?) -> Reading {
            guard let o = object(jsonText), var e = entries(o) else { return .unreadable(badLink) }
            if e.count == 1, e[0].name == nil, e[0].raw["name"] == nil { e[0].name = name }
            return finish(e) ?? .unreadable(badLink)
        }

        if lower.hasPrefix("cursor://anysphere.cursor-deeplink/mcp/install")
            || lower.range(of: #"^https://(www\.)?cursor\.com/([a-z-]+/)?install-mcp"#, options: .regularExpression) != nil {
            let p = params()
            guard let config = p["config"] else { return .unreadable(badLink) }
            if let text = base64(config) { return from(text, name: p["name"]) }
            return from(config, name: p["name"])
        }
        if lower.hasPrefix("vscode:mcp/install") || lower.hasPrefix("vscode-insiders:mcp/install") {
            return from(decoded(query), name: nil)
        }
        if lower.range(of: #"^https://(insiders\.)?vscode\.dev/redirect/mcp/install"#, options: .regularExpression) != nil {
            let p = params()
            guard let config = p["config"] else { return .unreadable(badLink) }
            return from(decoded(config), name: p["name"])
        }
        if lower.range(of: #"^https://(insiders\.)?vscode\.dev/redirect\?"#, options: .regularExpression) != nil {
            guard let inner = params()["url"], inner.lowercased().hasPrefix("vscode"), inner != t else { return .unreadable(badLink) }
            return installLink(inner) ?? .unreadable(badLink)
        }
        return nil
    }

    /// Standard or URL-safe base64, with or without padding.
    static func base64(_ s: String) -> String? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b.append("=") }
        guard let d = Data(base64Encoded: b), let text = String(data: d, encoding: .utf8) else { return nil }
        return text
    }

    // MARK: `claude mcp add`, `claude mcp add-json`, `code --add-mcp`

    static func commandLines(_ t: String) -> Reading? {
        let lines = t.components(separatedBy: "\n").map { tidy($0) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        var found: [(name: String?, raw: [String: JSONValue])] = []
        var recognised = false
        for line in lines {
            guard var w = try? ShellWords.split(line) else { continue }
            // Variables set for the command itself (a client secret, say) are not part of the server.
            while let f = w.first, isAssignment(f), w.count > 1 { w.removeFirst() }
            guard let program = w.first else { continue }
            if program == "claude", w.count >= 3, w[1] == "mcp" {
                recognised = true
                if w[2] == "add", let e = claudeAdd(Array(w.dropFirst(3))) { found.append(e) }
                else if w[2] == "add-json", let e = claudeAddJSON(Array(w.dropFirst(3))) { found.append(e) }
            } else if program == "grok", w.count >= 3, w[1] == "mcp", w[2] == "add" {
                recognised = true
                if let e = grokAdd(Array(w.dropFirst(3))) { found.append(e) }
            } else if program == "code" || program == "code-insiders", let i = w.firstIndex(of: "--add-mcp"), i + 1 < w.count {
                recognised = true
                if let o = object(w[i + 1]), let e = entries(o) { found.append(contentsOf: e) }
            } else if lines.count > 1 {
                return nil
            }
        }
        guard recognised else { return nil }
        return finish(found) ?? .unreadable(cantRead)
    }

    static func isAssignment(_ w: String) -> Bool {
        w.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil
    }

    static func claudeAddJSON(_ w: [String]) -> (name: String?, raw: [String: JSONValue])? {
        var rest: [String] = []
        var i = 0
        while i < w.count {
            let a = w[i]
            if a == "-s" || a == "--scope" { i += 2; continue }
            if a.hasPrefix("-") && !a.hasPrefix("{") { i += 1; continue }
            rest.append(a); i += 1
        }
        guard rest.count >= 2, let o = object(rest[1]), isDefinition(o) else { return nil }
        return (rest[0], o)
    }

    static func grokAdd(_ w: [String]) -> (name: String?, raw: [String: JSONValue])? {
        var transport: String?
        var explicitURL: String?
        var env: [String: JSONValue] = [:]
        var headers: [String: JSONValue] = [:]
        var positional: [String] = []
        var command: [String] = []
        var i = 0
        func stdioSoFar() -> Bool { explicitURL == nil && (transport == nil || transport == "stdio") }
        while i < w.count {
            let a = w[i]
            if a == "--" { command = Array(w[(i + 1)...]); break }
            if positional.count >= 2, stdioSoFar(), !isAddress(positional[1]) { positional.append(a); i += 1; continue }
            var flag = a
            var inline: String?
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "=") {
                flag = String(a[..<eq]); inline = String(a[a.index(after: eq)...])
            }
            func value() -> String? {
                if let inline { return inline }
                guard i + 1 < w.count else { return nil }
                i += 1
                return w[i]
            }
            switch flag {
            case "-t", "--transport": transport = value()?.lowercased()
            case "--url": explicitURL = value()
            case "-s", "--scope", "--cwd": _ = value()
            case "-e", "--env":
                var pairs = [value()].compactMap { $0 }
                while i + 1 < w.count, isAssignment(w[i + 1]) { i += 1; pairs.append(w[i]) }
                for kv in pairs {
                    guard let eq = kv.firstIndex(of: "=") else { continue }
                    env[String(kv[..<eq])] = .string(String(kv[kv.index(after: eq)...]))
                }
            case "-H", "--header":
                if let kv = value(), let c = kv.firstIndex(of: ":") {
                    headers[String(kv[..<c]).trimmingCharacters(in: .whitespaces)] =
                        .string(String(kv[kv.index(after: c)...]).trimmingCharacters(in: .whitespaces))
                }
            default:
                if a.hasPrefix("-") && a.count > 1 { break }
                positional.append(a)
            }
            i += 1
        }
        guard let name = positional.first else { return nil }
        var o: [String: JSONValue] = [:]
        if let explicitURL {
            if let transport { o["type"] = .string(transport == "streamable-http" ? "http" : transport) }
            o["url"] = .string(explicitURL)
            if !headers.isEmpty { o["headers"] = .object(headers) }
            return (name, o)
        }
        let rest = command.isEmpty ? Array(positional.dropFirst()) : command
        guard let target = rest.first else { return nil }
        let remote = transport.map { $0 != "stdio" } ?? (command.isEmpty && isAddress(target))
        if remote {
            if let transport { o["type"] = .string(transport == "streamable-http" ? "http" : transport) }
            o["url"] = .string(target)
            if !headers.isEmpty { o["headers"] = .object(headers) }
        } else {
            o["command"] = .string(target)
            if rest.count > 1 { o["args"] = .array(rest.dropFirst().map { .string($0) }) }
            if !env.isEmpty { o["env"] = .object(env) }
        }
        return (name, o)
    }

    static func claudeAdd(_ w: [String]) -> (name: String?, raw: [String: JSONValue])? {
        var transport: String?
        var env: [String: JSONValue] = [:]
        var headers: [String: JSONValue] = [:]
        var oauth: [String: JSONValue] = [:]
        var positional: [String] = []
        var command: [String] = []
        var i = 0
        func stdioSoFar() -> Bool { transport == nil || transport == "stdio" }
        while i < w.count {
            let a = w[i]
            if a == "--" { command = Array(w[(i + 1)...]); break }
            // Once a local command has started, everything after it is that command's own.
            if positional.count >= 2, stdioSoFar(), !isAddress(positional[1]) { positional.append(a); i += 1; continue }
            var flag = a
            var inline: String?
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "=") {
                flag = String(a[..<eq]); inline = String(a[a.index(after: eq)...])
            }
            func value() -> String? {
                if let inline { return inline }
                guard i + 1 < w.count else { return nil }
                i += 1
                return w[i]
            }
            switch flag {
            case "-t", "--transport": transport = value()?.lowercased()
            case "-s", "--scope": _ = value()
            case "-e", "--env":
                var pairs = [value()].compactMap { $0 }
                while i + 1 < w.count, isAssignment(w[i + 1]) { i += 1; pairs.append(w[i]) }
                for kv in pairs {
                    guard let eq = kv.firstIndex(of: "=") else { continue }
                    env[String(kv[..<eq])] = .string(String(kv[kv.index(after: eq)...]))
                }
            case "-H", "--header":
                if let kv = value(), let c = kv.firstIndex(of: ":") {
                    headers[String(kv[..<c]).trimmingCharacters(in: .whitespaces)] =
                        .string(String(kv[kv.index(after: c)...]).trimmingCharacters(in: .whitespaces))
                }
            case "--client-id": if let v = value() { oauth["clientId"] = .string(v) }
            case "--callback-port": if let v = value(), let n = Int(v) { oauth["callbackPort"] = .int(Int64(n)) }
            default:
                if a.hasPrefix("-") && a.count > 1 { break } // a switch with no value, such as --client-secret
                positional.append(a)
            }
            i += 1
        }
        guard let name = positional.first else { return nil }
        let rest = command.isEmpty ? Array(positional.dropFirst()) : command
        guard let target = rest.first else { return nil }
        var o: [String: JSONValue] = [:]
        let remote = transport.map { $0 != "stdio" } ?? (command.isEmpty && isAddress(target))
        if remote {
            if let transport { o["type"] = .string(transport) }
            o["url"] = .string(target)
            if !headers.isEmpty { o["headers"] = .object(headers) }
            if !oauth.isEmpty { o["oauth"] = .object(oauth) }
        } else {
            o["type"] = "stdio"
            o["command"] = .string(target)
            if rest.count > 1 { o["args"] = .array(rest.dropFirst().map { .string($0) }) }
            if !env.isEmpty { o["env"] = .object(env) }
        }
        return (name, o)
    }

    // MARK: A bare address or command line

    static func isAddress(_ s: String) -> Bool {
        s.range(of: #"^(https?|wss?)://[^\s]+$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let pageHosts: Set<String> = [
        "github.com", "gist.github.com", "raw.githubusercontent.com", "gitlab.com", "bitbucket.org", "npmjs.com", "pypi.org",
        "hub.docker.com", "smithery.ai", "glama.ai", "mcp.so", "pulsemcp.com", "mcpservers.org", "mcpmarket.com",
        "cursor.directory", "cursor.com", "modelcontextprotocol.io", "registry.modelcontextprotocol.io", "code.claude.com",
        "claude.ai", "claude.com", "youtube.com", "x.com", "twitter.com", "reddit.com", "medium.com", "stackoverflow.com",
        "google.com", "notion.so", "vscode.dev", "code.visualstudio.com", "marketplace.visualstudio.com",
    ]

    static func address(_ t: String) -> Reading? {
        var u = t
        while let last = u.last, ".,;)".contains(last) { u.removeLast() }
        guard isAddress(u), let a = Address(u) else { return nil }
        let host = a.host.lowercased()
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let first = host.split(separator: ".").first.map(String.init) ?? ""
        let page = a.path.lowercased()
        if pageHosts.contains(bare) || ["www", "docs", "blog", "help", "support"].contains(first)
            || [".md", ".html", ".htm", ".git"].contains(where: page.hasSuffix) {
            return .unreadable(webPage)
        }
        return finish([(nil, ["url": .string(u)])]) ?? .unreadable(cantRead)
    }

    /// `[env] [NAME=value…] program args…`
    static func splitCommand(_ words: [String]) -> (env: [String: String], command: String, args: [String])? {
        var w = words
        var env: [String: String] = [:]
        if w.first == "env", w.count > 1 { w.removeFirst() }
        while let f = w.first, isAssignment(f), let eq = f.firstIndex(of: "=") {
            env[String(f[..<eq])] = String(f[f.index(after: eq)...])
            w.removeFirst()
        }
        guard let c = w.first else { return nil }
        return (env, c, Array(w.dropFirst()))
    }

    /// Programs known to start servers, in the shapes their docs use.
    static func isLauncher(_ command: String, _ args: [String]) -> Bool {
        if command.hasPrefix("/") || command.hasPrefix("./") || command.hasPrefix("~/") || command.hasPrefix("../") { return true }
        guard !command.contains("/") else { return false }
        let first = args.first ?? ""
        switch command {
        case "npx", "pnpx", "bunx", "uvx", "dnx", "node", "python", "python3": return !args.isEmpty
        case "npm": return first == "exec" || first == "x"
        case "bun": return (first == "x" || first == "run") && args.count > 1
        case "pnpm", "yarn": return first == "dlx" && args.count > 1
        case "uv": return args.contains("run") && args.last != "run"
        case "pipx", "docker", "podman", "deno", "go": return first == "run" && args.count > 1
        case "java": return args.contains("-jar")
        default: return false
        }
    }

    static func bareCommand(_ t: String) -> Reading? {
        guard !t.contains("\n"), let words = try? ShellWords.split(t), let c = splitCommand(words), isLauncher(c.command, c.args) else { return nil }
        var o: [String: JSONValue] = ["command": .string(c.command)]
        if !c.args.isEmpty { o["args"] = .array(c.args.map { .string($0) }) }
        if !c.env.isEmpty { o["env"] = .object(c.env.mapValues { .string($0) }) }
        return finish([(nil, o)])
    }

    // MARK: One server

    static func proposal(name given: String?, raw: [String: JSONValue]) -> Proposal? {
        guard let (inner, plain) = normalise(raw) else { return nil }
        var o = references(plain)
        var name = [given, inner].compactMap { $0 }.map(validName).first { !$0.isEmpty } ?? ""
        if name.isEmpty {
            if let u = o["url"]?.stringValue { name = Naming.fromAddress(u) }
            else if let c = o["command"]?.stringValue {
                name = Naming.fromCommand(c, o["args"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            }
        }
        var mover = Mover(server: name)
        o = mover.move(o)
        var blocked: String?
        if let u = o["url"]?.stringValue {
            let host = Address(u)?.host ?? ""
            if !isAddress(u) && !u.contains("${") { blocked = "An address must start with https://. Choose Edit… to change it." }
            else if host.isEmpty || host.contains(where: { "${}<>[] ".contains($0) }) {
                blocked = "The address has a blank in its host name. Choose Edit… to fill it in."
            }
        }
        if blocked == nil, let why = Resolver.basicValidation(.object(o)) { blocked = Presenter.serverProblem(why) }
        return Proposal(name: name, def: .object(o), keys: mover.keys, blocked: blocked)
    }

    /// A given name made usable: anything that isn't a letter, number, dot, - or _ becomes a dash.
    static func validName(_ s: String) -> String {
        var out = ""
        for u in s.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            if CharacterSet.alphanumerics.contains(u) || u == "-" || u == "_" || u == "." { out.unicodeScalars.append(u) }
            else if !out.hasSuffix("-") { out.append("-") }
        }
        out = String(out.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(64))
        return Resolver.isValidName(out) ? out : ""
    }

    /// Rewrites other tools' field names and types into the ones Claude reads. Nil if it isn't a server.
    static func normalise(_ raw: [String: JSONValue]) -> (name: String?, def: [String: JSONValue])? {
        var o = raw
        let name = o["name"]?.stringValue
        if name != nil { o["name"] = nil }
        for k in ["serverUrl", "httpUrl"] {
            if let u = o[k]?.stringValue {
                if o["url"]?.stringValue == nil { o["url"] = .string(u) }
                o[k] = nil
            }
        }
        if let e = o["environment"]?.objectValue {
            if o["env"] == nil { o["env"] = .object(e) }
            o["environment"] = nil
        }
        var extraArgs: [String]?
        var extraEnv: [String: String] = [:]
        var commandWords: [String]?
        if let c = o["command"]?.objectValue, let path = c["path"]?.stringValue {
            // Zed's older shape: {"command": {"path": …, "args": […], "env": {…}}}
            o["command"] = .string(path)
            if o["args"] == nil, let a = c["args"] { o["args"] = a }
            if o["env"] == nil, let e = c["env"] { o["env"] = e }
        } else if let a = o["command"]?.arrayValue {
            commandWords = a.compactMap { $0.stringValue }
        } else if let c = o["command"]?.stringValue, c.contains(where: \.isWhitespace),
                  !(o["args"] != nil && (c.hasPrefix("/") || c.hasPrefix("~") || c.hasPrefix("."))) {
            commandWords = try? ShellWords.split(c)
        }
        if let w = commandWords {
            guard let c = splitCommand(w) else { return nil }
            o["command"] = .string(c.command)
            extraArgs = c.args
            extraEnv = c.env
        }
        if let extraArgs, !extraArgs.isEmpty || o["args"] != nil {
            o["args"] = .array(extraArgs.map { .string($0) } + (o["args"]?.arrayValue ?? []))
        }
        if let a = o["args"]?.arrayValue { o["args"] = .array(a.map { .string(text($0)) }) }
        if !extraEnv.isEmpty || o["env"]?.objectValue != nil {
            var e = (o["env"]?.objectValue ?? [:]).mapValues { JSONValue.string(text($0)) }
            for (k, v) in extraEnv where e[k] == nil { e[k] = .string(v) }
            o["env"] = .object(e)
        }
        if let h = o["headers"]?.objectValue { o["headers"] = .object(h.mapValues { .string(text($0)) }) }

        let url = o["url"]?.stringValue ?? ""
        let hasCommand = !(o["command"]?.stringValue ?? "").isEmpty
        guard hasCommand || !url.isEmpty else { return nil }
        var type = o["type"]?.stringValue
        if type == nil, let t = o["transport"]?.stringValue { type = t; o["transport"] = nil }
        func inferred() -> String {
            let a = Address(url)
            if let s = a?.scheme.lowercased(), s == "ws" || s == "wss" { return "ws" }
            var path = a?.path ?? ""
            while path.hasSuffix("/") { path.removeLast() }
            return path.lowercased().hasSuffix("/sse") ? "sse" : "http"
        }
        switch type?.lowercased() {
        case "stdio"?, "local"?: o["type"] = "stdio"
        case "http"?, "streamable-http"?, "streamablehttp"?, "streamable_http"?: o["type"] = "http"
        case "remote"?: o["type"] = .string(inferred())
        case "sse"?: o["type"] = "sse"
        case "ws"?, "websocket"?: o["type"] = "ws"
        case nil: o["type"] = .string(hasCommand ? "stdio" : inferred())
        default: break // left as pasted; the sheet says Claude doesn't know it
        }
        return (name, o)
    }

    static func text(_ v: JSONValue) -> String { v.stringValue ?? v.canonicalString }

    // MARK: References

    /// `$NAME`, `${env:NAME}`, `{env:NAME}` and `${input:id}` all become `${NAME}`.
    static func references(_ o: [String: JSONValue]) -> [String: JSONValue] {
        var o = o
        if let u = o["url"]?.stringValue { o["url"] = .string(reference(u, inAddress: true)) }
        if let a = o["args"]?.arrayValue { o["args"] = .array(a.map { .string(reference(text($0))) }) }
        for k in ["env", "headers"] {
            if let m = o[k]?.objectValue { o[k] = .object(m.mapValues { .string(reference(text($0))) }) }
        }
        return o
    }

    static func reference(_ s: String, inAddress: Bool = false) -> String {
        guard s.contains("$") || s.contains("{env:") else { return s }
        var t = s
        t = t.replacingOccurrences(of: #"\$\{env:([A-Za-z_][A-Za-z0-9_]*)\}"#, with: "\\${$1}", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?<!\$)\{env:([A-Za-z_][A-Za-z0-9_]*)\}"#, with: "\\${$1}", options: .regularExpression)
        while let g = groups(#"\$\{input:([^}]+)\}"#, t) {
            let v = variableWords(g[1]).joined(separator: "_")
            t = t.replacingOccurrences(of: g[0], with: "${\(v.isEmpty ? "KEY" : v)}")
        }
        if inAddress {
            t = t.replacingOccurrences(of: #"=\$([A-Za-z_][A-Za-z0-9_]*)(?=&|#|$)"#, with: "=\\${$1}", options: .regularExpression)
        } else {
            t = t.replacingOccurrences(of: #"^((?:[-\w]+[ =:] ?)?)\$([A-Za-z_][A-Za-z0-9_]*)$"#, with: "$1\\${$2}", options: .regularExpression)
        }
        return t
    }

    // MARK: Words and values

    /// "X-API-Key", "apiKey", "API_KEY" → ["X", "API", "KEY"] and so on.
    static func variableWords(_ s: String) -> [String] {
        var words: [String] = []
        var cur = ""
        let c = Array(s)
        for (i, ch) in c.enumerated() {
            guard ch.isLetter || ch.isNumber, ch.isASCII else {
                if !cur.isEmpty { words.append(cur); cur = "" }
                continue
            }
            if let prev = cur.last, ch.isUppercase {
                let nextLower = i + 1 < c.count && c[i + 1].isLowercase
                if prev.isLowercase || (prev.isUppercase && nextLower) { words.append(cur); cur = "" }
            }
            cur.append(ch)
        }
        if !cur.isEmpty { words.append(cur) }
        return words.map { $0.uppercased() }
    }

    static let secretWords: Set<String> = ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "PWD", "PAT", "APIKEY", "APITOKEN",
                                           "ACCESSTOKEN", "AUTHTOKEN", "SECRETKEY", "AUTH", "AUTHORIZATION", "BEARER"]
    static let plainEndings: Set<String> = ["PATH", "FILE", "DIR", "URL", "URI", "NAME", "ID", "TYPE", "TTL", "LIMIT", "COUNT",
                                            "LENGTH", "SIZE", "EXPIRY", "VERSION", "ENDPOINT", "HOST", "PORT", "PREFIX",
                                            "ENABLED", "MODE", "METHOD", "SCHEME"]

    /// True for names like API_KEY, --token, accessToken; false for MAX_TOKENS or SSH_KEY_PATH.
    public static func isSecretName(_ name: String) -> Bool {
        let w = variableWords(name)
        guard let last = w.last, !plainEndings.contains(last) else { return false }
        return w.contains(where: secretWords.contains)
    }

    static func isSecretHeader(_ name: String) -> Bool {
        let l = name.lowercased()
        return ["key", "token", "auth", "secret", "password"].contains(where: l.contains)
    }

    enum Kind { case reference, placeholder, secret, plain }

    static func kind(_ value: String) -> Kind {
        let t = value.trimmingCharacters(in: .whitespaces)
        if t.contains("${") { return .reference }
        if isPlaceholder(t) { return .placeholder }
        guard t.count >= 8, !t.contains(" "), Double(t) == nil, !["true", "false"].contains(t.lowercased()) else { return .plain }
        if t.hasPrefix("/") || t.hasPrefix("~/") || t.hasPrefix("./") || t.hasPrefix("../") || t.contains("://") { return .plain }
        return .secret
    }

    /// `<YOUR_API_KEY>`, `YOUR_API_KEY`, `xxxx`, `{name}`, `sk-...` and the like.
    static func isPlaceholder(_ t: String) -> Bool {
        guard !t.isEmpty else { return true }
        let l = t.lowercased()
        if (t.hasPrefix("<") && t.hasSuffix(">")) || (t.hasPrefix("[") && t.hasSuffix("]")) || (t.hasPrefix("{") && t.hasSuffix("}")) { return true }
        if l.hasPrefix("your") || l.contains("your_") || l.contains("your-") || l.contains("<your") { return true }
        if t.count >= 3, t.allSatisfy({ "xX*•.…".contains($0) }) { return true }
        if t.hasSuffix("...") || t.hasSuffix("…") { return true }
        return ["replace", "changeme", "change_me", "placeholder", "insert_", "paste_", "_here", "-here"].contains(where: l.contains)
    }

    static func replacing(_ old: String, with new: String, in v: JSONValue) -> JSONValue {
        switch v {
        case .string(let s): return .string(s.replacingOccurrences(of: old, with: new))
        case .array(let a): return .array(a.map { replacing(old, with: new, in: $0) })
        case .object(let o): return .object(o.mapValues { replacing(old, with: new, in: $0) })
        default: return v
        }
    }

    static func groups(_ pattern: String, _ s: String, options: NSRegularExpression.Options = []) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }

    // MARK: Keys

    /// Names a key may never take: they would change how Claude, Codex or Grok Build runs.
    static func isReserved(_ v: String) -> Bool {
        v.hasPrefix("ANTHROPIC_") || v.hasPrefix("CLAUDE_") || v.hasPrefix("CODEX_")
            || v.hasPrefix("GROK_") || v.hasPrefix("XAI_")
            || v.hasPrefix("DYLD_") || v.hasSuffix("_PROXY")
            || ["PATH", "HOME", "USER", "SHELL", "NODE_OPTIONS"].contains(v)
    }

    /// `<SERVER>_<ROLE>`, unless the role already starts with the server's name.
    public static func variable(server: String, role: String) -> String {
        let s = variableWords(server).joined(separator: "_")
        var r = variableWords(role).joined(separator: "_")
        if r.isEmpty { r = "KEY" }
        // BRAVE_API_KEY for "brave-search" is already the server's own; API_KEY alone is not.
        let own = r.contains("_") && r.split(separator: "_").first == s.split(separator: "_").first
        var v = s.isEmpty || r == s || own ? r : s + "_" + r
        if v.first?.isNumber == true || isReserved(v) { v = "MCP_" + v }
        return v
    }

    /// Moves values out of a definition and into keys, only where both the place and the value say "secret".
    struct Mover {
        var server: String
        var keys: [Key] = []
        var byValue: [String: String] = [:]

        /// The `${VARIABLE}` to write in place of `value`, or nil to leave it as pasted.
        mutating func take(_ value: String, role: String, place: String, always: Bool = false) -> String? {
            let k = ServerIntake.kind(value)
            switch k {
            case .reference: return nil
            case .plain where !always || value.isEmpty: return nil
            default: break
            }
            if k != .placeholder, let v = byValue[value] { return "${\(v)}" }
            var v = ServerIntake.variable(server: server, role: role)
            if let same = keys.first(where: { $0.variable == v }) {
                if same.value == nil && k == .placeholder { return "${\(v)}" }
                var n = 2
                while keys.contains(where: { $0.variable == "\(v)_\(n)" }) { n += 1 }
                v = "\(v)_\(n)"
            }
            keys.append(Key(variable: v, place: place, value: k == .placeholder ? nil : Hidden(value)))
            if k != .placeholder { byValue[value] = v }
            return "${\(v)}"
        }

        mutating func move(_ def: [String: JSONValue]) -> [String: JSONValue] {
            var o = def
            if let u = o["url"]?.stringValue { o["url"] = .string(address(u)) }
            if let h = o["headers"]?.objectValue {
                var out = h
                for name in h.keys.sorted() where ServerIntake.isSecretHeader(name) {
                    guard let v = h[name]?.stringValue else { continue }
                    let role = ["authorization", "proxy-authorization"].contains(name.lowercased()) ? "TOKEN"
                        : (name.lowercased().hasPrefix("x-") ? String(name.dropFirst(2)) : name)
                    if let moved = header(v, role: role, place: "\(name) header") { out[name] = .string(moved) }
                }
                o["headers"] = .object(out)
            }
            var env = o["env"]?.objectValue ?? [:]
            for name in env.keys.sorted() where ServerIntake.isSecretName(name) {
                guard let v = env[name]?.stringValue else { continue }
                if let moved = take(v, role: name, place: name) { env[name] = .string(moved) }
            }
            if let a = o["args"]?.arrayValue {
                let docker = ["docker", "podman"].contains(o["command"]?.stringValue ?? "")
                o["args"] = .array(arguments(a.map(ServerIntake.text), docker: docker, env: &env).map { .string($0) })
            }
            if !env.isEmpty || o["env"] != nil { o["env"] = .object(env) }
            return o
        }

        /// "Bearer abc" keeps its scheme word; only the value moves.
        mutating func header(_ value: String, role: String, place: String) -> String? {
            if let g = ServerIntake.groups(#"^(Bearer|Basic|Token|Bot|ApiKey|Api-Key) +(.+)$"#, value, options: .caseInsensitive) {
                return take(g[2], role: role, place: place).map { "\(g[1]) \($0)" }
            }
            return take(value, role: role, place: place)
        }

        /// A password before the host, and query values with a secret-like name.
        mutating func address(_ u: String) -> String {
            guard var a = Address(u) else { return u }
            if let info = a.userinfo, let c = info.firstIndex(of: ":") {
                let password = String(info[info.index(after: c)...])
                if let moved = take(password, role: "PASSWORD", place: "the address", always: true) {
                    a.userinfo = String(info[...c]) + moved
                }
            }
            if let q = a.query {
                a.query = q.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
                    let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    guard kv.count == 2, ServerIntake.isSecretName(kv[0]) else { return String(pair) }
                    let shown = kv[1].removingPercentEncoding ?? kv[1]
                    if ServerIntake.kind(shown) == .placeholder {
                        return take(shown, role: kv[0], place: "the address").map { "\(kv[0])=\($0)" } ?? String(pair)
                    }
                    return take(kv[1], role: kv[0], place: "the address").map { "\(kv[0])=\($0)" } ?? String(pair)
                }.joined(separator: "&")
            }
            return a.string
        }

        mutating func arguments(_ args: [String], docker: Bool, env: inout [String: JSONValue]) -> [String] {
            var out: [String] = []
            var i = 0
            while i < args.count {
                let a = args[i]
                let next = i + 1 < args.count ? args[i + 1] : nil
                let isFlag = a.range(of: #"^--?[A-Za-z][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil
                if docker, a == "-e" || a == "--env", let next, let eq = next.firstIndex(of: "="), ServerIntake.isAssignment(next) {
                    let name = String(next[..<eq])
                    let value = String(next[next.index(after: eq)...])
                    if ServerIntake.isSecretName(name), env[name] == nil, let moved = take(value, role: name, place: name) {
                        env[name] = .string(moved)
                        out += [a, name]; i += 2; continue
                    }
                    out += [a, next]; i += 2; continue
                }
                if a == "--header" || a == "-H", let next, let c = next.firstIndex(of: ":") {
                    let name = String(next[..<c]).trimmingCharacters(in: .whitespaces)
                    let raw = String(next[next.index(after: c)...])
                    let value = raw.trimmingCharacters(in: .whitespaces)
                    let role = name.lowercased() == "authorization" ? "TOKEN" : (name.lowercased().hasPrefix("x-") ? String(name.dropFirst(2)) : name)
                    if ServerIntake.isSecretHeader(name), let moved = header(value, role: role, place: "\(name) header") {
                        out += [a, "\(name):\(raw.hasPrefix(" ") ? " " : "")\(moved)"]; i += 2; continue
                    }
                    out += [a, next]; i += 2; continue
                }
                if isFlag, ServerIntake.isSecretName(a), let next, !next.hasPrefix("-") {
                    out.append(a)
                    out.append(take(next, role: a, place: a) ?? next)
                    i += 2; continue
                }
                if a.hasPrefix("-"), let eq = a.firstIndex(of: "="), ServerIntake.isSecretName(String(a[..<eq])) {
                    let flag = String(a[..<eq])
                    let value = String(a[a.index(after: eq)...])
                    out.append(take(value, role: flag, place: flag).map { "\(flag)=\($0)" } ?? a)
                    i += 1; continue
                }
                if a.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*://"#, options: .regularExpression) != nil {
                    out.append(address(a)); i += 1; continue
                }
                out.append(a); i += 1
            }
            return out
        }
    }
}

/// An address split by hand, so nothing is re-encoded on the way back.
public struct Address: Equatable, Sendable {
    public var scheme: String
    public var userinfo: String?
    /// Host name without the port.
    public var host: String
    public var port: String?
    public var path: String
    public var query: String?
    public var fragment: String?

    public init?(_ s: String) {
        guard let g = ServerIntake.groups(#"^([A-Za-z][A-Za-z0-9+.-]*)://(?:([^/?#@]*)@)?([^/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$"#, s) else { return nil }
        scheme = g[1]
        userinfo = s.contains("@") && s.range(of: "://" + g[2] + "@") != nil ? g[2] : nil
        var h = g[3]
        if !h.hasPrefix("["), let c = h.lastIndex(of: ":"), h[h.index(after: c)...].allSatisfy(\.isNumber) {
            let p = String(h[h.index(after: c)...])
            port = p.isEmpty ? nil : p
            h = String(h[..<c])
        }
        host = h
        path = g[4]
        query = g[5].isEmpty ? nil : String(g[5].dropFirst())
        fragment = g[6].isEmpty ? nil : String(g[6].dropFirst())
    }

    public var string: String {
        var s = scheme + "://"
        if let userinfo { s += userinfo + "@" }
        s += host
        if let port { s += ":" + port }
        s += path
        if let query { s += "?" + query }
        if let fragment { s += "#" + fragment }
        return s
    }
}

/// Short names for servers, worked out from an address or a command.
enum Naming {
    static let genericLabels: Set<String> = ["www", "mcp", "mcps", "api", "server", "servers", "gateway", "app", "apps", "proxy",
                                             "hub", "router", "sse", "remote", "connect", "global", "prod", "production",
                                             "staging", "beta", "preview"]
    static let brokerLabels: Set<String> = ["gateway", "server", "servers", "proxy", "hub", "router"]
    static let hosting = ["up.railway.app", "a.run.app", "vercel.app", "workers.dev", "run.app", "pages.dev", "netlify.app",
                          "herokuapp.com", "fly.dev", "onrender.com", "railway.app", "azurewebsites.net", "azurecontainerapps.io",
                          "cloudfunctions.net", "ngrok.io", "ngrok.app", "ngrok-free.app", "deno.dev", "replit.app", "repl.co",
                          "modal.run", "hf.space", "trycloudflare.com", "web.app", "firebaseapp.com", "github.io", "supabase.co",
                          "amazonaws.com", "glitch.me", "koyeb.app"]
    static let twoPart: Set<String> = ["co.uk", "org.uk", "ac.uk", "com.au", "net.au", "co.jp", "co.nz", "com.br", "co.in",
                                       "com.cn", "com.mx", "co.kr", "com.sg", "com.tr", "co.za", "com.hk"]
    static let genericSegments: Set<String> = ["mcp", "sse", "api", "http", "stream", "streamable", "messages", "message", "rpc",
                                               "servers", "server", "latest", "public", "connect", "default", "main", "s", "u"]
    static let genericFiles: Set<String> = ["index", "main", "server", "app", "run", "start", "cli", "dist", "build", "src", "bin",
                                            "lib", "out", "__main__", "mcp", "mcp-server", "mcp_server"]
    static let dropped: Set<String> = ["mcp", "mcps", "server", "servers", "mcpserver"]
    static let aliases = ["githubcopilot": "github"]
    static let wrappers: Set<String> = ["mcp-remote", "supergateway", "mcp-proxy"]

    /// "linear-mcp-server" → "linear". Empty when nothing is left.
    static func clean(_ s: String) -> String {
        let tokens = s.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init).filter { !dropped.contains($0) }
        let joined = tokens.joined(separator: "-")
        let name = aliases[joined] ?? joined
        return ServerIntake.validName(name)
    }

    static func isBlank(_ s: String) -> Bool { s.contains(where: { "{}<>$[]".contains($0) }) }

    static func fromAddress(_ u: String) -> String {
        guard let a = Address(u) else { return "" }
        let host = a.host.lowercased()
        var labels = host.split(separator: ".").map(String.init)
        let local = host == "localhost" || host.hasPrefix("[") || (labels.count == 4 && labels.allSatisfy { Int($0) != nil })
        var hosted = false
        if !local {
            if let h = hosting.first(where: { host.hasSuffix("." + $0) }) {
                hosted = true
                labels.removeLast(h.split(separator: ".").count)
            } else if labels.count > 2, twoPart.contains(labels.suffix(2).joined(separator: ".")) {
                labels.removeLast(2)
            } else if labels.count > 1 {
                labels.removeLast()
            }
        }
        let segments = a.path.split(separator: "/").map(String.init).filter { seg in
            let l = seg.lowercased()
            return l.count >= 2 && !genericSegments.contains(l) && !isBlank(seg) && !Masking.looksSecret(seg)
                && l.range(of: #"^(v\d+|[0-9a-f-]{16,}|\d+)$"#, options: .regularExpression) == nil
        }
        func fromPath() -> String {
            guard let first = segments.first else { return "" }
            if first.hasPrefix("@"), segments.count > 1 { return fromPackage(first + "/" + segments[1]) }
            return fromPackage(first)
        }
        if local { return fromPath() }
        func regional(_ l: String) -> Bool {
            l.count <= 2 || l.range(of: #"^([a-z]{2,4}-[a-z]+-\d+|[a-z]{2}\d)$"#, options: .regularExpression) != nil
        }
        let kept = labels.filter { !isBlank($0) && !genericLabels.contains($0) && !regional($0) }
        if hosted || labels.contains(where: brokerLabels.contains) {
            let p = fromPath()
            if !p.isEmpty { return p }
        }
        var pick: String?
        if hosted { pick = kept.first }
        else if let i = labels.firstIndex(of: "mcp"), let next = labels[(i + 1)...].first(where: kept.contains) { pick = next }
        else { pick = kept.last }
        if let pick { let n = clean(pick); if !n.isEmpty { return n } }
        let p = fromPath()
        if !p.isEmpty { return p }
        return labels.last.map { isBlank($0) ? "" : clean($0) } ?? ""
    }

    /// The package's own name, without scope, version, tag or digest.
    static func packageBase(_ spec: String) -> (base: String, scope: String?) {
        var s = spec
        if let r = s.range(of: "@sha256:") { s = String(s[..<r.lowerBound]) }
        s = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[=<>!~]=.*$"#, with: "", options: .regularExpression)
        let parts = s.split(separator: "/").map(String.init)
        var last = parts.last ?? s
        let scope = parts.count > 1 ? parts[parts.count - 2].trimmingCharacters(in: CharacterSet(charactersIn: "@")) : nil
        if let at = last.dropFirst().firstIndex(of: "@") { last = String(last[..<at]) }
        if let colon = last.firstIndex(of: ":") { last = String(last[..<colon]) }
        for ext in [".git", ".py", ".js", ".mjs", ".cjs", ".ts", ".jar"] where last.hasSuffix(ext) { last = String(last.dropLast(ext.count)) }
        return (last, scope)
    }

    static func fromPackage(_ spec: String) -> String {
        let (base, scope) = packageBase(spec)
        let n = clean(base)
        if !n.isEmpty { return n }
        return scope.map(clean) ?? ""
    }

    /// A script's name, climbing past "index.js", "dist" and the like.
    static func fromFile(_ path: String) -> String {
        for comp in path.split(separator: "/").reversed() {
            var base = String(comp)
            if let dot = base.lastIndex(of: "."), dot != base.startIndex { base = String(base[..<dot]) }
            if genericFiles.contains(base.lowercased()) || base == "~" || base == "." || base == ".." { continue }
            let n = clean(base)
            if !n.isEmpty { return n }
        }
        return ""
    }

    /// The first argument that isn't a switch or a switch's value.
    static func positional(_ args: [String], valueFlags: Set<String>) -> (value: String, rest: [String])? {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { i += 1; continue }
            if a.hasPrefix("-") { i += valueFlags.contains(a) ? 2 : 1; continue }
            return (a, Array(args[(i + 1)...]))
        }
        return nil
    }

    static let nodeFlags: Set<String> = ["-p", "--package", "-c", "--call", "--registry", "--cache", "--userconfig"]
    static let uvFlags: Set<String> = ["--from", "--with", "--with-editable", "--python", "-p", "--index-url", "--extra-index-url",
                                       "-i", "--index", "--default-index", "--directory", "--project", "--with-requirements",
                                       "--env-file", "--spec", "--refresh-package"]
    static let dockerFlags: Set<String> = ["-e", "--env", "-v", "--volume", "-p", "--publish", "--name", "--network", "--net",
                                           "--mount", "-w", "--workdir", "--env-file", "-u", "--user", "--entrypoint", "-l",
                                           "--label", "--platform", "--add-host", "-h", "--hostname", "--pull", "-m", "--memory",
                                           "--cpus", "--restart", "--dns", "--cap-add", "--cap-drop", "--security-opt", "--tmpfs",
                                           "--ulimit", "--shm-size", "--gpus", "--device", "--log-driver", "--log-opt", "--ipc",
                                           "--pid", "--runtime", "--expose", "--link", "--volumes-from", "--group-add"]

    static func fromCommand(_ command: String, _ args: [String]) -> String {
        let program = command.split(separator: "/").last.map(String.init) ?? command
        func named(_ spec: String, _ rest: [String]) -> String {
            if wrappers.contains(packageBase(spec).base), let u = (rest + args).first(where: ServerIntake.isAddress) { return fromAddress(u) }
            return fromPackage(spec)
        }
        func after(_ sub: Set<String>, flags: Set<String>) -> String {
            guard let i = args.firstIndex(where: sub.contains), let p = positional(Array(args[(i + 1)...]), valueFlags: flags) else { return "" }
            return named(p.value, p.rest)
        }
        switch program {
        case "npx", "pnpx", "bunx", "dnx":
            return positional(args, valueFlags: nodeFlags).map { named($0.value, $0.rest) } ?? ""
        case "npm", "pnpm", "yarn":
            return after(["exec", "x", "dlx"], flags: nodeFlags)
        case "uvx":
            return positional(args, valueFlags: uvFlags).map { named($0.value, $0.rest) } ?? ""
        case "pipx":
            return after(["run"], flags: uvFlags)
        case "uv":
            guard let i = args.firstIndex(of: "run"), let p = positional(Array(args[(i + 1)...]), valueFlags: uvFlags) else { return "" }
            let n = p.value.contains("/") || p.value.contains(".") ? fromFile(p.value) : fromPackage(p.value)
            if !n.isEmpty { return n }
            if let f = p.rest.last(where: { $0.contains("/") || $0.hasSuffix(".py") }) {
                let named = fromFile(f)
                if !named.isEmpty { return named }
            }
            if let d = args.firstIndex(of: "--directory"), d + 1 < args.count { return fromFile(args[d + 1]) }
            return ""
        case "docker", "podman":
            return after(["run"], flags: dockerFlags)
        case "go":
            return after(["run"], flags: [])
        case "java":
            guard let i = args.firstIndex(of: "-jar"), i + 1 < args.count else { return "" }
            return fromFile(args[i + 1])
        case "python", "python3":
            if let i = args.firstIndex(of: "-m"), i + 1 < args.count { return fromPackage(args[i + 1].split(separator: ".").first.map(String.init) ?? "") }
            return positional(args, valueFlags: []).map { fromFile($0.value) } ?? ""
        case "node":
            return positional(args, valueFlags: ["-r", "--require", "--import", "--loader"]).map { fromFile($0.value) } ?? ""
        case "bun", "deno":
            guard let i = args.firstIndex(where: { $0 == "run" || $0 == "x" }),
                  let p = positional(Array(args[(i + 1)...]), valueFlags: []) else { return "" }
            return args[i] == "x" || p.value.hasPrefix("npm:") || p.value.hasPrefix("jsr:")
                ? named(p.value.replacingOccurrences(of: #"^(npm|jsr):"#, with: "", options: .regularExpression), p.rest)
                : fromFile(p.value)
        case "cmd", "cmd.exe":
            let rest = Array(args.drop { $0.lowercased() == "/c" })
            return rest.first.map { fromCommand($0, Array(rest.dropFirst())) } ?? ""
        case "bash", "sh", "zsh", "fish", "powershell", "pwsh", "env":
            return ""
        default:
            return wrappers.contains(program) ? (args.first(where: ServerIntake.isAddress).map(fromAddress) ?? "") : fromFile(command)
        }
    }
}

/// What the sheet shows before a server is added: the whole address or command line, with secrets hidden.
public struct ServerPreview: Equatable, Sendable {
    /// "Connects to:" or "Runs:".
    public var label: String
    public var line: String
    /// "Environment: A, B" or "Headers: Authorization".
    public var names: String?
    /// A second command the definition would run, such as one that makes its headers.
    public var also: String?
    /// The host a remote server talks to.
    public var host: String?
    /// False when the line is too long to show whole.
    public var complete: Bool
}

public extension Presenter {
    /// About four lines in the sheet; anything longer is checked in the form instead.
    static let previewLimit = 200
    static let dots = "•••"

    static func serverPreview(_ def: JSONValue) -> ServerPreview? {
        guard let o = def.objectValue else { return nil }
        func names(_ key: String, _ title: String) -> String? {
            guard let m = o[key]?.objectValue, !m.isEmpty else { return nil }
            return title + ": " + m.keys.sorted().map { Masking.looksSecret($0) ? dots : $0 }.joined(separator: ", ")
        }
        if let u = o["url"]?.stringValue, o["command"] == nil || o["type"]?.stringValue != "stdio" {
            let line = maskedAddress(u)
            let also = o["headersHelper"]?.stringValue.map { "Also runs: " + previewLine(maskedArguments((try? ShellWords.split($0)) ?? [$0])) }
            return ServerPreview(label: "Connects to:", line: line, names: names("headers", "Headers"), also: also,
                                 host: Address(u)?.host, complete: fits(line) && (also.map(fits) ?? true))
        }
        guard let c = o["command"]?.stringValue, !c.isEmpty else { return nil }
        let args = o["args"]?.arrayValue?.map { $0.stringValue ?? $0.canonicalString } ?? []
        let line = previewLine([c] + maskedArguments(args))
        return ServerPreview(label: "Runs:", line: line, names: names("env", "Environment"), also: nil, host: nil, complete: fits(line))
    }

    /// A command line as you'd type it; the dots standing in for a secret need no quotes.
    private static func previewLine(_ words: [String]) -> String {
        words.map { w in
            let plain = w.replacingOccurrences(of: dots, with: "x")
            return ShellWords.quote(plain) == plain ? w : ShellWords.quote(w)
        }.joined(separator: " ")
    }

    private static func fits(_ line: String) -> Bool { line.count <= previewLimit && !line.contains("\n") }

    /// The address in full, except a password, secret-looking path parts and secret query values.
    static func maskedAddress(_ u: String) -> String {
        guard var a = Address(u) else { return Masking.looksSecret(u) ? dots : u }
        if let info = a.userinfo, let c = info.firstIndex(of: ":") {
            let password = info[info.index(after: c)...]
            if !password.isEmpty, !password.contains("${") { a.userinfo = String(info[...c]) + dots }
        }
        a.path = a.path.split(separator: "/", omittingEmptySubsequences: false)
            .map { Masking.looksSecret(String($0)) && !$0.contains("${") ? dots : String($0) }.joined(separator: "/")
        if let q = a.query {
            a.query = q.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if kv.count == 2 {
                    if kv[1].contains("${") || kv[1].isEmpty { return String(pair) }
                    return ServerIntake.isSecretName(kv[0]) || Masking.looksSecret(kv[1]) ? kv[0] + "=" + dots : String(pair)
                }
                return Masking.looksSecret(String(pair)) ? dots : String(pair)
            }.joined(separator: "&")
        }
        return a.string
    }

    static func maskedArguments(_ args: [String]) -> [String] {
        var out: [String] = []
        var hideNext = false
        for a in args {
            if hideNext {
                hideNext = false
                if !a.contains("${"), !a.hasPrefix("-") { out.append(dots); continue }
            }
            if a.contains("${") && !a.contains("://") { out.append(a); continue }
            if a.hasPrefix("-"), let eq = a.firstIndex(of: "=") {
                let flag = String(a[..<eq]), value = String(a[a.index(after: eq)...])
                out.append(ServerIntake.isSecretName(flag) || Masking.looksSecret(value) ? flag + "=" + dots : a)
            } else if a.range(of: #"^--?[A-Za-z][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil {
                hideNext = ServerIntake.isSecretName(a)
                out.append(a)
            } else if Address(a) != nil {
                out.append(maskedAddress(a))
            } else if ServerIntake.isAssignment(a), let eq = a.firstIndex(of: "=") {
                let name = String(a[..<eq]), value = String(a[a.index(after: eq)...])
                out.append(ServerIntake.isSecretName(name) || Masking.looksSecret(value) ? name + "=" + dots : a)
            } else if let c = a.firstIndex(of: ":"), ServerIntake.isSecretHeader(String(a[..<c])), !a[..<c].contains(" ") {
                out.append(String(a[...c]) + " " + dots)
            } else {
                out.append(Masking.looksSecret(a) ? dots : a)
            }
        }
        return out
    }
}

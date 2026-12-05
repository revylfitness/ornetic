import Foundation
import ProfileKit

/// Finding a server by name: a short built-in list, and reading what the MCP registry answers.
/// Pure: no files, no network. Asking the registry is `RegistryClient`'s job.
public enum ServerDirectory {
    /// A header that carries a key.
    public struct KeyHeader: Equatable, Sendable {
        public var name: String
        /// The server also works without it (it signs in through the browser instead).
        public var optional: Bool

        public init(_ name: String, optional: Bool = false) { self.name = name; self.optional = optional }
    }

    /// One well-known server. Each was checked against the vendor's own docs or its registry entry
    /// published under the vendor's own domain; anything that couldn't be checked isn't here.
    public struct Entry: Equatable, Sendable, Identifiable {
        public var name: String
        public var title: String
        public var address: String?
        public var command: [String]
        public var keys: [KeyHeader]
        /// Other words people look for it under.
        public var words: [String]
        public var id: String { name }

        init(_ name: String, _ title: String, _ address: String, key: KeyHeader? = nil, words: [String] = []) {
            self.name = name; self.title = title; self.address = address; self.command = []
            self.keys = key.map { [$0] } ?? []; self.words = words
        }

        init(_ name: String, _ title: String, command: [String], words: [String] = []) {
            self.name = name; self.title = title; self.address = nil; self.command = command
            self.keys = []; self.words = words
        }

        /// What the row shows next to the title: the host, or the command line.
        public var line: String {
            if let address { return Address(address)?.host ?? address }
            return command.joined(separator: " ")
        }
    }

    static let token = KeyHeader("Authorization")
    static let optionalToken = KeyHeader("Authorization", optional: true)

    public static let builtIn: [Entry] = [
        Entry("airtable", "Airtable", "https://mcp.airtable.com/mcp"),
        Entry("amplitude", "Amplitude", "https://mcp.amplitude.com/mcp"),
        Entry("apify", "Apify", "https://mcp.apify.com/", key: token),
        Entry("asana", "Asana", "https://mcp.asana.com/v2/mcp"),
        Entry("atlassian", "Atlassian", "https://mcp.atlassian.com/v2/mcp", words: ["jira", "confluence"]),
        Entry("axiom", "Axiom", "https://mcp.axiom.co/mcp"),
        Entry("chrome-devtools", "Chrome DevTools", command: ["npx", "-y", "chrome-devtools-mcp@latest"], words: ["devtools"]),
        Entry("circleci", "CircleCI", "https://mcp.circleci.com/v1/mcp", key: token),
        Entry("cloudflare", "Cloudflare", "https://mcp.cloudflare.com/mcp"),
        Entry("context7", "Context7", "https://mcp.context7.com/mcp", key: optionalToken, words: ["upstash"]),
        Entry("exa", "Exa", "https://mcp.exa.ai/mcp"),
        Entry("figma", "Figma", "https://mcp.figma.com/mcp"),
        Entry("firecrawl", "Firecrawl", "https://mcp.firecrawl.dev/v2/mcp-oauth"),
        Entry("github", "GitHub", "https://api.githubcopilot.com/mcp/", key: token),
        Entry("gitlab", "GitLab", "https://gitlab.com/api/v4/mcp"),
        Entry("honeycomb", "Honeycomb", "https://mcp.honeycomb.io/mcp"),
        Entry("huggingface", "Hugging Face", "https://huggingface.co/mcp", key: optionalToken, words: ["hf"]),
        Entry("intercom", "Intercom", "https://mcp.intercom.com/mcp"),
        Entry("jam", "Jam", "https://mcp.jam.dev/mcp"),
        Entry("linear", "Linear", "https://mcp.linear.app/mcp"),
        Entry("monday", "monday.com", "https://mcp.monday.com/mcp", key: optionalToken),
        Entry("netlify", "Netlify", "https://netlify-mcp.netlify.app/mcp"),
        Entry("notion", "Notion", "https://mcp.notion.com/mcp"),
        Entry("planetscale", "PlanetScale", "https://mcp.pscale.dev/mcp/planetscale", words: ["pscale"]),
        Entry("playwright", "Playwright", command: ["npx", "@playwright/mcp@latest"]),
        Entry("posthog", "PostHog", "https://mcp.posthog.com/mcp", key: optionalToken),
        Entry("postman", "Postman", "https://mcp.postman.com/mcp", key: token),
        Entry("prisma", "Prisma", "https://mcp.prisma.io/mcp", key: optionalToken),
        Entry("sentry", "Sentry", "https://mcp.sentry.dev/mcp"),
        Entry("square", "Square", "https://mcp.squareup.com/mcp", words: ["squareup"]),
        Entry("statsig", "Statsig", "https://api.statsig.com/v1/mcp", key: KeyHeader("statsig-api-key")),
        Entry("stripe", "Stripe", "https://mcp.stripe.com"),
        Entry("supabase", "Supabase", "https://mcp.supabase.com/mcp"),
        Entry("todoist", "Todoist", "https://ai.todoist.net/mcp"),
        Entry("vercel", "Vercel", "https://mcp.vercel.com"),
        Entry("webflow", "Webflow", "https://mcp.webflow.com/mcp"),
        Entry("wix", "Wix", "https://mcp.wix.com/mcp"),
        Entry("zapier", "Zapier", "https://mcp.zapier.com/api/v1/connect"),
    ]

    // MARK: What was typed

    /// The typed text as a word to look up, or nil when it isn't a name (a command, an address, JSON).
    public static func term(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard t.range(of: #"^[a-z0-9][a-z0-9._-]*( [a-z0-9._-]+)?$"#, options: .regularExpression) != nil, t.count <= 30 else { return nil }
        return t
    }

    /// Built-in servers whose name starts with the typed text, then those that hold it.
    public static func matches(_ text: String, limit: Int = 6) -> [Entry] {
        guard let t = term(text) else { return [] }
        let squeezed = t.replacingOccurrences(of: " ", with: "")
        func rank(_ e: Entry) -> Int? {
            let keys = [e.name, e.title.lowercased()] + e.words
            let all = keys + keys.map { $0.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "") }
            if all.contains(where: { $0.hasPrefix(t) || $0.hasPrefix(squeezed) }) { return 0 }
            if t.count >= 3, all.contains(where: { $0.contains(t) || $0.contains(squeezed) }) { return 1 }
            return nil
        }
        let found = builtIn.compactMap { e in rank(e).map { (rank: $0, entry: e) } }
        return found.sorted { ($0.rank, $0.entry.name) < ($1.rank, $1.entry.name) }.prefix(limit).map(\.entry)
    }

    /// Whether typed text may be sent to the registry: one word of 3 to 30 name characters that doesn't look like a key.
    public static func canAsk(_ text: String) -> Bool {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let t = term(raw), !t.contains(" "), t.count >= 3 else { return false }
        return !looksLikeKey(raw)
    }

    /// Deliberately wary: a name has few digits, no long unbroken run, and none of the usual key openings.
    static func looksLikeKey(_ s: String) -> Bool {
        let l = s.lowercased()
        let openings = ["sk-", "sk_", "pk_", "rk_", "ghp_", "gho_", "ghu_", "ghs_", "github_pat", "glpat", "xox", "akia", "eyj",
                        "key-", "key_", "pat_", "pat-", "tok_", "token", "secret", "bearer", "passw", "npm_", "hf_", "lin_api", "ntn_", "phc_", "phx_"]
        if openings.contains(where: l.hasPrefix) { return true }
        if s.filter(\.isNumber).count > 2 { return true }
        if s.contains(where: \.isNumber), s.contains(where: \.isUppercase), s.contains(where: \.isLowercase) { return true }
        let longest = l.split(whereSeparator: { "._-".contains($0) }).map(\.count).max() ?? 0
        return longest > 20
    }

    // MARK: The registry's answer

    /// A server the registry lists that can be added from its address alone.
    public struct Row: Equatable, Sendable, Identifiable {
        /// The registry's full name, shown as it is: `app.linear/linear`.
        public var registryName: String
        public var address: String
        /// `http` or `sse`, as Claude writes it.
        public var type: String
        public var host: String
        public var keys: [KeyHeader]
        public var id: String { registryName }
    }

    static let official = "io.modelcontextprotocol.registry/official"

    /// Reads the registry's answers to both questions about `term` into rows, best first.
    /// Nil when none of the answers could be read at all.
    public static func rows(from bodies: [Data], term given: String, limit: Int = 8) -> [Row]? {
        let term = given.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var read = false
        var seen = Set<String>()
        var out: [(key: SortKey, row: Row)] = []
        for body in bodies {
            guard let servers = (try? JSONValue.parse(body))?.objectValue?["servers"]?.arrayValue else { continue }
            read = true
            for s in servers {
                guard let o = s.objectValue, let server = o["server"]?.objectValue, let name = server["name"]?.stringValue,
                      name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil,
                      name.count <= 200 else { continue }
                let meta = o["_meta"]?.objectValue?[official]?.objectValue
                guard meta?["status"]?.stringValue == "active", meta?["isLatest"]?.boolValue != false else { continue }
                guard !seen.contains(name.lowercased()) else { continue }
                let usable = (server["remotes"]?.arrayValue ?? []).compactMap { remote(name, $0) }
                guard let row = usable.first(where: { $0.type == "http" }) ?? usable.first else { continue }
                seen.insert(name.lowercased())
                out.append((sortKey(row, term), row))
            }
        }
        guard read else { return nil }
        return out.sorted { $0.key < $1.key }.prefix(limit).map(\.row)
    }

    /// One remote as a row, or nil when it can't be added from its address alone: a blank to fill in the address,
    /// a header the registry fixes or one we can't fill in, anything but plain https on a public host.
    static func remote(_ name: String, _ v: JSONValue) -> Row? {
        guard let r = v.objectValue, let url = r["url"]?.stringValue, r["variables"] == nil else { return nil }
        let type: String
        switch r["type"]?.stringValue {
        case "streamable-http": type = "http"
        case "sse": type = "sse"
        default: return nil
        }
        guard url.count <= 300, url.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F }),
              !url.contains(where: { "{}$<>[]\\\"'`|^".contains($0) }),
              let a = Address(url), a.scheme == "https", a.userinfo == nil, a.port == nil, a.query == nil, a.fragment == nil,
              !url.contains("@"), isPublicHost(a.host) else { return nil }
        var keys: [KeyHeader] = []
        for h in r["headers"]?.arrayValue ?? [] {
            guard let o = h.objectValue, let header = o["name"]?.stringValue else { return nil }
            if o["value"] != nil || o["variables"] != nil { return nil }
            let required = o["isRequired"]?.boolValue == true
            // A setting that isn't a key: fine to leave out when it's optional, not ours to guess when it's required.
            guard o["isSecret"]?.boolValue == true else {
                if required { return nil }
                continue
            }
            if o["default"] != nil { return nil }
            guard header.range(of: #"^[A-Za-z][A-Za-z0-9-]{0,63}$"#, options: .regularExpression) != nil,
                  !keys.contains(where: { $0.name.lowercased() == header.lowercased() }) else { return nil }
            keys.append(KeyHeader(header, optional: !required))
        }
        guard keys.count <= 3 else { return nil }
        return Row(registryName: name, address: url, type: type, host: a.host.lowercased(), keys: keys)
    }

    /// A real name on the public internet: not this Mac, not a number, not a name that only works on a private network.
    static func isPublicHost(_ host: String) -> Bool {
        let h = host.lowercased()
        let labels = h.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2, h.count <= 253,
              labels.allSatisfy({ $0.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil }),
              let tld = labels.last, tld.count >= 2, tld.allSatisfy(\.isLetter) else { return false }
        let privateEndings = ["local", "localhost", "internal", "intranet", "lan", "home", "corp", "private", "test", "example",
                              "invalid", "onion", "arpa"]
        return !privateEndings.contains(tld)
    }

    typealias SortKey = (Int, Int, Int, String)

    /// The term's own first (its publisher ahead of others who use the name); then a server on its
    /// publisher's own domain; then A–Z.
    static func sortKey(_ row: Row, _ term: String) -> SortKey {
        let parts = row.registryName.lowercased().split(separator: "/", maxSplits: 1).map(String.init)
        let namespace = parts.first ?? ""
        let name = parts.count > 1 ? parts[1] : ""
        let plain = name.split(whereSeparator: { "-_.".contains($0) }).map(String.init)
            .filter { !["mcp", "server", "remote", "official"].contains($0) }.joined(separator: "-")
        let publisher = namespace.split(separator: ".").last.map(String.init) == term
        let named = publisher || name == term || plain == term
        return (named ? 0 : 1, publisher ? 0 : 1, isOwnDomain(row) ? 0 : 1, row.registryName.lowercased())
    }

    /// `app.linear/linear` served from `mcp.linear.app`: the registry checked that the publisher holds that domain.
    static func isOwnDomain(_ row: Row) -> Bool {
        let namespace = row.registryName.lowercased().split(separator: "/").first.map(String.init) ?? ""
        let domain = namespace.split(separator: ".").reversed().joined(separator: ".")
        guard domain.contains(".") else { return false }
        return row.host == domain || row.host.hasSuffix("." + domain)
    }

    // MARK: Ready to add

    public static func proposal(_ e: Entry) -> ServerIntake.Proposal {
        if let address = e.address { return remote(name: e.name, type: "http", address: address, keys: e.keys) }
        var o: [String: JSONValue] = ["type": .string("stdio"), "command": .string(e.command.first ?? "")]
        if e.command.count > 1 { o["args"] = .array(e.command.dropFirst().map { .string($0) }) }
        return finished(e.name, o, [])
    }

    public static func proposal(_ r: Row) -> ServerIntake.Proposal {
        var name = Naming.fromAddress(r.address)
        if name.isEmpty { name = ServerIntake.validName(r.registryName.split(separator: "/").last.map(String.init) ?? "") }
        return remote(name: name, type: r.type, address: r.address, keys: r.keys)
    }

    static func remote(name: String, type: String, address: String, keys: [KeyHeader]) -> ServerIntake.Proposal {
        var o: [String: JSONValue] = ["type": .string(type), "url": .string(address)]
        var headers: [String: JSONValue] = [:]
        var asks: [ServerIntake.Key] = []
        for k in keys {
            let lower = k.name.lowercased()
            let bearer = lower == "authorization" || lower == "proxy-authorization"
            let role = bearer ? "TOKEN" : (lower.hasPrefix("x-") ? String(k.name.dropFirst(2)) : k.name)
            let base = ServerIntake.variable(server: name, role: role)
            var v = base
            var n = 2
            while asks.contains(where: { $0.variable == v }) { v = "\(base)_\(n)"; n += 1 }
            headers[k.name] = .string(bearer ? "Bearer ${\(v)}" : "${\(v)}")
            asks.append(ServerIntake.Key(variable: v, place: "\(k.name) header", value: nil, optional: k.optional))
        }
        if !headers.isEmpty { o["headers"] = .object(headers) }
        return finished(name, o, asks)
    }

    static func finished(_ name: String, _ o: [String: JSONValue], _ keys: [ServerIntake.Key]) -> ServerIntake.Proposal {
        let blocked = Resolver.basicValidation(.object(o)).map(Presenter.serverProblem)
        return ServerIntake.Proposal(name: name, def: .object(o), keys: keys, blocked: blocked)
    }

    /// `def` without the headers that would send the named keys: an optional key left empty sends nothing,
    /// and the server signs in through the browser instead.
    public static func dropping(_ variables: Set<String>, from def: JSONValue) -> JSONValue {
        guard !variables.isEmpty, var o = def.objectValue, var headers = o["headers"]?.objectValue else { return def }
        for (name, value) in headers {
            guard let s = value.stringValue else { continue }
            if variables.contains(where: { s.contains("${\($0)}") }) { headers[name] = nil }
        }
        o["headers"] = headers.isEmpty ? nil : .object(headers)
        return .object(o)
    }
}

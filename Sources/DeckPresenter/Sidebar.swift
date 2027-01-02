import Foundation
import ProfileKit

/// What the main window's sidebar can show: a part of the shared setup, or one account.
public enum SidebarItem: Hashable, Sendable {
    case localAPI
    case page(SetupPage)
    case account(String)

    /// "page.servers" / "account.work", for window state restoration.
    public var rawValue: String {
        switch self {
        case .localAPI: "local-api"
        case .page(let p): "page.\(p.rawValue)"
        case .account(let s): "account.\(s)"
        }
    }

    public init?(rawValue: String) {
        if rawValue == "local-api" { self = .localAPI }
        else if rawValue.hasPrefix("page."), let p = SetupPage(rawValue: String(rawValue.dropFirst(5))) { self = .page(p) }
        else if rawValue.hasPrefix("account."), rawValue.count > 8 { self = .account(String(rawValue.dropFirst(8))) }
        else { return nil }
    }

    public var slug: String? { if case .account(let s) = self { s } else { nil } }
}

/// What needs the user, so the sidebar can mark it.
public struct Attention: Equatable, Sendable {
    public var pages: Set<SetupPage> = []
    public var accounts: Set<String> = []
    public init(pages: Set<SetupPage> = [], accounts: Set<String> = []) { self.pages = pages; self.accounts = accounts }
}

extension Presenter {
    // MARK: Selection

    /// What the window shows at launch: the account opened last, else what was showing before, else the first account.
    public static func launchSelection(_ i: DeckInput, restored: String?) -> SidebarItem {
        if let s = i.settings.lastAccount, i.visible.contains(where: { $0.slug == s }) { return .account(s) }
        return validSelection(i, restored.flatMap(SidebarItem.init(rawValue:)))
    }

    /// `item` if it still exists, else the first account (or the servers page when there are none).
    public static func validSelection(_ i: DeckInput, _ item: SidebarItem?) -> SidebarItem {
        switch item {
        case .localAPI?: return .localAPI
        case .page(let p)?: return .page(p)
        case .account(let s)? where i.visible.contains(where: { $0.slug == s }): return .account(s)
        default: return i.visible.first.map { .account($0.slug) } ?? .page(.servers)
        }
    }

    // MARK: Attention

    public static func attention(_ i: DeckInput) -> Attention {
        var a = Attention()
        for page in SetupPage.sidebar where pageNeedsAttention(i, page) { a.pages.insert(page) }
        for row in accountRows(i) where accountStatus(i, slug: row.id) != nil { a.accounts.insert(row.id) }
        return a
    }

    /// The card at the top of the servers page: the one thing to do about the shared servers, if there is one.
    /// Servers that are only on some accounts have their own list, so they aren't raised here.
    public static func serversCard(_ i: DeckInput) -> StatusLine? {
        var st = statusLine(i, extras: false)
        guard !st.allGood, let button = st.button else { return nil }
        switch st.intent {
        case .review?, .addKey?, .editServer?, .history?: st.button = button + "…"
        default: break
        }
        return st
    }

    /// The first row of an account's page, when something about that account needs the user.
    public static func accountStatus(_ i: DeckInput, slug: String) -> StatusLine? {
        guard let st = i.scan.status(slug) else { return nil }
        if case .unreadable = st.config.status {
            let file = i.scan.identity(slug)?.tool.configFileName ?? ".claude.json"
            return StatusLine(text: "Its \(file) can't be read, so its servers can't be updated.", button: nil, intent: nil, allGood: false)
        }
        if case .missing = st.config.status {
            return StatusLine(text: "Open it once to finish setting it up.", button: nil, intent: nil, allGood: false)
        }
        if failedSlugs(i)?.slugs.contains(slug) == true {
            return StatusLine(text: "Couldn't update this account.", button: "Details…", intent: .history, allGood: false)
        }
        let mine = reviewItems(i).filter { $0.kind != .extra && $0.slugs.contains(slug) }
        if !mine.isEmpty {
            let changed = mine.contains { $0.kind == .removedOutside || changedElsewhere($0, i) }
            return StatusLine(text: changed ? "Some of its servers were changed outside the app." : "Some of its servers are different from the shared ones.",
                              button: "Review…", intent: .review, allGood: false)
        }
        if let c = i.shared.codex[slug], c.skillsOn, c.folderProblem == nil, !c.missing.isEmpty {
            let n = c.missing.count
            return StatusLine(text: "\(Copy.count(n, "new shared skill")) \(n == 1 ? "isn't" : "aren't") in Codex yet.",
                              button: "Add", intent: .codexSkills(slug: slug), allGood: false)
        }
        if let g = i.shared.grok[slug] {
            if g.skills.skillsOn, g.skills.folderProblem == nil, !g.skills.missing.isEmpty {
                let n = g.skills.missing.count
                return StatusLine(text: "\(Copy.count(n, "new shared skill")) \(n == 1 ? "isn't" : "aren't") in Grok Build yet.",
                                  button: "Add", intent: .grokSkills(slug: slug), allGood: false)
            }
            if g.agents.agentsOn, g.agents.folderProblem == nil, !g.agents.missing.isEmpty {
                let n = g.agents.missing.count
                return StatusLine(text: "\(Copy.count(n, "new shared agent")) \(n == 1 ? "isn't" : "aren't") in Grok Build yet.",
                                  button: "Add", intent: .grokAgents(slug: slug), allGood: false)
            }
        }
        if let a = i.shared.antigravity[slug], a.skillsOn, a.folderProblem == nil, !a.missing.isEmpty {
            let n = a.missing.count
            return StatusLine(text: "\(Copy.count(n, "new shared skill")) \(n == 1 ? "isn't" : "aren't") in Antigravity yet.",
                              button: "Add", intent: .antigravitySkills(slug: slug), allGood: false)
        }
        return nil
    }

    // MARK: Server summaries

    /// Tools that run a package by name: the package is the useful part of the command.
    static let runners: Set<String> = ["npx", "bunx", "pnpx", "uvx", "pipx", "dlx"]

    /// What a server is, in a few safe characters: a remote server's host, or a local server's package or program.
    /// Never shows anything that could carry a key: no query strings, user names, variables or secret-looking words.
    public static func serverSummary(_ def: JSONValue) -> String? {
        guard let o = def.objectValue else { return nil }
        if let u = o["url"]?.stringValue {
            guard !u.contains("${"), let host = URLComponents(string: u)?.host, !host.isEmpty, plainWord(host) else { return nil }
            return host
        }
        guard let command = o["command"]?.stringValue, !command.contains("${"), !command.contains("=") else { return nil }
        let program = URL(fileURLWithPath: command.split(separator: " ").first.map(String.init) ?? command).lastPathComponent
        guard plainWord(program), program != "env" else { return nil }
        if runners.contains(program) {
            let args = o["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if let first = args.first(where: { !$0.hasPrefix("-") }), isPackageName(first), !Masking.looksSecret(first) { return first }
        }
        return program
    }

    static func plainWord(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 60 && s.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil && !Masking.looksSecret(s)
    }

    /// "pkg", "@scope/pkg", "pkg@1.2", "@scope/pkg@latest".
    static func isPackageName(_ s: String) -> Bool {
        s.count <= 80 && s.range(of: #"^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*(@[A-Za-z0-9.^~_-]+)?$"#, options: .regularExpression) != nil
    }

    /// The engine's reason a server definition can't be used, in the words of the editor.
    public static func serverProblem(_ why: String) -> String {
        let w = why.lowercased()
        if w.hasSuffix("need a command") { return "Enter the command that starts the server." }
        if w.hasSuffix("need a url") { return "Enter the server's URL." }
        if w.hasSuffix("can't have a command") { return "A server with a URL can't also have a command." }
        if w.hasPrefix("unknown type") { return "Its type isn't one Claude knows. Use a command or a URL." }
        if w.hasPrefix("args ") { return "Its arguments must be a list." }
        if w.hasPrefix("env ") { return "Its environment must be names and values." }
        if w.hasPrefix("headers must") { return "Its headers must be names and values." }
        if w.contains("letter case") { return "Two headers have the same name." }
        if w.hasPrefix("definition must") { return "It must be a JSON object." }
        let s = Copy.scrub(why)
        return s.prefix(1).uppercased() + s.dropFirst() + (s.hasSuffix(".") ? "" : ".")
    }
}

/// Shell-style words for the Arguments field: `-y "@scope/pkg" 'a b'` ⇄ ["-y", "@scope/pkg", "a b"].
public enum ShellWords {
    public enum Failure: Error, Equatable { case unclosedQuote }

    public static func split(_ s: String) throws -> [String] {
        var out: [String] = []
        var cur = ""
        var inWord = false
        var quote: Character?
        var it = s.makeIterator()
        while let c = it.next() {
            if let q = quote {
                if c == q { quote = nil }
                else if c == "\\" && q == "\"", let n = it.next() { cur.append(n) }
                else { cur.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c; inWord = true
            } else if c == "\\" {
                if let n = it.next() { cur.append(n) }
                inWord = true
            } else if c.isWhitespace {
                if inWord { out.append(cur); cur = ""; inWord = false }
            } else {
                cur.append(c); inWord = true
            }
        }
        if quote != nil { throw Failure.unclosedQuote }
        if inWord { out.append(cur) }
        return out
    }

    public static func join(_ words: [String]) -> String {
        words.map(quote).joined(separator: " ")
    }

    static func quote(_ w: String) -> String {
        if w.isEmpty { return "''" }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-~^")
        if w.unicodeScalars.allSatisfy(safe.contains) { return w }
        return "'" + w.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

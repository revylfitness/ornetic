import Foundation
import ProfileKit

/// Where the window can be: a sidebar page, an account, or one server's page.
public enum Place: Hashable, Sendable {
    case item(SidebarItem)
    case server(String)
}

/// How one account's row is drawn on a server, folder or file page.
public struct AccountSwitch: Equatable, Sendable {
    public enum Control: Equatable, Sendable {
        /// A switch: is it on, the caption under the name, and whether turning it on must ask first.
        case toggle(Bool, String?, Bool)
        /// No switch: the account has something different. A "Use Shared…" button replaces it after asking.
        case replace(String)
        /// Nothing to change here; the caption says why.
        case none(String)
    }
    public var control: Control
    /// Offer "Open Claude" or "Open Codex" (the account has to log in to this server there).
    public var openClaude = false
    /// A switch that's shown but can't be moved (the account that holds the shared files, or nothing to share).
    public var enabled = true
    /// A second line under the caption (Codex: "Codex sends ${NAME} as written…").
    public var detail: String?

    public init(_ control: Control, openClaude: Bool = false, enabled: Bool = true, detail: String? = nil) {
        self.control = control; self.openClaude = openClaude; self.enabled = enabled; self.detail = detail
    }

    public var isOn: Bool { if case .toggle(true, _, _) = control { true } else { false } }
    public var asksBeforeOn: Bool { if case .toggle(_, _, true) = control { true } else { false } }
    public var caption: String? {
        switch control {
        case .toggle(_, let c, _): c
        case .replace(let c), .none(let c): c
        }
    }
}

/// One account on a page of switches.
public struct SwitchRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var loggedOut: Bool
    public var state: AccountSwitch
    public var tool: Identity.Tool = .claude
    /// "Open Claude", "Open Codex" or "Open Antigravity".
    public var openTitle: String { "Open \(tool.appName)" }
}

/// The short note at the end of a server's row. Nothing when every account simply has it.
public struct RowNote: Equatable, Sendable {
    public var text: String
    /// Needs the user (drawn with a warning mark). Otherwise it's plain grey information.
    public var warning: Bool
    /// More things need the user than fit: shown as "+1".
    public var extraCount = 0
}

public struct ServerItem: Equatable, Sendable, Identifiable {
    /// The server's name; also what its page is opened with.
    public var id: String
    public var serverId: String?
    public var summary: String?
    /// Runs on this Mac (a command) rather than at an address.
    public var local: Bool
    public var note: RowNote?
    public var name: String { id }
}

public struct ServersList: Equatable, Sendable {
    /// The shared list.
    public var shared: [ServerItem] = []
    /// Found in some accounts but not in the shared list.
    public var found: [ServerItem] = []
    public var isEmpty: Bool { shared.isEmpty && found.isEmpty }
}

public struct SearchHit: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// The page it's on: "MCP Servers", "Skills", "Accounts".
    public var detail: String
    public var place: Place
    /// For a server: it runs on this Mac.
    public var local = false
}

/// The top card of a server's page.
public struct ServerDetails: Equatable, Sendable {
    public struct Key: Equatable, Sendable, Identifiable {
        public var name: String
        public var saved: Bool
        public var id: String { name }
    }
    /// "Address" or "Command".
    public var label: String
    public var value: String
    /// Where accounts log in to it, when it isn't with a key.
    public var signIn: String?
    public var keys: [Key]
    public var serverId: String?
}

/// What to ask before a switch replaces something an account has.
public struct Confirmation: Equatable, Sendable {
    public var title: String
    public var message: String
    public var button: String = "Replace"

    public init(title: String, message: String, button: String = "Replace") {
        self.title = title; self.message = message; self.button = button
    }
}

extension Presenter {
    // MARK: Servers

    /// The shared version of a server as Claude writes it, if any account's copy has been worked out; else as listed.
    /// Claude's accounts come first: a Codex account's version is a translation ("codex" sorts before "default").
    static func sharedDefinition(_ id: String, name: String, _ i: DeckInput) -> JSONValue? {
        let tool = { (s: String) in i.scan.identity(s)?.tool ?? .claude }
        let slugs = i.report?.desired.keys.sorted() ?? []
        for slug in slugs.filter({ tool($0) == .claude }) + slugs.filter({ tool($0) != .claude }) {
            if let d = i.report?.desired[slug]?[name], d.catalogId == id, let c = d.canonical { return c }
        }
        return i.catalog?.servers[id]?.def
    }

    /// One account's row on a server's page. `id` is nil for a server that isn't in the shared list.
    public static func serverSwitch(name: String, id: String?, slug: String, _ i: DeckInput) -> AccountSwitch {
        guard let status = i.scan.status(slug) else { return AccountSwitch(.none("Not found")) }
        switch status.config.status {
        case .unreadable: return AccountSwitch(.none("Can't be read"))
        case .missing: return AccountSwitch(.none("Open \(app(slug, i)) with it once first"))
        case .ok: break
        }
        let actual = status.config.mcpServers[name]
        // A Codex server Ornetic leaves alone, or a shared one Codex can't take: no switch, just why.
        if let f = status.config.codex[name], !f.literalVariables.isEmpty, !f.chatGPTApp, f.unsupported == nil {
            return AccountSwitch(.none(CodexWords.onInCodex), detail: CodexWords.sentAsWritten(f.literalVariables))
        }
        if let why = status.config.leftAlone(name) ?? i.report?.desired[slug]?[name]?.unsupported {
            return AccountSwitch(.none(why))
        }
        if (i.scan.identity(slug)?.isAntigravity == true || i.scan.identity(slug)?.isGrok == true), actual == nil,
           let ps = i.pluginServers[slug]?.first(where: { $0.server == name }) {
            return AccountSwitch(.none("From \(ps.plugin) plugin"))
        }
        guard let id, let c = i.catalog, c.servers[id] != nil else {
            guard actual != nil else { return AccountSwitch(.none("Doesn't have it")) }
            let differs = foundDefinition(name, i)?.differs.contains(slug) ?? false
            return AccountSwitch(.none(differs ? "Has a different version" : "Has it"))
        }
        guard Deck.isExpressible(id, catalog: c) else { return AccountSwitch(.none("Use Edit to change")) }
        let row = i.report?.rows(for: slug).first { $0.name == name }
        let signIn = status.config.needsAuth.contains(name)
        let needsKey = row?.badges.contains { if case .unresolvedSecret = $0 { true } else { false } } ?? false
        func on(_ caption: String? = nil) -> AccountSwitch {
            let c = caption ?? (needsKey ? "Needs a key" : signIn ? "Needs a login" : nil)
            return AccountSwitch(.toggle(true, c, false), openClaude: signIn && caption == nil && !needsKey)
        }
        guard let row else {
            guard let actual else { return AccountSwitch(.toggle(false, nil, false)) }
            return separate(actual, id: id, name: name, slug: slug, i)
        }
        switch row.state {
        case .inSync, .matchesUnmanaged: return on()
        case .outdated, .missing:
            if i.report?.desired[slug]?[name]?.problem != nil { return AccountSwitch(.none("Can't be added until it's edited")) }
            return on("Update waiting")
        case .removedOutside: return AccountSwitch(.toggle(false, "Removed in \(app(slug, i))", false))
        case .editedOutside: return AccountSwitch(.replace("Changed in another app"))
        case .toRemove: return AccountSwitch(.toggle(false, "Update waiting", false))
        case .unmanaged:
            guard let actual = row.actual else { return AccountSwitch(.toggle(false, nil, false)) }
            if row.desired != nil { return AccountSwitch(.replace("Uses a different version")) }
            return separate(actual, id: id, name: name, slug: slug, i)
        }
    }

    /// An account that has a server of this name without sharing it.
    private static func separate(_ actual: JSONValue, id: String, name: String, slug: String, _ i: DeckInput) -> AccountSwitch {
        if let shared = sharedDefinition(id, name: name, i) {
            let same = i.scan.identity(slug)?.isGrok == true
                ? GrokBackend.equal(actual, shared)
                : Normalizer.equal(actual, shared)
            if same { return AccountSwitch(.toggle(false, "Added separately", false)) }
        }
        return AccountSwitch(.replace("Uses a different version"))
    }

    /// "Claude", "Codex" or "Antigravity": the app an account belongs to.
    static func app(_ slug: String, _ i: DeckInput) -> String { i.scan.identity(slug)?.tool.appName ?? "Claude" }

    /// Every account's row, Claude's first, then Codex's (which the page shows under a heading of their own).
    public static func serverAccounts(name: String, id: String?, _ i: DeckInput) -> [SwitchRow] {
        i.visible.map { a in
            SwitchRow(id: a.slug, name: Copy.name(a), loggedOut: i.scan.status(a.slug)?.kind == .notLoggedIn,
                      state: serverSwitch(name: name, id: id, slug: a.slug, i), tool: a.tool)
        }
    }

    /// Accounts "Turn On for All" would add this server to.
    public static func canTurnOnForAll(name: String, id: String?, _ i: DeckInput) -> [String] {
        serverAccounts(name: name, id: id, i).filter {
            if case .toggle(false, _, false) = $0.state.control { $0.state.enabled } else { false }
        }.map(\.id)
    }

    /// "Replace "linear" on "work"?"
    public static func replaceServerConfirmation(name: String, slug: String, _ i: DeckInput) -> Confirmation {
        var message = "The shared version takes the place of the one this account has. The old one is kept in a backup, and you can undo this."
        if let extra = extraAddressSettings(name: name, slug: slug, i) {
            message = "\(app(slug, i))'s version has extra settings in its address (\(extra.joined(separator: ", "))). The shared version doesn't, so replacing it may allow more. " + message
        }
        return Confirmation(title: "Replace “\(name)” on “\(i.name(slug))”?", message: message)
    }

    /// For a Codex or Grok Build account: the names of settings in its version's address that the shared version's address
    /// lacks (`?project_ref=…&read_only=…`). Only the names, never their values. nil when there are none.
    static func extraAddressSettings(name: String, slug: String, _ i: DeckInput) -> [String]? {
        guard let tool = i.scan.identity(slug)?.tool, tool == .codex || tool == .grok,
              let mine = i.scan.status(slug)?.config.mcpServers[name],
              let id = serverId(named: name, i), let shared = sharedDefinition(id, name: name, i) else { return nil }
        func names(_ d: JSONValue) -> Set<String> {
            guard let u = d.objectValue?["url"]?.stringValue, let items = URLComponents(string: u)?.queryItems else { return [] }
            return Set(items.map(\.name).filter { !$0.isEmpty && !Masking.looksSecret($0) })
        }
        let extra = names(mine).subtracting(names(shared)).sorted()
        return extra.isEmpty ? nil : extra
    }

    /// The shared list's id for a server name, if it's in the list.
    public static func serverId(named name: String, _ i: DeckInput) -> String? {
        guard let c = i.catalog else { return nil }
        return c.sortedServerIDs.first { c.servers[$0]?.name == name }
    }

    /// "Remove "linear"?"
    public static func removeServerConfirmation(name: String, id: String, _ i: DeckInput) -> Confirmation {
        let on = i.catalog.map { Deck.accounts(for: id, catalog: $0, slugs: i.keptInStep) } ?? []
        let who = on.isEmpty ? "No account has it yet."
            : on.count == 1 ? "It's on \(i.called(on[0]))."
            : "It's on \(Copy.count(on.count, "account")) (\(i.names(on)))."
        let codex = on.filter { i.scan.identity($0)?.isCodex == true }
        let grok = on.filter { i.scan.identity($0)?.isGrok == true }
        let agy = on.filter { i.scan.identity($0)?.isAntigravity == true }
        let claude = on.filter { i.scan.identity($0)?.isClaude == true }
        // Only where Codex has the shared version: the ChatGPT app reads the default Codex's file too.
        var included: [String] = []
        if !codex.isEmpty {
            included.append(i.env.chatGPTApp != nil && codex.contains("codex") ? "Codex and the ChatGPT app" : "Codex")
        }
        if !grok.isEmpty { included.append("Grok Build") }
        if !agy.isEmpty { included.append("Antigravity") }
        let removed: String = switch included.count {
        case 0: "It's removed from every account."
        case 1: "It's removed from every account, including \(included[0])."
        default: "It's removed from every account, including \(included.dropLast().joined(separator: ", ")) and \(included.last!)."
        }
        let rules = claude.isEmpty ? "" : " Connector logins for \(name) and permission rules like mcp__\(name)__* stop working there."
        return Confirmation(title: "Remove “\(name)”?",
                            message: "\(removed) \(who)\(rules) You can undo this.",
                            button: "Remove")
    }

    /// What a server's page says about it. Only what's safe to show: never a key, a header or a full command line.
    public static func serverDetails(name: String, id: String?, _ i: DeckInput) -> ServerDetails? {
        let def: JSONValue
        var keys: [ServerDetails.Key] = []
        if let id, let s = i.catalog?.servers[id] {
            def = s.def
            // Which accounts still lack a key is worked out per account; here a key counts as saved unless one does.
            let lacking = missingKeys(i)[name] != nil
            keys = Catalog.referencedVariables(in: s.def).filter { !Catalog.hasDefault($0, in: s.def) }.sorted().map {
                ServerDetails.Key(name: $0, saved: !lacking || i.secrets.contains($0))
            }
        } else if let f = foundDefinition(name, i) {
            def = f.def
        } else if let a = i.visible.first(where: { i.scan.status($0.slug)?.config.mcpServers[name] != nil }),
                  let d = i.scan.status(a.slug)?.config.mcpServers[name] {
            // Only Codex has it, in a form no other account can take (the ChatGPT app's, or one Claude can't use).
            def = d
        } else { return nil }
        let local = isLocal(def)
        return ServerDetails(label: local ? "Command" : "Address",
                             value: serverSummary(def) ?? (local ? "Runs on this Mac" : "Remote server"),
                             signIn: local || !keys.isEmpty ? nil : "In \(appChoices(i))",
                             keys: keys, serverId: id)
    }

    /// For a server that's only in some accounts: the version most of them have, who has it, and who has another.
    public static func foundDefinition(_ name: String, _ i: DeckInput) -> (def: JSONValue, has: [String], differs: [String])? {
        var counts: [String: (def: JSONValue, slugs: [String], first: Int)] = [:]
        var n = 0
        // Claude's accounts first, so a tie goes to Claude's version; Codex copies that can't be shared don't count.
        for a in Deck.claudeFirst(i.visible, by: \.tool) {
            guard let st = i.scan.status(a.slug), case .ok = st.config.status, let def = st.config.mcpServers[name],
                  st.config.canJoinList(name) else { continue }
            n += 1
            counts[Normalizer.hash(def), default: (def, [], n)].slugs.append(a.slug)
        }
        guard let best = counts.values.max(by: { $0.slugs.count != $1.slugs.count ? $0.slugs.count < $1.slugs.count : $0.first > $1.first }) else { return nil }
        let others = counts.values.filter { $0.first != best.first }.flatMap(\.slugs)
        return (best.def, best.slugs, others)
    }

    /// The servers page: the shared list, then servers found only in some accounts.
    public static func serversList(_ i: DeckInput) -> ServersList {
        var out = ServersList()
        var listed = Set<String>()
        if let c = i.catalog {
            let keys = missingKeys(i), bad = invalid(i)
            let review = Dictionary(reviewItems(i).filter { $0.kind != .extra }.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            let waiting = Set(syncChange(i).map { Deck.writes($0).map(\.name) } ?? [])
            for id in c.sortedServerIDs {
                let s = c.servers[id]!
                guard listed.insert(s.name).inserted else { continue }
                out.shared.append(ServerItem(id: s.name, serverId: id, summary: serverSummary(s.def), local: isLocal(s.def),
                                             note: rowNote(name: s.name, id: id, i, keys: keys, bad: bad, review: review, waiting: waiting)))
            }
        }
        var found: [String: [String]] = [:]
        var defs: [String: JSONValue] = [:]
        for a in i.visible {
            for (name, def) in i.scan.status(a.slug)?.config.mcpServers ?? [:] where !listed.contains(name) && !name.hasPrefix("plugin:") {
                found[name, default: []].append(a.slug)
                if defs[name] == nil { defs[name] = def }
            }
        }
        let total = i.visible.count
        for name in found.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let slugs = found[name]!
            let text = slugs.count == total && total > 1 ? "On every account"
                : slugs.count <= 2 ? "Only on \(i.called(slugs))"
                : "On \(slugs.count) of \(total) accounts"
            out.found.append(ServerItem(id: name, serverId: nil, summary: defs[name].flatMap(serverSummary), local: defs[name].map(isLocal) ?? false,
                                        note: RowNote(text: text, warning: false)))
        }
        return out
    }

    static func isLocal(_ def: JSONValue) -> Bool { def.objectValue?["url"] == nil }

    /// The note for one shared server's row.
    public static func rowNote(name: String, id: String, _ i: DeckInput) -> RowNote? {
        let review = Dictionary(reviewItems(i).filter { $0.kind != .extra }.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        return rowNote(name: name, id: id, i, keys: missingKeys(i), bad: invalid(i), review: review,
                       waiting: Set(syncChange(i).map { Deck.writes($0).map(\.name) } ?? []))
    }

    static func rowNote(name: String, id: String, _ i: DeckInput, keys: [String: [String]], bad: [String: String],
                        review: [String: Deck.ReviewItem], waiting: Set<String>) -> RowNote? {
        let rows = serverAccounts(name: name, id: id, i)
        func who(_ slugs: [String]) -> String { slugs.count == 1 ? i.called(slugs[0]) : "\(slugs.count) accounts" }
        var warnings: [String] = []
        if bad[name] != nil { warnings.append("Can't be added") }
        if keys[name] != nil { warnings.append("Needs a key") }
        let signIn = rows.filter { $0.state.isOn && i.scan.status($0.id)?.config.needsAuth.contains(name) == true }.map(\.id)
        if !signIn.isEmpty { warnings.append("Needs a login on \(who(signIn))") }
        if let r = review[name] {
            warnings.append("\(r.kind == .removedOutside ? "Removed" : changedElsewhere(r, i) ? "Changed" : "Different") on \(who(r.slugs))")
        }
        if waiting.contains(name) { warnings.append("Update waiting") }
        if let first = warnings.first { return RowNote(text: first, warning: true, extraCount: warnings.count - 1) }

        if !Deck.isExpressible(id, catalog: i.catalog ?? Catalog()) { return RowNote(text: "Different on some accounts", warning: false) }
        let different = rows.filter { if case .replace = $0.state.control { true } else { false } }.map(\.id)
        if !different.isEmpty { return RowNote(text: "Different on \(who(different))", warning: false) }
        // A Codex account that has the server but no switch for it (Codex sends it as written) still has it.
        let listed = Set(Deck.accounts(for: id, catalog: i.catalog ?? Catalog(), slugs: i.keptInStep))
        let held = Set(rows.filter {
            if case .none = $0.state.control { ($0.tool == .codex || $0.tool == .grok) && listed.contains($0.id) && i.scan.status($0.id)?.config.mcpServers[name] != nil } else { false }
        }.map(\.id))
        let counted = rows.filter { if case .toggle = $0.state.control { true } else { held.contains($0.id) } }
        let on = counted.filter { $0.state.isOn || held.contains($0.id) }.map(\.id), off = counted.filter { !$0.state.isOn && !held.contains($0.id) }.map(\.id)
        if off.isEmpty { return nil }
        if on.isEmpty { return RowNote(text: "Not on any account", warning: false) }
        if on.count == 1 && counted.count > 2 { return RowNote(text: "Only on \(i.called(on[0]))", warning: false) }
        if off.count == 1 { return RowNote(text: "Not on \(i.called(off[0]))", warning: false) }
        if off.count == 2 { return RowNote(text: "Not on \(i.called(off[0])) or \(i.called(off[1]))", warning: false) }
        return RowNote(text: "\(on.count) of \(counted.count) accounts", warning: false)
    }

    // MARK: Shared folders and files

    /// "skill", "agent", "command"; nil for the single files.
    static func singular(_ item: String) -> String? {
        ["skills": "skill", "agents": "agent", "commands": "command"][item]
    }

    /// One account's row on the Skills, Agents, Commands, Claude Settings or Instructions page.
    public static func folderSwitch(_ item: String, slug: String, _ i: DeckInput) -> AccountSwitch {
        let noun = itemName(item)
        if let id = i.scan.identity(slug), !id.isClaude {
            if id.isCodex, let c = i.shared.codex[slug], let s = codexFolderSwitch(item, c, i) { return s }
            if id.isGrok, let g = i.shared.grok[slug], let s = grokFolderSwitch(item, g, i) { return s }
            if id.isAntigravity, let a = i.shared.antigravity[slug], let s = antigravityFolderSwitch(item, a) { return s }
            return AccountSwitch(.none("\(id.tool.appName) doesn't use the shared \(noun)"), enabled: false)
        }
        let status = i.shared.status[slug]?[item] ?? .notInSource
        guard i.shared.available.contains(item), status != .notInSource else {
            return AccountSwitch(.toggle(false, "No shared \(noun) yet", false), enabled: false)
        }
        if status == .source {
            return AccountSwitch(.toggle(true, "The shared \(noun) are kept in this account", false), enabled: false)
        }
        switch status {
        case .shared: return AccountSwitch(.toggle(true, nil, false))
        case .missing: return AccountSwitch(.toggle(false, nil, false))
        case .ownIdentical: return AccountSwitch(.toggle(false, "Has a separate copy", false))
        case .ownDifferent:
            guard let one = singular(item) else { return AccountSwitch(.toggle(false, "Has different \(noun)", true)) }
            let n = i.shared.ownCount[slug]?[item] ?? 0
            if n == 0 { return AccountSwitch(.toggle(false, "Has a separate copy", false)) }
            return AccountSwitch(.toggle(false, "Has \(Copy.count(n, one)) of its own", true))
        case .sharedElsewhere: return AccountSwitch(.toggle(false, "Comes from another folder", true))
        case .broken: return AccountSwitch(.toggle(false, "Its link is broken", true))
        case .source, .notInSource: return AccountSwitch(.toggle(false, nil, false), enabled: false)
        }
    }

    /// Claude's accounts. Codex's are in `codexFolderAccounts`.
    public static func folderAccounts(_ item: String, _ i: DeckInput) -> [SwitchRow] {
        i.visible.filter(\.isClaude).map { a in
            SwitchRow(id: a.slug, name: Copy.name(a), loggedOut: i.scan.status(a.slug)?.kind == .notLoggedIn,
                      state: folderSwitch(item, slug: a.slug, i))
        }
    }

    /// Codex's accounts on the Skills page, and on the Instructions page once there are shared instructions.
    /// None on the other pages: Codex doesn't use shared agents, commands or Claude settings.
    public static func codexFolderAccounts(_ item: String, _ i: DeckInput) -> [SwitchRow] {
        i.visible.filter(\.isCodex).compactMap { a in
            guard let c = i.shared.codex[a.slug], let state = codexFolderSwitch(item, c, i) else { return nil }
            return SwitchRow(id: a.slug, name: Copy.name(a), loggedOut: i.scan.status(a.slug)?.kind == .notLoggedIn, state: state, tool: .codex)
        }
    }

    /// Grok Build's accounts on the Skills, Agents, and Instructions pages.
    public static func grokFolderAccounts(_ item: String, _ i: DeckInput) -> [SwitchRow] {
        i.visible.filter(\.isGrok).compactMap { a in
            guard let g = i.shared.grok[a.slug], let state = grokFolderSwitch(item, g, i) else { return nil }
            return SwitchRow(id: a.slug, name: Copy.name(a), loggedOut: i.scan.status(a.slug)?.kind == .notLoggedIn, state: state, tool: .grok)
        }
    }

    /// A Grok Build account's switch for shared skills, agents, or instructions.
    static func grokFolderSwitch(_ item: String, _ g: GrokShared, _ i: DeckInput) -> AccountSwitch? {
        switch item {
        case "skills":
            let c = g.skills
            if let why = c.folderProblem { return AccountSwitch(.none(why), enabled: false) }
            if c.sharedCount == 0 { return AccountSwitch(.toggle(false, "No shared skills yet", false), enabled: false) }
            if c.skillsOn {
                let n = c.missing.count
                return AccountSwitch(.toggle(true, n == 0 ? nil : "\(Copy.count(n, "new shared skill")) not added yet", false))
            }
            return AccountSwitch(.toggle(false, nil, c.emptyInTheWay > 0))
        case "agents":
            let a = g.agents
            if let why = a.folderProblem { return AccountSwitch(.none(why), enabled: false) }
            if a.sharedCount == 0 { return AccountSwitch(.toggle(false, "No shared agents yet", false), enabled: false) }
            if a.agentsOn {
                let n = a.missing.count
                return AccountSwitch(.toggle(true, n == 0 ? nil : "\(Copy.count(n, "new shared agent")) not added yet", false))
            }
            return AccountSwitch(.toggle(false, nil, false))
        case "CLAUDE.md":
            guard i.shared.available.contains("CLAUDE.md") else { return nil }
            let detail = g.otherInstructions ? "Grok Build also reads CLAUDE.md in this folder." : nil
            switch g.instructions {
            case .shared: return AccountSwitch(.toggle(true, nil, false), detail: detail)
            case .missing: return AccountSwitch(.toggle(false, nil, false), detail: detail)
            case .ownIdentical: return AccountSwitch(.toggle(false, "Has a separate copy", false), detail: detail)
            case .ownDifferent: return AccountSwitch(.toggle(false, "Has different instructions", true), detail: detail)
            case .sharedElsewhere: return AccountSwitch(.toggle(false, "Comes from another folder", true), detail: detail)
            case .broken: return AccountSwitch(.toggle(false, "Its link is broken", true), detail: detail)
            case .source, .notInSource: return nil
            }
        default:
            return nil
        }
    }

    /// Antigravity's accounts on the Skills page.
    public static func antigravityFolderAccounts(_ item: String, _ i: DeckInput) -> [SwitchRow] {
        i.visible.filter(\.isAntigravity).compactMap { a in
            guard let c = i.shared.antigravity[a.slug], let state = antigravityFolderSwitch(item, c) else { return nil }
            return SwitchRow(id: a.slug, name: Copy.name(a), loggedOut: i.scan.status(a.slug)?.kind == .notLoggedIn, state: state, tool: .antigravity)
        }
    }

    static func antigravityFolderSwitch(_ item: String, _ c: CodexShared) -> AccountSwitch? {
        guard item == "skills" else { return nil }
        if let why = c.folderProblem { return AccountSwitch(.none(why), enabled: false) }
        if c.sharedCount == 0 { return AccountSwitch(.toggle(false, "No shared skills yet", false), enabled: false) }
        if c.skillsOn {
            let n = c.missing.count
            return AccountSwitch(.toggle(true, n == 0 ? nil : "\(Copy.count(n, "new shared skill")) not added yet", false))
        }
        return AccountSwitch(.toggle(false, nil, c.emptyInTheWay > 0))
    }

    /// A Codex account's switch for the shared skills or instructions. Nil where Codex has no switch.
    static func codexFolderSwitch(_ item: String, _ c: CodexShared, _ i: DeckInput) -> AccountSwitch? {
        switch item {
        case "skills":
            if let why = c.folderProblem { return AccountSwitch(.none(why), enabled: false) }
            if c.sharedCount == 0 { return AccountSwitch(.toggle(false, "No shared skills yet", false), enabled: false) }
            if c.skillsOn {
                let n = c.missing.count
                return AccountSwitch(.toggle(true, n == 0 ? nil : "\(Copy.count(n, "new shared skill")) not added yet", false))
            }
            return AccountSwitch(.toggle(false, nil, c.emptyInTheWay > 0))
        case "CLAUDE.md":
            guard i.shared.available.contains("CLAUDE.md") else { return nil }
            let detail = c.otherInstructions ? "Codex is using another instructions file in this folder." : nil
            switch c.instructions {
            case .shared: return AccountSwitch(.toggle(true, nil, false), detail: detail)
            case .missing: return AccountSwitch(.toggle(false, nil, false), detail: detail)
            case .ownIdentical: return AccountSwitch(.toggle(false, "Has a separate copy", false), detail: detail)
            case .ownDifferent: return AccountSwitch(.toggle(false, "Has different instructions", true), detail: detail)
            case .sharedElsewhere: return AccountSwitch(.toggle(false, "Comes from another folder", true), detail: detail)
            case .broken: return AccountSwitch(.toggle(false, "Its link is broken", true), detail: detail)
            case .source, .notInSource: return nil
            }
        default:
            return nil
        }
    }

    /// What to ask before sharing replaces what an account has. nil when there's nothing to lose.
    public static func shareConfirmation(_ item: String, slug: String, _ i: DeckInput) -> Confirmation? {
        guard folderSwitch(item, slug: slug, i).asksBeforeOn else { return nil }
        let noun = itemName(item)
        let title = "Replace the \(noun) on “\(i.name(slug))”?"
        if item == "skills", let c = i.shared.codex[slug] ?? i.shared.grok[slug]?.skills ?? i.shared.antigravity[slug] {
            let n = c.emptyInTheWay
            let app = i.scan.identity(slug)?.tool.appName ?? "Codex"
            return Confirmation(title: "Replace empty folders on “\(i.name(slug))”?",
                                message: "\(app)'s skills folder has \(Copy.count(n, "empty folder")) in the way of shared skills. \(n == 1 ? "It's" : "They're") replaced with links. You can undo this.")
        }
        let nonClaudeInstructions = item == "CLAUDE.md" ? (i.shared.codex[slug]?.instructions ?? i.shared.grok[slug]?.instructions) : nil
        switch nonClaudeInstructions ?? i.shared.status[slug]?[item] ?? .notInSource {
        case .sharedElsewhere:
            return Confirmation(title: title, message: "This account gets its \(noun) from another folder. It will use the shared ones instead. You can undo this.")
        case .broken:
            return Confirmation(title: title, message: "Its link to another folder is broken. It will use the shared \(noun) instead. You can undo this.")
        default:
            if let one = singular(item) {
                let n = i.shared.ownCount[slug]?[item] ?? 0
                return Confirmation(title: title, message: "Its \(Copy.count(n, one)) will be moved to a backup. You can undo this.")
            }
            let diff = i.shared.difference[slug]?[item].map { $0 + " " } ?? ""
            return Confirmation(title: title, message: diff + "The old file is kept in a backup, and you can undo this.")
        }
    }

    /// Under a page's title.
    public static func blurb(_ page: SetupPage) -> String {
        switch page {
        case .servers: "The servers your accounts can use. Add one here and every account gets it."
        case .skills: "Accounts you turn on share these skills."
        case .plugins: "Plugins every account using a settings file should have, and what's missing."
        case .agents: "Accounts you turn on share these agents."
        case .commands: "Accounts you turn on share these commands."
        case .settings: "Accounts you turn on share one Claude settings file."
        case .instructions: "Accounts you turn on share the same instructions."
        }
    }

    // MARK: Attention

    /// Whether a sidebar page gets a warning mark.
    public static func pageNeedsAttention(_ i: DeckInput, _ page: SetupPage) -> Bool {
        if page == .plugins { return i.plugins.needsAttention || !Findings.codexPlugins(i.codexPlugins).isEmpty || !Findings.grokPlugins(i.grokPlugins).isEmpty }
        if page == .servers {
            if let card = serversCard(i), card.tone == .attention || card.tone == .failed { return true }
            return serversList(i).shared.contains { $0.note?.warning == true }
        }
        // A link to something that isn't there to share any more isn't something this window can act on.
        return page.items.contains { item in
            i.shared.available.contains(item) && i.visible.contains { a in
                let status: LinkStatus? = switch a.tool {
                case .claude: i.shared.status[a.slug]?[item]
                case .codex: item == "CLAUDE.md" ? i.shared.codex[a.slug]?.instructions : nil
                case .grok: item == "CLAUDE.md" ? i.shared.grok[a.slug]?.instructions : nil
                case .antigravity: nil
                }
                if case .broken = status { return true } else { return false }
            }
        }
    }

    // MARK: Search

    /// Servers, skills, agents, commands and accounts whose name contains `query`.
    public static func search(_ i: DeckInput, _ query: String) -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        func match(_ s: String) -> Bool { s.localizedStandardContains(q) }
        var hits: [SearchHit] = []
        if match("Local API") { hits.append(SearchHit(id: "local-api", title: "Local API", detail: "Service", place: .item(.localAPI))) }
        for page in SetupPage.sidebar where match(page.title) {
            hits.append(SearchHit(id: "page/\(page.rawValue)", title: page.title, detail: "", place: .item(.page(page))))
        }
        let list = serversList(i)
        for s in list.shared + list.found where match(s.name) || (s.summary.map(match) ?? false) {
            hits.append(SearchHit(id: "server/\(s.name)", title: s.name, detail: SetupPage.servers.title, place: .server(s.name), local: s.local))
        }
        for page in [SetupPage.skills, .agents, .commands] {
            for name in i.shared.entries[page.rawValue] ?? [] where match(name) {
                hits.append(SearchHit(id: "\(page.rawValue)/\(name)", title: name, detail: page.title, place: .item(.page(page))))
            }
        }
        for a in i.visible where match(Copy.name(a)) || match(Copy.login(i.scan.status(a.slug))) {
            hits.append(SearchHit(id: "account/\(a.slug)", title: Copy.name(a), detail: "Accounts", place: .item(.account(a.slug))))
        }
        return hits
    }
}

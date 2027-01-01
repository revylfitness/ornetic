import Foundation
import ProfileKit

/// Everything the main screen is drawn from, read in one pass.
public struct DeckInput: Sendable, Equatable {
    public var env: PDEnvironment
    public var scan: MachineScan
    public var catalog: Catalog?
    public var report: DriftReport?
    public var settings: AppSettings
    /// Newest first.
    public var plans: [ChangePlan]
    public var journal: [JournalEntry]
    /// "name" (shared) or "slug/name" (one account).
    public var secrets: Set<String>
    public var pluginServers: [String: [PluginServer]]
    /// The shared files: where they live and how each account uses them.
    public var shared: SharedFiles
    /// The accounts there the first time the app ran (`KnownAccounts`). Nil until then: no account counts as new.
    public var knownAccounts: Set<String>?
    /// Plugin sync: what's listed, what's installed where, and past runs.
    public var codexPlugins: CodexPluginReport = .init()
    public var grokPlugins: GrokPluginReport = .init()
    public var grokAccountPlugins: [String: [GrokPluginInfo]] = [:]
    public var antigravityPlugins: [String: [AntigravityPluginInfo]] = [:]
    public var plugins: PluginSyncSnapshot

    public init(env: PDEnvironment, scan: MachineScan, catalog: Catalog?, report: DriftReport?, settings: AppSettings,
                plans: [ChangePlan] = [], journal: [JournalEntry] = [], secrets: Set<String> = [], pluginServers: [String: [PluginServer]] = [:],
                shared: SharedFiles? = nil, knownAccounts: Set<String>? = nil, plugins: PluginSyncSnapshot = .empty, codexPlugins: CodexPluginReport = .init(),
                grokPlugins: GrokPluginReport = .init(), grokAccountPlugins: [String: [GrokPluginInfo]] = [:],
                antigravityPlugins: [String: [AntigravityPluginInfo]] = [:]) {
        self.env = env; self.scan = scan; self.catalog = catalog; self.report = report; self.settings = settings
        self.plans = plans; self.journal = journal; self.secrets = secrets; self.pluginServers = pluginServers
        self.shared = shared ?? SharedFiles(folder: env.defaultFolder)
        self.knownAccounts = knownAccounts
        self.plugins = plugins; self.codexPlugins = codexPlugins; self.grokPlugins = grokPlugins
        self.grokAccountPlugins = grokAccountPlugins; self.antigravityPlugins = antigravityPlugins
    }

    /// Reads the machine. `catalogOverride` computes the report for a server list that isn't saved yet.
    public static func load(env: PDEnvironment, runner: ClaudeRunning, store: SecretStore, probes: Probes, catalogOverride: Catalog? = nil) -> DeckInput {
        var reg = Registry.load(env)
        let scan = MachineScan.run(env, registry: &reg, probes: probes)
        let catalog = catalogOverride ?? Catalog.load(env)
        let secrets = Set(store.list().map { r in r.identitySlug.map { "\($0)/\(r.name)" } ?? r.name })
        var plugins: [String: [PluginServer]] = [:]
        var agyPlugins: [String: [AntigravityPluginInfo]] = [:]
        var grokAcctPlugins: [String: [GrokPluginInfo]] = [:]
        for i in scan.identities {
            if i.isAntigravity {
                let r = AntigravityPlugins.read(folder: i.dir)
                plugins[i.slug] = r.pluginServers
                agyPlugins[i.slug] = r.plugins
            } else if i.isGrok {
                let r = GrokPlugins.read(folder: i.dir)
                plugins[i.slug] = r.pluginServers
                grokAcctPlugins[i.slug] = r.plugins
            } else {
                plugins[i.slug] = PluginInventory.read(identity: i).pluginServers
            }
        }
        let report = catalog.map { report(env: env, scan: scan, catalog: $0, runner: runner, secrets: secrets, plugins: plugins) }
        let journal = Journal(url: env.journalFile).entries()
        let orgManaged = scan.identities.contains { scan.status($0.slug)?.settings.orgManaged == true }
        return DeckInput(env: env, scan: scan, catalog: catalog, report: report, settings: AppSettings.load(env),
                         plans: newestFirst(ChangePlan.all(env), journal: journal),
                         journal: journal, secrets: secrets, pluginServers: plugins,
                         shared: SharedFiles.read(env: env, identities: scan.identities),
                         knownAccounts: KnownAccounts.load(env),
                         plugins: PluginSyncSnapshot.build(env: env, runner: runner, orgManaged: orgManaged, now: Date()),
                         codexPlugins: CodexPluginReport.read(env), grokPlugins: GrokPluginReport.read(env),
                         grokAccountPlugins: grokAcctPlugins, antigravityPlugins: agyPlugins)
    }

    /// Newest first. The history file is append-only, so its order breaks ties between changes made in the same second.
    public static func newestFirst(_ plans: [ChangePlan], journal: [JournalEntry]) -> [ChangePlan] {
        var last: [String: Int] = [:]
        for (n, e) in journal.enumerated() { last[e.planId] = n }
        return plans.sorted { a, b in
            let da = a.appliedAt ?? a.createdAt, db = b.appliedAt ?? b.createdAt
            if da != db { return da > db }
            // Saved dates keep whole seconds: within one second, the apply time to the millisecond, then the journal.
            if let ma = a.appliedMillis, let mb = b.appliedMillis, ma != mb { return ma > mb }
            return (last[a.id] ?? -1) > (last[b.id] ?? -1)
        }
    }

    public static func report(env: PDEnvironment, scan: MachineScan, catalog: Catalog, runner: ClaudeRunning, secrets: Set<String>,
                              plugins: [String: [PluginServer]]) -> DriftReport {
        PlanBuilder.driftReport(env: env, scan: scan, catalog: catalog, canonicalizer: Canonicalizer(runner: runner, env: env),
                                pluginServers: plugins,
                                unresolved: { slug, _, def in
                                    EnvHelper.neededKeys(def, tool: scan.identity(slug)?.tool ?? .claude).filter {
                                        !secrets.contains("\(slug)/\($0)") && !secrets.contains($0)
                                    }
                                })
    }

    /// Accounts that aren't hidden: Claude's first, then Codex's, so every page lists them in the same order.
    public var visible: [Identity] { Deck.claudeFirst(scan.identities.filter { !settings.isHidden($0.slug) }, by: \.tool) }
    public var hiddenCount: Int { scan.identities.filter { settings.hiddenAccounts.contains($0.slug) }.count }
    public func identity(_ slug: String) -> Identity? { scan.identities.first { $0.slug == slug } }
    public func name(_ slug: String) -> String { identity(slug).map(Copy.name) ?? slug }

    /// An account's name inside a sentence. A name that is only a number would read as a count
    /// ("Needs a login on 2"), so it is spelled out: "account 2", or "Account 2" to start a sentence.
    public func called(_ slug: String, first: Bool = false) -> String {
        let n = name(slug)
        guard !n.isEmpty, n.allSatisfy(\.isNumber) else { return n }
        return (first ? "Account " : "account ") + n
    }

    public func names(_ slugs: [String]) -> String { called(slugs) }

    /// Several accounts' names inside a sentence: "work and account 2".
    public func called(_ slugs: [String], first: Bool = false) -> String {
        Copy.list(slugs.enumerated().map { called($0.element, first: first && $0.offset == 0) })
    }
    /// Whether `other` shows exactly the same thing, whenever it was read.
    public func sameContent(as other: DeckInput) -> Bool {
        var o = other
        o.scan.scannedAt = scan.scannedAt
        return self == o
    }

    public var keptInStep: [String] { catalog.map { c in visible.map(\.slug).filter { c.profiles[$0] != nil } } ?? [] }
    public var isFirstRun: Bool { (catalog?.servers.isEmpty ?? true) }
}

// MARK: - Output types

public enum Intent: Equatable, Sendable {
    case useAll, sync, review, history, addServer, addAccount
    case addKey(serverId: String), editServer(serverId: String)
    case openAccount(slug: String), accountDetails(slug: String), logIn(slug: String)
    case undo(planId: String)
    /// Add the shared skills a Codex account doesn't have yet.
    case codexSkills(slug: String)
    /// Add the shared skills a Grok Build account doesn't have yet.
    case grokSkills(slug: String)
    /// Add the shared agents a Grok Build account doesn't have yet.
    case grokAgents(slug: String)
    /// Add the shared skills an Antigravity account doesn't have yet.
    case antigravitySkills(slug: String)
}

public struct StatusLine: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case good, start, attention, failed }
    public var text: String
    public var button: String?
    public var intent: Intent?
    public var allGood: Bool
    /// The sentence without its leading check mark, for screens that draw their own symbol.
    public var message: String { text.hasPrefix("✓ ") ? String(text.dropFirst(2)) : text }
    public var tone: Tone {
        if allGood { return .good }
        switch intent {
        case .history?: return .failed
        case .useAll?, .addServer?: return .start
        default: return .attention
        }
    }
}

public struct AccountRow: Equatable, Sendable, Identifiable {
    public enum Primary: Equatable, Sendable { case open, logIn }
    public var id: String
    public var name: String
    public var detail: String
    public var colorIndex: Int
    public var primary: Primary
    public var note: String?
    public var keptInStep: Bool
    public var openSessions: Int
    /// "Separate settings" when some shared files aren't shared with this account.
    public var separate: String? = nil
    public var tool: Identity.Tool = .claude
}

public struct ServerRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var detail: String?
    public var usesKeys: Bool
    public var button: String?
    public var intent: Intent?
    /// Can't be shown as "every account / only some" (per-account values or a duplicate name).
    public var readOnly: Bool
    public var problem: Bool
    /// What it is when nothing's wrong: "mcp.linear.app", "@upstash/context7-mcp".
    public var summary: String? = nil
}

public struct ReviewRow: Equatable, Sendable, Identifiable {
    public var item: Deck.ReviewItem
    public var text: String
    public var choices: [(decision: Deck.Decision, title: String)]
    public var id: String { item.id }
    public static func == (a: ReviewRow, b: ReviewRow) -> Bool {
        a.item == b.item && a.text == b.text && a.choices.map(\.title) == b.choices.map(\.title)
    }
}

public struct OpenMenuItem: Equatable, Sendable, Identifiable {
    public var title: String
    /// nil = "Choose Folder…"
    public var path: String?
    public var id: String { path ?? "choose" }
}

// MARK: - Presenter

public enum Presenter {
    /// What Sync would do right now, or nil if nothing.
    public static func syncChange(_ i: DeckInput, only: Set<String>? = nil) -> ChangePlan? {
        guard let r = i.report, !i.isFirstRun else { return nil }
        let p = Deck.syncPlan(scan: i.scan, report: r, only: only ?? Set(i.keptInStep))
        return Deck.writes(p).isEmpty ? nil : p
    }

    public static func reviewItems(_ i: DeckInput) -> [Deck.ReviewItem] {
        Deck.reviewItems(scan: i.scan, report: i.report, catalog: i.catalog, settings: i.settings)
    }

    /// The most recent change, if it didn't finish and Sync would still have work on those accounts.
    public static func failedSlugs(_ i: DeckInput) -> (plan: ChangePlan, slugs: [String])? {
        guard let last = i.plans.first(where: { [.applied, .partial, .failed].contains($0.status) }),
              last.status != .applied else { return nil }
        var slugs: [String] = []
        for e in i.journal where e.planId == last.id && e.status == .failed && !slugs.contains(e.identitySlug) { slugs.append(e.identitySlug) }
        if slugs.isEmpty { slugs = last.identitySlugs }
        let pending = Set(syncChange(i).map { Deck.writes($0).map(\.identitySlug) } ?? [])
        let still = slugs.filter { pending.contains($0) && !i.settings.isHidden($0) }
        return still.isEmpty ? nil : (last, still)
    }

    /// Servers that need a key on some visible, kept-in-step account: name → accounts.
    public static func missingKeys(_ i: DeckInput) -> [String: [String]] {
        var out: [String: [String]] = [:]
        guard let r = i.report else { return out }
        for slug in i.keptInStep {
            for row in r.rows(for: slug) where row.badges.contains(where: { if case .unresolvedSecret = $0 { true } else { false } }) && row.catalogId != nil {
                out[row.name, default: []].append(slug)
            }
        }
        return out
    }

    /// Servers whose shared version can't be added: name → reason.
    public static func invalid(_ i: DeckInput) -> [String: String] {
        var out: [String: String] = [:]
        for slug in i.keptInStep { for (n, d) in i.report?.desired[slug] ?? [:] { if let p = d.problem { out[n] = Copy.scrub(p) } } }
        return out
    }

    public static func statusLine(_ i: DeckInput) -> StatusLine { statusLine(i, extras: true) }

    /// `extras` false leaves out servers that are only on some accounts (the new window lists those itself).
    public static func statusLine(_ i: DeckInput, extras: Bool) -> StatusLine {
        let visible = i.visible
        if i.isFirstRun {
            let n = visible.filter { if case .ok = i.scan.status($0.slug)?.config.status { true } else { false } }.count
            let m = Deck.distinctServerNames(scan: i.scan, settings: i.settings).count
            if m == 0 { return StatusLine(text: "Found \(Copy.count(n, "account")). Add a server to share it with every account.", button: "Add Server…", intent: .addServer, allGood: false) }
            return StatusLine(text: "Found \(Copy.count(n, "account")) using \(m) different \(m == 1 ? "server" : "servers").",
                              button: m == 1 ? "Use it on every account" : "Use all \(m) on every account", intent: .useAll, allGood: false)
        }
        if let f = failedSlugs(i) {
            return StatusLine(text: "Couldn't update \(f.slugs.count == 1 ? i.called(f.slugs[0]) : "\(f.slugs.count) (\(i.names(f.slugs)))").",
                              button: "Details", intent: .history, allGood: false)
        }
        if let s = syncChange(i) {
            return StatusLine(text: syncSentence(s, i), button: s.title, intent: .sync, allGood: false)
        }
        if let item = reviewItems(i).first(where: { extras || $0.kind != .extra }) {
            return StatusLine(text: reviewSentence(item, i), button: "Review", intent: .review, allGood: false)
        }
        if let (name, _) = missingKeys(i).sorted(by: { $0.key < $1.key }).first, let id = i.catalog?.serverID(named: name) {
            return StatusLine(text: "\(name) needs a key.", button: "Add Key", intent: .addKey(serverId: id), allGood: false)
        }
        if let (name, why) = invalid(i).sorted(by: { $0.key < $1.key }).first, let id = i.catalog?.serverID(named: name) {
            return StatusLine(text: "\(name) can't be added. \(serverProblem(why))", button: "Edit", intent: .editServer(serverId: id), allGood: false)
        }
        let kept = i.keptInStep
        guard let c = i.catalog, !kept.isEmpty else {
            return StatusLine(text: "No accounts use the shared servers.", button: nil, intent: nil, allGood: false)
        }
        let everywhere = c.servers.keys.allSatisfy { Deck.accounts(for: $0, catalog: c, slugs: kept).count == kept.count && Deck.isExpressible($0, catalog: c) }
        if kept.count == 1 { return StatusLine(text: "✓ \(i.called(kept[0], first: true)) is up to date.", button: nil, intent: nil, allGood: true) }
        if everywhere {
            return StatusLine(text: "✓ All \(kept.count) accounts have the same \(Copy.count(c.servers.count, "server")).", button: nil, intent: nil, allGood: true)
        }
        return StatusLine(text: "✓ All \(kept.count) accounts are up to date.", button: nil, intent: nil, allGood: true)
    }

    static func syncSentence(_ p: ChangePlan, _ i: DeckInput) -> String {
        let w = Deck.writes(p)
        let slugs = w.map(\.identitySlug).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let names = Set(w.map(\.name))
        let kinds = Set(w.map(\.kind))
        if names.count == 1, kinds.count == 1, let n = names.first, let k = kinds.first {
            func who(first: Bool) -> String { slugs.count == 1 ? i.called(slugs[0], first: first) : "\(slugs.count) accounts" }
            let plural = slugs.count > 1
            switch k {
            case .mcpAdd: return "\(who(first: true)) \(plural ? "are" : "is") missing \(n)."
            case .mcpRemove: return "\(n) is still on \(who(first: false))."
            default: return "\(who(first: true)) \(plural ? "have" : "has") an older \(n)."
            }
        }
        if slugs.count == 1 { return "\(i.called(slugs[0], first: true)) needs \(Copy.count(w.count, "update"))." }
        return "\(slugs.count) accounts need updates."
    }

    /// A different version is "changed" only if the app wrote the shared one there first. An account that has
    /// always had its own (it was there before the server was shared) just has a different one.
    static func changedElsewhere(_ item: Deck.ReviewItem, _ i: DeckInput) -> Bool {
        item.kind == .editedOutside && item.slugs.contains { slug in
            i.report?.rows(for: slug).first { $0.name == item.name }?.state == .editedOutside
        }
    }

    public static func reviewSentence(_ item: Deck.ReviewItem, _ i: DeckInput) -> String {
        func named(first: Bool) -> String { item.slugs.count > 3 ? "\(item.slugs.count) accounts" : i.called(item.slugs, first: first) }
        let who = named(first: false)
        switch item.kind {
        case .editedOutside:
            if changedElsewhere(item, i) { return "\(item.name) was changed on \(who) outside the app." }
            return "\(named(first: true)) \(item.slugs.count == 1 ? "has" : "have") a different version of \(item.name)."
        case .removedOutside: return "\(item.name) was removed from \(who) outside the app."
        case .extra: return "\(item.name) is only on \(who)."
        }
    }

    public static func reviewRows(_ i: DeckInput) -> [ReviewRow] {
        reviewItems(i).map { item in
            let who = item.slugs.count == 1 ? i.called(item.slugs[0]) : Copy.count(item.slugs.count, "account")
            let choices: [(Deck.Decision, String)] = switch item.kind {
            case .removedOutside: [(.addBack, "Add it back"), (.leaveOff, "Leave it off \(who)")]
            case .editedOutside: [(.useEverywhere, "Use the shared version"), (.keepTheirs, item.slugs.count == 1 ? "Keep \(who)'s version" : "Keep their versions")]
            case .extra: [(.addToAll, "Add to all"), (.ignore, "Ignore")]
            }
            return ReviewRow(item: item, text: reviewSentence(item, i), choices: choices)
        }
    }

    public static func accountRows(_ i: DeckInput) -> [AccountRow] {
        let failed = Set(failedSlugs(i)?.slugs ?? [])
        let changed = Set(reviewItems(i).filter { $0.kind != .extra }.flatMap(\.slugs))
        return i.visible.map { id in
            let st = i.scan.status(id.slug)
            var note: String?
            if case .unreadable = st?.config.status { note = "Can't be read" }
            else if case .missing = st?.config.status { note = "Open it once to finish setting it up" }
            else if failed.contains(id.slug) { note = "Couldn't update" }
            else if changed.contains(id.slug) { note = "Changed outside the app" }
            else if i.catalog != nil && i.catalog?.profiles[id.slug] == nil && !i.isFirstRun { note = "Doesn't use the shared servers" }
            let loggedOut = st?.kind == .notLoggedIn
            return AccountRow(id: id.slug, name: Copy.name(id), detail: Copy.login(st), colorIndex: id.colorIndex,
                              primary: loggedOut ? .logIn : .open, note: note, keptInStep: i.catalog?.profiles[id.slug] != nil,
                              openSessions: st?.sessions.count ?? 0, separate: separateNote(i, slug: id.slug), tool: id.tool)
        }
    }

    public static func serverRows(_ i: DeckInput, filter: String = "") -> [ServerRow] {
        guard let c = i.catalog else { return [] }
        let kept = i.keptInStep
        let keys = missingKeys(i), bad = invalid(i)
        let review = Dictionary(reviewItems(i).filter { $0.kind != .extra }.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var rows: [ServerRow] = []
        for id in c.sortedServerIDs {
            let s = c.servers[id]!
            if !filter.isEmpty && !s.name.localizedCaseInsensitiveContains(filter) { continue }
            let expressible = Deck.isExpressible(id, catalog: c)
            let on = Deck.accounts(for: id, catalog: c, slugs: kept)
            var row = ServerRow(id: id, name: s.name, detail: nil, usesKeys: !Catalog.referencedVariables(in: s.def).isEmpty,
                                button: nil, intent: nil, readOnly: !expressible, problem: false, summary: serverSummary(s.def))
            if let why = bad[s.name] {
                row.detail = serverProblem(why); row.button = "Edit"; row.intent = .editServer(serverId: id); row.problem = true
            } else if keys[s.name] != nil {
                row.detail = "Needs a key"; row.button = "Add Key"; row.intent = .addKey(serverId: id); row.problem = true
            } else if let r = review[s.name] {
                row.detail = r.kind == .removedOutside ? "Removed from \(i.called(r.slugs))" : "Changed on \(i.called(r.slugs))"
                row.button = "Review"; row.intent = .review; row.problem = true
            } else if !expressible {
                row.detail = "Different on some accounts"
            } else if on.isEmpty {
                row.detail = "Not on any account"
            } else if on.count < kept.count {
                row.detail = on.count == 1 ? "Only on \(i.called(on[0]))" : "On \(on.count) of \(kept.count) accounts"
            }
            rows.append(row)
        }
        return rows.filter(\.problem) + rows.filter { !$0.problem }
    }

    // MARK: Open

    public static func lastFolder(_ s: AppSettings, home: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        s.recentFolders.first(where: exists) ?? home.path
    }

    public static func openMenuItems(_ s: AppSettings, home: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [OpenMenuItem] {
        s.recentFolders.filter(exists).prefix(6).map { OpenMenuItem(title: URL(fileURLWithPath: $0).tildePath(home: home), path: $0) }
            + [OpenMenuItem(title: "Choose Folder…", path: nil)]
    }

    /// Remembers a folder used to open an account (most recent first).
    public static func remember(_ folder: String, in s: inout AppSettings) {
        s.recentFolders.removeAll { $0 == folder }
        s.recentFolders.insert(folder, at: 0)
        if s.recentFolders.count > 8 { s.recentFolders = Array(s.recentFolders.prefix(8)) }
    }

    // MARK: After a change

    /// Said after a change: "Updated 6 accounts. Restart 2 open sessions to use it." / "Couldn't update 2 (work and personal)."
    public static func doneText(_ report: ApplyReport, plan: ChangePlan, _ i: DeckInput) -> String {
        if let e = report.error { return Copy.scrub(e) }
        let failed = report.results.filter { $0.status == .failed }.map(\.identitySlug).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if !failed.isEmpty {
            return "Couldn't update \(failed.count == 1 ? i.called(failed[0]) : "\(failed.count) (\(i.names(failed)))")."
        }
        let written = Set(Deck.writes(plan).map(\.identitySlug))
        var text: String
        switch written.count {
        case 0: text = plan.catalogChange != nil ? "Saved." : "Done."
        case 1: text = "Updated \(i.called(written.first!))."
        default: text = "Updated \(written.count) accounts."
        }
        let sessions = written.reduce(0) { $0 + (i.scan.status($1)?.sessions.count ?? 0) }
        if sessions > 0 { text += " Restart \(Copy.count(sessions, "open session")) to use it." }
        // What the steps themselves had to say ("Added 3 shared skills…", "Codex also changed the file."), once each.
        var notes: [String] = []
        for r in report.results where r.status == .done {
            if let m = r.message.map(Copy.scrub), !m.isEmpty, !notes.contains(m) { notes.append(m) }
        }
        if !notes.isEmpty { text += " " + notes.joined(separator: " ") }
        return text
    }
}

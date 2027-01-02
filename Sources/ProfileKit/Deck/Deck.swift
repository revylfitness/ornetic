import Foundation

/// The v2 model: one list of servers that goes to every account, with per-account exceptions mapped onto
/// the existing catalog (main set + remove/add lists). Pure functions over Catalog / DriftReport / MachineScan.
public enum Deck {

    // MARK: Main set and membership

    /// The set every account gets: the first set of `newProfileDefaults`, else the first set any account uses.
    public static func mainSetId(_ c: Catalog) -> String? {
        if let id = c.newProfileDefaults.setIds.first, c.sets[id] != nil { return id }
        for slug in c.profiles.keys.sorted() { if let id = c.profiles[slug]!.setIds.first, c.sets[id] != nil { return id } }
        return c.sortedSetIDs.first
    }

    /// Returns the main set id, creating the set (and pointing new accounts at it) if there isn't one.
    @discardableResult
    public static func ensureMainSet(_ c: inout Catalog) -> String {
        if let id = mainSetId(c) {
            if c.newProfileDefaults.setIds.first != id { c.newProfileDefaults.setIds.removeAll { $0 == id }; c.newProfileDefaults.setIds.insert(id, at: 0) }
            return id
        }
        let id = c.addSet(name: "Every account", serverIds: [])
        c.newProfileDefaults.setIds.insert(id, at: 0)
        return id
    }

    /// Accounts kept in step (they have a catalog entry), in the given order.
    public static func keptInStep(_ c: Catalog, slugs: [String]) -> [String] { slugs.filter { c.profiles[$0] != nil } }

    /// Kept-in-step accounts that get this server.
    public static func accounts(for serverId: String, catalog c: Catalog, slugs: [String]) -> [String] {
        keptInStep(c, slugs: slugs).filter { Resolver.memberIDs(c.profiles[$0]!, catalog: c).contains(serverId) }
    }

    /// Whether the server can be shown as "on every account" / "only on some accounts". Not when an account
    /// changes part of its definition, or another server has the same name.
    public static func isExpressible(_ serverId: String, catalog c: Catalog) -> Bool {
        guard let s = c.servers[serverId] else { return false }
        if c.profiles.values.contains(where: { $0.overrides.contains { $0.serverId == serverId } }) { return false }
        if c.servers.contains(where: { $0.key != serverId && $0.value.name == s.name }) { return false }
        return true
    }

    /// Puts the server on exactly `slugs` (among kept-in-step accounts) using remove lists / add lists.
    public static func setAccounts(_ serverId: String, to slugs: Set<String>, catalog c: inout Catalog) {
        for slug in c.profiles.keys.sorted() {
            if slugs.contains(slug) { include(serverId, slug: slug, catalog: &c) } else { exclude(serverId, slug: slug, catalog: &c) }
        }
    }

    public static func include(_ serverId: String, slug: String, catalog c: inout Catalog) {
        guard var spec = c.profiles[slug] else { return }
        if Resolver.memberIDs(spec, catalog: c).contains(serverId) { return }
        spec.remove.removeAll { $0 == serverId }
        c.profiles[slug] = spec
        if !Resolver.memberIDs(spec, catalog: c).contains(serverId) { c.profiles[slug]!.add.append(serverId) }
    }

    public static func exclude(_ serverId: String, slug: String, catalog c: inout Catalog) {
        guard var spec = c.profiles[slug], Resolver.memberIDs(spec, catalog: c).contains(serverId) else { return }
        spec.add.removeAll { $0 == serverId }
        c.profiles[slug] = spec
        if Resolver.memberIDs(spec, catalog: c).contains(serverId) { c.profiles[slug]!.remove.append(serverId) }
    }

    /// "Make it the same everywhere": drop per-account changes and exceptions, put it in the main set.
    /// Drops a server from the list and from every exception that mentions it.
    public static func deleteServer(_ id: String, catalog c: inout Catalog) {
        c.servers[id] = nil
        for k in c.sets.keys { c.sets[k]!.serverIds.removeAll { $0 == id } }
        for k in c.profiles.keys {
            c.profiles[k]!.add.removeAll { $0 == id }
            c.profiles[k]!.remove.removeAll { $0 == id }
            c.profiles[k]!.overrides.removeAll { $0.serverId == id }
        }
        c.newProfileDefaults.add.removeAll { $0 == id }
        c.newProfileDefaults.remove.removeAll { $0 == id }
    }

    /// Accounts where the server is off stay off (Codex's own `supabase` is never replaced by this).
    public static func makeSameEverywhere(_ serverId: String, catalog c: inout Catalog) {
        let main = ensureMainSet(&c)
        let wasOn = Set(c.profiles.keys.filter { Resolver.memberIDs(c.profiles[$0]!, catalog: c).contains(serverId) })
        if !(c.sets[main]!.serverIds.contains(serverId)) { c.sets[main]!.serverIds.append(serverId) }
        for k in c.profiles.keys {
            c.profiles[k]!.overrides.removeAll { $0.serverId == serverId }
            c.profiles[k]!.remove.removeAll { $0 == serverId }
            c.profiles[k]!.add.removeAll { $0 == serverId }
            if wasOn.contains(k) { include(serverId, slug: k, catalog: &c) } else { exclude(serverId, slug: k, catalog: &c) }
        }
    }

    /// Adds a server to every kept-in-step account (via the main set). Returns its id.
    /// An account whose servers were picked one by one (it uses no list at all) is left as it is.
    @discardableResult
    public static func addServer(name: String, def: JSONValue, catalog c: inout Catalog) -> String {
        let main = ensureMainSet(&c)
        let id = c.addServer(name: name, def: def)
        c.sets[main]!.serverIds.append(id)
        for k in c.profiles.keys where !c.profiles[k]!.setIds.contains(main) && !c.profiles[k]!.setIds.isEmpty { include(id, slug: k, catalog: &c) }
        return id
    }

    // MARK: Keep in step

    /// Turns "Keep servers in step" on (copy of the defaults) or off (no catalog entry; the app stops tracking).
    public static func setKeepInStep(_ slug: String, on: Bool, catalog c: inout Catalog) {
        if on {
            ensureMainSet(&c)
            if c.profiles[slug] == nil { c.profiles[slug] = Catalog.ProfileSpec(setIds: c.newProfileDefaults.setIds, add: c.newProfileDefaults.add, remove: c.newProfileDefaults.remove) }
        } else {
            c.profiles[slug] = nil
        }
    }

    /// "Add Codex": keeps a Codex home in step without writing to it. Shared servers it has the same stay on;
    /// ones it lacks, has differently, has as a ChatGPT-app server, or can't take are turned off for it. Its own
    /// servers that translate become entries on that account only (never on Claude's accounts). Nil when the
    /// account can't be read.
    public static func adoptCodex(_ slug: String, scan: MachineScan, catalog base: Catalog,
                                  report: (Catalog) -> DriftReport) -> Catalog? {
        guard scan.identity(slug)?.isCodex == true, let st = scan.status(slug), case .ok = st.config.status else { return nil }
        var c = base
        setKeepInStep(slug, on: true, catalog: &c)
        let r = report(c)
        let rows = Dictionary(r.rows(for: slug).map { ($0.name, $0.state) }, uniquingKeysWith: { a, _ in a })
        for name in (r.desired[slug] ?? [:]).keys.sorted() {
            let d = r.desired[slug]![name]!
            let same = rows[name] == .inSync || rows[name] == .matchesUnmanaged
            if d.unsupported != nil || d.problem != nil || !same || st.config.leftAlone(name) != nil {
                exclude(d.catalogId, slug: slug, catalog: &c)
            }
        }
        let shared = Set(c.servers.values.map(\.name))
        for name in st.config.mcpServers.keys.sorted() where !shared.contains(name) && !name.hasPrefix("plugin:") {
            guard st.config.canJoinList(name), Resolver.isValidName(name), let def = st.config.mcpServers[name],
                  case .success = CodexServer.compared(def) else { continue }
            include(c.addServer(name: name, def: def), slug: slug, catalog: &c)
        }
        return c
    }

    /// "Add Grok Build": keeps a Grok Build home in step without writing to it. Shared servers it has the same
    /// stay on; ones it lacks, has differently, or can't take are turned off for it. Its own servers that translate
    /// become entries on that account only. Nil when the account can't be read.
    public static func adoptGrok(_ slug: String, scan: MachineScan, catalog base: Catalog,
                                 report: (Catalog) -> DriftReport) -> Catalog? {
        guard scan.identity(slug)?.isGrok == true, let st = scan.status(slug), case .ok = st.config.status else { return nil }
        var c = base
        setKeepInStep(slug, on: true, catalog: &c)
        let r = report(c)
        let rows = Dictionary(r.rows(for: slug).map { ($0.name, $0.state) }, uniquingKeysWith: { a, _ in a })
        for name in (r.desired[slug] ?? [:]).keys.sorted() {
            let d = r.desired[slug]![name]!
            let same = rows[name] == .inSync || rows[name] == .matchesUnmanaged
            if d.unsupported != nil || d.problem != nil || !same || st.config.leftAlone(name) != nil {
                exclude(d.catalogId, slug: slug, catalog: &c)
            }
        }
        let shared = Set(c.servers.values.map(\.name))
        for name in st.config.mcpServers.keys.sorted() where !shared.contains(name) && !name.hasPrefix("plugin:") {
            guard st.config.canJoinList(name), Resolver.isValidName(name), let def = st.config.mcpServers[name],
                  case .success = GrokServer.compared(name: name, def) else { continue }
            include(c.addServer(name: name, def: def), slug: slug, catalog: &c)
        }
        return c
    }

    /// Ops that make the app forget every server it tracks in this account (files untouched).
    public static func untrackAll(_ env: PDEnvironment, slug: String) -> [PlanOp] {
        ManagedState.load(env, slug: slug).entries.keys.sorted().map {
            PlanOp(kind: .untrack, identitySlug: slug, name: $0, note: "Ornetic stops keeping this one in step. No change to the file.")
        }
    }

    // MARK: Sync and changes

    /// What "Sync" does: only the steps that are safe without asking (adds, updates of app-written copies,
    /// removals of app-written copies, and tracking identical copies). Never re-adds or overwrites outside changes.
    public static func syncPlan(scan: MachineScan, report: DriftReport, only: Set<String>? = nil) -> ChangePlan {
        var p = PlanBuilder.makeAllMatch(scan: scan, report: report, only: only, title: "Sync")
        p.ops = p.includedOps
        p.title = syncTitle(p, scan: scan)
        return p
    }

    /// Steps that change a file (tracking alone doesn't count).
    public static func writes(_ p: ChangePlan) -> [PlanOp] { p.includedOps.filter { $0.kind != .track && $0.kind != .untrack } }

    public static func syncTitle(_ p: ChangePlan, scan: MachineScan) -> String {
        let w = writes(p)
        let slugs = Array(Set(w.map(\.identitySlug)))
        let names = Array(Set(w.map(\.name))).sorted()
        func display(_ s: String) -> String { scan.identities.first { $0.slug == s }?.displayName ?? s }
        if w.isEmpty { return "Sync" }
        if slugs.count == 1, names.count == 1 {
            let k = w[0].kind
            let verb = k == .mcpAdd ? "Add" : (k == .mcpRemove ? "Remove" : "Update")
            let prep = k == .mcpAdd ? "to" : (k == .mcpRemove ? "from" : "on")
            return "\(verb) \(names[0]) \(prep) \(display(slugs[0]))"
        }
        if slugs.count == 1 { return "Update \(display(slugs[0]))" }
        return "Update \(slugs.count) accounts"
    }

    /// The change for a server-list edit: every safe step touching what changed, plus taking over copies that
    /// were the same as the old version (untracked accounts would otherwise be left behind).
    public static func changePlan(scan: MachineScan, old: DriftReport?, new: DriftReport, title: String, extra: [PlanOp] = []) -> ChangePlan {
        var touched = Set<String>() // "slug\u{0}name"
        func key(_ s: String, _ n: String) -> String { "\(s)\u{0}\(n)" }
        for slug in Set(new.desired.keys).union(old?.desired.keys ?? [:].keys) {
            let a = old?.desired[slug] ?? [:], b = new.desired[slug] ?? [:]
            for name in Set(a.keys).union(b.keys) where old == nil || a[name] != b[name] { touched.insert(key(slug, name)) }
        }
        let base = PlanBuilder.makeAllMatch(scan: scan, report: new, title: title)
        var ops = base.includedOps.filter { touched.contains(key($0.identitySlug, $0.name)) }
        var have = Set(ops.map { key($0.identitySlug, $0.name) })
        if let old {
            for i in scan.identities {
                guard let st = scan.status(i.slug), case .ok = st.config.status else { continue }
                let oldRows = Dictionary(old.rows(for: i.slug).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
                for row in new.rows(for: i.slug) where row.state == .unmanaged && !row.name.hasPrefix("plugin:") {
                    // Codex's ChatGPT-app servers, and the ones it sends as written, are never removed or replaced.
                    if st.config.leftAlone(row.name) != nil { continue }
                    let k = key(i.slug, row.name)
                    guard touched.contains(k), !have.contains(k), let was = oldRows[row.name],
                          was.state == .matchesUnmanaged || was.state == .inSync else { continue }
                    let d = new.desired[i.slug]?[row.name]
                    if let d, let c = d.canonical, d.problem == nil {
                        ops.append(PlanOp(kind: .mcpReplace, identitySlug: i.slug, name: row.name, catalogId: d.catalogId, newDef: c, oldDef: row.actual))
                    } else if d == nil {
                        ops.append(PlanOp(kind: .mcpRemove, identitySlug: i.slug, name: row.name, oldDef: row.actual))
                    } else { continue }
                    have.insert(k)
                }
            }
        }
        ops += extra.filter { !have.contains(key($0.identitySlug, $0.name)) || $0.kind == .untrack }
        return ChangePlan(title: title, ops: ops, warnings: base.warnings)
    }

    // MARK: Review

    public struct ReviewItem: Sendable, Equatable, Identifiable {
        public enum Kind: String, Sendable { case removedOutside, editedOutside, extra }
        public var kind: Kind
        public var name: String
        public var serverId: String?
        public var slugs: [String]
        public var id: String { "\(kind.rawValue)/\(name)" }
    }

    public enum Decision: String, Sendable, CaseIterable {
        /// removed outside
        case addBack, leaveOff
        /// edited outside / different copy
        case useEverywhere, keepTheirs
        /// only on some accounts, not in the list
        case addToAll, ignore
    }

    /// Things only the user can decide, grouped by server.
    public static func reviewItems(scan: MachineScan, report: DriftReport?, catalog: Catalog?, settings: AppSettings) -> [ReviewItem] {
        var removed: [String: [String]] = [:], edited: [String: [String]] = [:], extra: [String: [String]] = [:]
        var ids: [String: String] = [:]
        let catalogNames = Set(catalog?.servers.values.map(\.name) ?? [])
        for i in scan.identities where !settings.isHidden(i.slug) {
            guard let st = scan.status(i.slug), case .ok = st.config.status else { continue }
            if let report, report.managed.contains(i.slug) {
                for row in report.rows(for: i.slug) where !row.name.hasPrefix("plugin:") && !row.badges.contains(where: { if case .pluginProvided = $0 { true } else { false } }) {
                    // ChatGPT-app servers and ones Claude can't use as written are never offered here.
                    if st.config.leftAlone(row.name) != nil || report.desired[i.slug]?[row.name]?.unsupported != nil { continue }
                    switch row.state {
                    case .removedOutside: removed[row.name, default: []].append(i.slug); ids[row.name] = row.catalogId
                    case .editedOutside: edited[row.name, default: []].append(i.slug); ids[row.name] = row.catalogId
                    case .unmanaged:
                        if row.desired != nil { edited[row.name, default: []].append(i.slug); ids[row.name] = row.catalogId }
                        else if !catalogNames.contains(row.name), !settings.ignored.contains("\(i.slug)/\(row.name)") { extra[row.name, default: []].append(i.slug) }
                    default: break
                    }
                }
            }
        }
        var out: [ReviewItem] = []
        for (n, s) in edited { out.append(ReviewItem(kind: .editedOutside, name: n, serverId: ids[n], slugs: s)) }
        for (n, s) in removed { out.append(ReviewItem(kind: .removedOutside, name: n, serverId: ids[n], slugs: s)) }
        for (n, s) in extra { out.append(ReviewItem(kind: .extra, name: n, serverId: nil, slugs: s)) }
        let rank: [ReviewItem.Kind: Int] = [.editedOutside: 0, .removedOutside: 1, .extra: 2]
        return out.sorted { rank[$0.kind]! != rank[$1.kind]! ? rank[$0.kind]! < rank[$1.kind]! : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func decisions(for kind: ReviewItem.Kind) -> [Decision] {
        switch kind {
        case .removedOutside: [.addBack, .leaveOff]
        case .editedOutside: [.useEverywhere, .keepTheirs]
        case .extra: [.addToAll, .ignore]
        }
    }

    /// What a Review choice changes: maybe the server list, maybe settings, and the file steps.
    public struct Resolution: Sendable {
        public var catalog: Catalog?
        public var settings: AppSettings?
        /// Steps that must run regardless of the server-list diff (untrack, re-add, overwrite).
        public var ops: [PlanOp]
        public var title: String
    }

    public static func resolve(_ item: ReviewItem, _ d: Decision, scan: MachineScan, report: DriftReport?, catalog: Catalog?, settings: AppSettings) -> Resolution {
        func rows(_ slug: String) -> DriftRow? { report?.rows(for: slug).first { $0.name == item.name } }
        switch d {
        case .addBack:
            let ops = item.slugs.compactMap { s -> PlanOp? in
                guard let r = rows(s), let c = r.desired else { return nil }
                return PlanOp(kind: .mcpAdd, identitySlug: s, name: item.name, catalogId: r.catalogId, newDef: c)
            }
            return Resolution(catalog: nil, settings: nil, ops: ops, title: "Add \(item.name) back")
        case .useEverywhere:
            let ops = item.slugs.compactMap { s -> PlanOp? in
                guard let r = rows(s), let c = r.desired else { return nil }
                return PlanOp(kind: .mcpReplace, identitySlug: s, name: item.name, catalogId: r.catalogId, newDef: c, oldDef: r.actual)
            }
            return Resolution(catalog: nil, settings: nil, ops: ops, title: "Use the same \(item.name) everywhere")
        case .leaveOff, .keepTheirs:
            guard var c = catalog, let id = item.serverId ?? catalog?.serverID(named: item.name) else { return Resolution(catalog: nil, settings: nil, ops: [], title: "") }
            for s in item.slugs { exclude(id, slug: s, catalog: &c) }
            let ops = item.slugs.map { PlanOp(kind: .untrack, identitySlug: $0, name: item.name, note: "This account keeps its own copy.") }
            return Resolution(catalog: c, settings: nil, ops: ops, title: d == .leaveOff ? "Leave \(item.name) off" : "Keep this \(item.name)")
        case .addToAll:
            var c = catalog ?? Catalog()
            // Most common definition among the accounts that have it.
            var defs: [String: (JSONValue, Int)] = [:]
            var order: [String] = []
            for s in claudeFirst(item.slugs, scan) { if let a = scan.status(s)?.config.mcpServers[item.name], scan.status(s)?.config.canJoinList(item.name) ?? true { let h = Normalizer.hash(a); if defs[h] == nil { order.append(h) }; defs[h, default: (a, 0)].1 += 1 } }
            guard let best = order.max(by: { defs[$0]!.1 < defs[$1]!.1 || (defs[$0]!.1 == defs[$1]!.1 && order.firstIndex(of: $0)! > order.firstIndex(of: $1)!) }) else {
                return Resolution(catalog: nil, settings: nil, ops: [], title: "")
            }
            addServer(name: item.name, def: defs[best]!.0, catalog: &c)
            return Resolution(catalog: c, settings: nil, ops: [], title: "Add \(item.name) to every account")
        case .ignore:
            var s = settings
            for slug in item.slugs where !s.ignored.contains("\(slug)/\(item.name)") { s.ignored.append("\(slug)/\(item.name)") }
            return Resolution(catalog: nil, settings: s, ops: [], title: "Ignore \(item.name)")
        }
    }

    // MARK: First run

    public struct ImportResult: Sendable {
        public var catalog: Catalog
        public var accountCount: Int
        public var serverCount: Int
    }

    /// Everything every visible account has, one definition per name (the most common one), all in one list.
    /// Accounts that differ get Review rows later; nothing is hidden in per-account changes.
    public static func simpleImport(scan: MachineScan, settings: AppSettings) -> ImportResult {
        var c = Catalog()
        let main = ensureMainSet(&c)
        var counts: [String: [String: (JSONValue, Int, Int)]] = [:] // name -> hash -> (def, count, firstSeen)
        var seen = 0
        var accounts = 0
        // Claude's accounts first, so a tie goes to Claude's version (Codex's is a translation of it).
        for i in claudeFirst(scan.identities, by: \.tool) where !settings.isHidden(i.slug) {
            guard let st = scan.status(i.slug), case .ok = st.config.status else { continue }
            accounts += 1
            c.profiles[i.slug] = Catalog.ProfileSpec(setIds: [main])
            for (name, def) in st.config.mcpServers where st.config.canJoinList(name) {
                let h = Normalizer.hash(def)
                seen += 1
                counts[name, default: [:]][h, default: (def, 0, seen)].1 += 1
            }
        }
        for name in counts.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let best = counts[name]!.values.max { $0.1 != $1.1 ? $0.1 < $1.1 : $0.2 > $1.2 }!
            let id = c.addServer(name: name, def: best.0)
            c.sets[main]!.serverIds.append(id)
        }
        return ImportResult(catalog: c, accountCount: accounts, serverCount: counts.count)
    }

    /// Distinct server names across visible accounts (for the first-run sentence).
    public static func distinctServerNames(scan: MachineScan, settings: AppSettings) -> Set<String> {
        var out = Set<String>()
        for i in scan.identities where !settings.isHidden(i.slug) {
            guard let cfg = scan.status(i.slug)?.config else { continue }
            out.formUnion(cfg.mcpServers.keys.filter { cfg.canJoinList($0) })
        }
        return out
    }

    /// Claude's accounts first, then Codex's, then Grok Build's, then Antigravity's, otherwise in the given order.
    public static func claudeFirst<T>(_ items: [T], by tool: (T) -> Identity.Tool) -> [T] {
        items.filter { tool($0) == .claude }
            + items.filter { tool($0) == .codex }
            + items.filter { tool($0) == .grok }
            + items.filter { tool($0) == .antigravity }
    }

    public static func claudeFirst(_ slugs: [String], _ scan: MachineScan) -> [String] {
        claudeFirst(slugs) { s in scan.identities.first { $0.slug == s }?.tool ?? .claude }
    }
}

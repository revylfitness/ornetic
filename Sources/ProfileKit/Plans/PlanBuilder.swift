import Foundation

/// Desired state + drift for every managed identity, computed together so the CLI
/// canonicalization runs once per distinct definition.
public struct DriftReport: Sendable, Equatable {
    public var rows: [String: [DriftRow]]
    public var desired: [String: [String: DesiredServer]]
    public var managed: Set<String>
    public var warnings: [String]

    public func rows(for slug: String) -> [DriftRow] { rows[slug] ?? [] }
    public func driftCount(_ slug: String) -> Int { rows(for: slug).filter { $0.state.isDrift }.count }
}

public enum PlanBuilder {
    /// Resolve + canonicalize desired servers for each identity that has a catalog entry. For a Codex account the
    /// canonical form is converted to Codex and back (the compared form); one that can't be converted is `unsupported`.
    public static func desired(catalog: Catalog, slugs: [String], canonicalizer: Canonicalizer?,
                               tools: [String: Identity.Tool] = [:]) -> [String: [String: DesiredServer]] {
        var resolutions: [String: Resolution] = [:]
        var unique: [String: JSONValue] = [:]
        for slug in slugs {
            let r = Resolver.resolve(catalog: catalog, identitySlug: slug)
            guard r.managed else { continue }
            resolutions[slug] = r
            for s in r.servers.values where s.problem == nil { unique[s.def.canonicalString] = s.def }
        }
        let keys = Array(unique.keys).sorted()
        var canon: [String: Canonicalizer.Outcome] = [:]
        if let canonicalizer {
            let outcomes = canonicalizer.canonicalize(keys.map { unique[$0]! })
            for (k, o) in zip(keys, outcomes) { canon[k] = o }
        } else {
            for k in keys { canon[k] = .success(unique[k]!) }
        }
        var out: [String: [String: DesiredServer]] = [:]
        for (slug, r) in resolutions {
            var d: [String: DesiredServer] = [:]
            for (name, s) in r.servers {
                if let p = s.problem {
                    d[name] = DesiredServer(catalogId: s.catalogId, canonical: nil, problem: describe(p))
                    continue
                }
                switch canon[s.def.canonicalString] ?? .success(s.def) {
                case .success(let c) where tools[slug] == .codex:
                    switch CodexServer.compared(c) {
                    case .success(let cc): d[name] = DesiredServer(catalogId: s.catalogId, canonical: cc)
                    case .failure(let u): d[name] = .unsupported(s.catalogId, u.reason)
                    }
                case .success(let c) where tools[slug] == .grok:
                    switch GrokServer.compared(name: name, c) {
                    case .success(let gc): d[name] = DesiredServer(catalogId: s.catalogId, canonical: gc)
                    case .failure(let u): d[name] = .unsupported(s.catalogId, u.reason)
                    }
                case .success(let c) where tools[slug] == .antigravity:
                    switch AntigravityServer.compared(c) {
                    case .success(let cc): d[name] = DesiredServer(catalogId: s.catalogId, canonical: cc)
                    case .failure(let u): d[name] = .unsupported(s.catalogId, u.reason)
                    }
                case .success(let c): d[name] = DesiredServer(catalogId: s.catalogId, canonical: c)
                case .failure(let e): d[name] = DesiredServer(catalogId: s.catalogId, canonical: nil, problem: e.localizedDescription)
                }
            }
            out[slug] = d
        }
        return out
    }

    static func describe(_ p: ResolvedServer.Problem) -> String {
        switch p {
        case .duplicateName(let ids): return "\(ids.count) catalog servers share this name"
        case .badOverride(let s): return "override problem: \(s)"
        case .invalid(let s): return s
        }
    }

    public static func driftReport(env: PDEnvironment, scan: MachineScan, catalog: Catalog, canonicalizer: Canonicalizer?,
                                   pluginServers: [String: [PluginServer]] = [:],
                                   unresolved: @escaping (_ slug: String, _ name: String, _ def: JSONValue) -> [String] = { _, _, _ in [] }) -> DriftReport {
        let slugs = scan.identities.map(\.slug)
        let tools = Dictionary(uniqueKeysWithValues: scan.identities.map { ($0.slug, $0.tool) })
        var desired = desired(catalog: catalog, slugs: slugs, canonicalizer: canonicalizer, tools: tools)
        var rows: [String: [DriftRow]] = [:]
        var warnings: [String] = []
        for i in scan.identities {
            guard let st = scan.status(i.slug) else { continue }
            if case .unreadable(let why) = st.config.status {
                let label = i.isClaude ? ".claude.json" : "\(i.tool.appName)'s \(i.tool.configFileName)"
                warnings.append("\(i.displayName): \(label) can't be read (\(why))")
            }
            if (i.isCodex || i.isGrok), var d = desired[i.slug] {
                // What Codex/Grok Build has decides too: servers left alone are never compared.
                for (name, server) in d {
                    if let why = st.config.leftAlone(name) { d[name] = .unsupported(server.catalogId, why) }
                }
                desired[i.slug] = d
            }
            if (i.isAntigravity || i.isGrok), var d = desired[i.slug] {
                // Servers already provided by an enabled Antigravity or Grok Build plugin aren't duplicated.
                let byName = Dictionary(grouping: pluginServers[i.slug] ?? [], by: \.server)
                for (name, server) in d where st.config.mcpServers[name] == nil {
                    if let ps = byName[name]?.first { d[name] = .unsupported(server.catalogId, "From \(ps.plugin) plugin") }
                }
                desired[i.slug] = d
            }
            let eq: (JSONValue, JSONValue) -> Bool = switch i.tool {
            case .codex: CodexBackend.equal
            case .grok: GrokBackend.equal
            case .claude, .antigravity: Normalizer.equal
            }
            rows[i.slug] = DriftEngine.compute(actual: st.config.mcpServers, desired: desired[i.slug] ?? [:],
                                               managed: ManagedState.load(env, slug: i.slug),
                                               pluginServers: pluginServers[i.slug] ?? [], needsAuth: st.config.needsAuth,
                                               unresolved: { n, d in unresolved(i.slug, n, d) },
                                               equal: eq)
        }
        return DriftReport(rows: rows, desired: desired, managed: Set(desired.keys), warnings: warnings)
    }

    /// The "Make all profiles match" plan (§6.4): safe ops included, judgement calls listed but off.
    public static func makeAllMatch(scan: MachineScan, report: DriftReport, only: Set<String>? = nil, title: String = "Make all profiles match") -> ChangePlan {
        var ops: [PlanOp] = []
        var warnings = report.warnings
        for i in scan.identities where report.managed.contains(i.slug) && (only?.contains(i.slug) ?? true) {
            guard let st = scan.status(i.slug) else { continue }
            guard case .ok = st.config.status else {
                warnings.append(i.isClaude
                    ? "\(i.displayName) skipped: no readable .claude.json (open Claude Code with this profile once first)."
                    : "\(i.displayName) skipped: \(i.tool.appName)'s \(i.tool.configFileName) can't be read.")
                continue
            }
            for row in report.rows(for: i.slug) where !row.name.hasPrefix("plugin:") {
                let desired = report.desired[i.slug]?[row.name]
                // Codex servers it leaves alone (ChatGPT app, sent as written) are never added, replaced or removed.
                if desired?.unsupported != nil || st.config.leftAlone(row.name) != nil { continue }
                let invalid = desired?.problem
                switch row.state {
                case .missing:
                    guard let c = row.desired, invalid == nil else { warnings.append("\(i.displayName): \(row.name) not added — \(invalid ?? "invalid")"); continue }
                    ops.append(PlanOp(kind: .mcpAdd, identitySlug: i.slug, name: row.name, catalogId: row.catalogId, newDef: c))
                case .outdated:
                    guard let c = row.desired, invalid == nil else { warnings.append("\(i.displayName): \(row.name) not updated — \(invalid ?? "invalid")"); continue }
                    ops.append(PlanOp(kind: .mcpReplace, identitySlug: i.slug, name: row.name, catalogId: row.catalogId, newDef: c, oldDef: row.actual))
                case .toRemove:
                    ops.append(PlanOp(kind: .mcpRemove, identitySlug: i.slug, name: row.name, oldDef: row.actual))
                case .matchesUnmanaged:
                    ops.append(PlanOp(kind: .track, identitySlug: i.slug, name: row.name, catalogId: row.catalogId,
                                      note: "Already the same; Ornetic starts tracking it. No change to the file."))
                case .removedOutside:
                    guard let c = row.desired, invalid == nil else { continue }
                    ops.append(PlanOp(kind: .mcpAdd, identitySlug: i.slug, name: row.name, catalogId: row.catalogId, newDef: c, included: false,
                                      note: "Removed outside the app. Tick to add it back, or remove it from this profile in the catalog."))
                case .unmanaged:
                    if let c = row.desired, invalid == nil {
                        ops.append(PlanOp(kind: .mcpReplace, identitySlug: i.slug, name: row.name, catalogId: row.catalogId, newDef: c, oldDef: row.actual,
                                          included: false, note: "Take over: replaces this profile's own version with the catalog's."))
                    }
                case .editedOutside:
                    warnings.append("\(i.displayName): \(row.name) was edited outside the app. Open Drift to keep the edit or restore the catalog version.")
                case .inSync:
                    break
                }
            }
        }
        // Stable order: profile order, then adds/updates/tracks before removes.
        let order = Dictionary(uniqueKeysWithValues: scan.identities.enumerated().map { ($1.slug, $0) })
        func rank(_ k: OpKind) -> Int { k == .mcpRemove ? 3 : (k == .track ? 2 : (k == .mcpReplace ? 1 : 0)) }
        ops.sort {
            let a = order[$0.identitySlug] ?? 0, b = order[$1.identitySlug] ?? 0
            if a != b { return a < b }
            if rank($0.kind) != rank($1.kind) { return rank($0.kind) < rank($1.kind) }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return ChangePlan(title: title, ops: ops, warnings: warnings)
    }

    /// Adopt one identity's current version of a server ("Keep this edit"): track without writing.
    public static func keepEdit(slug: String, row: DriftRow) -> ChangePlan? {
        guard let id = row.catalogId, row.actual != nil else { return nil }
        return ChangePlan(title: "Keep \(row.name) as edited", ops: [PlanOp(kind: .track, identitySlug: slug, name: row.name, catalogId: id)])
    }

    /// Put the catalog's version back over an outside edit.
    public static func restoreCatalog(slug: String, row: DriftRow) -> ChangePlan? {
        guard let c = row.desired else { return nil }
        return ChangePlan(title: "Restore \(row.name)", ops: [PlanOp(kind: .mcpReplace, identitySlug: slug, name: row.name, catalogId: row.catalogId, newDef: c, oldDef: row.actual)])
    }
}

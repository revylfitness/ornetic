import Foundation

/// Only the normalized plugin projection is exposed. Other TOML data is private and compared by keyed digest.
struct CPConfig {
    let root: [String: TOMLValue]
    let plugins: [String: Bool]
    let markets: [String: TOMLValue]
    init(_ home: URL) throws {
        let file = try CPFiles.path(home, "config.toml")
        root = try CPFiles.info(file) == nil ? [:] : TOMLDocument(data: CPFiles.data(file)).root
        func table(_ v: TOMLValue?) throws -> [String: TOMLValue] {
            guard let v else { return [:] }
            guard let t = v.tableValue else { throw CPError.refused("Malformed plugin configuration.") }
            return t
        }
        var flags = [String: Bool]()
        for (id, v) in try table(root["plugins"]) {
            guard let plugin = PluginID(id), plugin.isSafe, case .bool(let b)? = v.tableValue?["enabled"] else {
                throw CPError.refused("Ambiguous plugin registration.")
            }
            flags[id] = b
        }
        plugins = flags
        markets = try table(root["marketplaces"])
        try cpRequire(
            Set(markets.keys.map { $0.lowercased() }).count == markets.count
                && Set(flags.keys.map { $0.lowercased() }).count == flags.count
                && markets.keys.allSatisfy(PluginID.isSafeName), "Invalid marketplace name.")
    }
    func remote(_ name: String) -> CPRemote? {
        guard let d = markets[name]?.tableValue, d["source_type"]?.stringValue == "git",
            Set(d.keys).isSubset(of: ["source", "source_type", "ref"]), let u = d["source"]?.stringValue,
            d["ref"] == nil || d["ref"]?.stringValue != nil
        else { return nil }
        return try? CPRemote(u, ref: d["ref"]?.stringValue)
    }
    static func value(_ v: TOMLValue) -> String {
        func frame(_ s: String) -> String { "\(s.utf8.count):" + s }
        switch v {
        case .string(let s): return "s" + frame(s)
        case .integer(let i): return "i\(i);"
        case .float(let d): return "f\(d.bitPattern);"
        case .datetime(let s): return "d" + frame(s)
        case .bool(let b): return b ? "t" : "F"
        case .array(let a): return "[" + a.map { frame(value($0)) }.joined() + "]"
        case .table(let t): return "{" + t.keys.sorted().map { frame($0) + frame(value(t[$0]!)) }.joined() + "}"
        }
    }
    func digest(_ key: Data, adding id: String? = nil, prior: [String] = [], market: String? = nil, remote: CPRemote? = nil)
        -> String
    {
        var tree = root
        let added = prior + (id.map { [$0] } ?? [])
        if !added.isEmpty {
            var entries = root["plugins"]?.tableValue ?? [:]
            for item in added { entries[item] = .table(["enabled": .bool(true)]) }
            tree["plugins"] = .table(entries)
        }
        if let market, let remote {
            var sources = markets
            var row: [String: TOMLValue] = ["source_type": .string("git"), "source": .string(remote.url)]
            if let ref = remote.ref { row["ref"] = .string(ref) }
            sources[market] = .table(row)
            tree["marketplaces"] = .table(sources)
        }
        return Hashing.hmacHex(key: key, Self.value(.table(tree)))
    }
}

public struct CodexPluginPrefs: Codable, Sendable {
    var version = 1
    public internal(set) var autoInstall = false, autoUpdate = false
    public var disabledMembers = [String]()
    public var follows = [String: String]()
    public var skips = [String: [String]]()
    public static let automationReason =
        "This Codex version cannot protect a shared account during automatic changes. Review changes manually."
    static func load(_ env: PDEnvironment) throws -> Self {
        let u = env.appSupport.appendingPathComponent("codex-plugin-prefs.json")
        guard try CPFiles.info(u) != nil else { return Self() }
        let d = try CPFiles.data(u)
        let j = try JSONValue.parse(d)
        guard let o = j.objectValue,
            Set(o.keys) == ["version", "autoInstall", "autoUpdate", "disabledMembers", "follows", "skips"],
            case .int(1)? = o["version"]
        else { throw CPError.refused("Codex plugin preferences are unreadable.") }
        return try JSONDecoder().decode(Self.self, from: d)
    }
    public static func damagedEvidence(_ env: PDEnvironment) throws -> String {
        guard (try? load(env)) == nil else { throw CPError.refused("The preferences are already readable.") }
        return Hashing.sha256Hex(try CPFiles.data(env.appSupport.appendingPathComponent("codex-plugin-prefs.json")))
    }
    public static func resetDamaged(_ env: PDEnvironment, evidence: String) throws {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        try cpRequire(try damagedEvidence(env) == evidence, "Preferences changed since review.")
        try FileOps.writeJSON(Self(), to: env.appSupport.appendingPathComponent("codex-plugin-prefs.json"))
    }
    public static func change(_ env: PDEnvironment, _ update: (inout Self) -> Void) throws {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        var p = try load(env)
        update(&p)
        p.autoInstall = false
        p.autoUpdate = false
        try FileOps.writeJSON(p, to: env.appSupport.appendingPathComponent("codex-plugin-prefs.json"))
    }
}
public enum CodexPluginAction: String, Codable, Sendable { case addMarketplace, install, installAnyway, updateMarketplace }
public struct CodexPluginRow: Codable, Hashable, Sendable, Identifiable {
    public let claudeID: String
    public var id: String { claudeID }
    public var codexID: String
    public var state: String
    public var detail: String
    public var version: String?
    public var claudeVersion: String?
    public var competitors: [String] = []
    public var actions: [CodexPluginAction] = []
    var remote: CPRemote?
    var witness: String?
}
public struct CodexPluginMember: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let names: [String]
    public let slugs: [String]
    public let home: URL
    let identity: DirIdentity
    public var group: String?
    public var groups: [String] = []
    public var groupLabels: [String: String] = [:]
    public var blocked: String?
    public var rows: [CodexPluginRow] = []
    public var extra: [String] = []
    public var receipts: [CodexPluginReceipt] = []
    public var incidents: [CodexPluginReceipt] = []

    static func key(path: String, identity: DirIdentity?) -> String {
        let physical = identity.map { String($0.device) + ":" + String($0.inode) } ?? "unresolved"
        return "cx-" + String(Hashing.sha256Hex(path + "|" + physical).prefix(16))
    }
}
public struct CodexPluginReport: Encodable, Equatable, Sendable {
    public var members: [CodexPluginMember] = []
    public var unavailableIncidents: [CodexPluginReceipt] = []
    public var unavailablePendingMembers: [String] = []
    public let autoInstallAvailable = false
    public let autoUpdateAvailable = false
    public var autoInstallConfigured = false
    public var autoUpdateConfigured = false
    public let reason = CodexPluginPrefs.automationReason
    public init() {}
    /// Resolve account folders without reading any plugin or settings contents. Recovery must identify
    /// the original member before it can use files at a previously reviewed path as evidence.
    static func physicalMembers(_ env: PDEnvironment, registry: Registry) -> [CodexPluginMember] {
        var reg = registry
        for i in reg.entries.indices { reg.entries[i].hidden = false }
        let ids = ProfileScanner.scan(env, registry: &reg, save: false).filter(\.isCodex)
        let groups = Dictionary(grouping: ids) { (try? FileOps.strictRealPath($0.dir)) ?? $0.dir.path }
        return groups.sorted(by: { $0.key < $1.key }).map { path, accounts in
            let ident = try? FileOps.directoryIdentity(path)
            return CodexPluginMember(
                id: CodexPluginMember.key(path: path, identity: ident), names: accounts.map(\.displayName),
                slugs: accounts.map(\.slug), home: URL(fileURLWithPath: path), identity: ident ?? .init(device: 0, inode: 0))
        }
    }
    public static func read(_ env: PDEnvironment) -> Self {
        let original = Registry.load(env)
        let members = physicalMembers(env, registry: original)
        let hidden = Set(original.entries.filter { $0.hidden && $0.tool == .codex }.map(\.slug)).union(
            AppSettings.load(env).hiddenAccounts)
        let cw = PluginWorld.read(env)
        let prefs = try? CodexPluginPrefs.load(env)
        let history = try? CPStore(env: env).events()
        var report = Self()
        report.autoInstallConfigured = prefs?.autoInstall ?? false
        report.autoUpdateConfigured = prefs?.autoUpdate ?? false
        let paths = Set(members.map { $0.home.path })
        for var m in members {
            let home = m.home, path = home.path, id = m.id
            m.groups = cw.groups.map(\.id)
            for g in cw.groups { m.groupLabels[g.id] = URL(fileURLWithPath: g.settingsPath).tildePath(home: env.home) }
            let group =
                prefs?.follows[id].flatMap { cw.group($0) }
                ?? ((prefs?.follows[id] == nil && cw.groups.count == 1) ? cw.groups.first : nil)
            m.group = group?.id
            do {
                try cpRequire(
                    (try? FileOps.directoryIdentity(path)) == m.identity && (try CPFiles.info(home))?.st_uid == getuid(),
                    "The account folder cannot be verified.")
                for k in ["plugins", "plugins/cache", ".tmp", ".tmp/marketplaces"] { _ = try CPFiles.path(home, k) }
                try cpRequire(
                    !paths.contains { $0 != path && ($0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")) },
                    "This account overlaps another registered account.")
                let conf = try CPConfig(home)
                guard let group, group.settings.state.isKnown else {
                    throw CPError.refused("Choose a readable Claude settings group.")
                }
                let extras = try catalog(home, configured: Set(conf.markets.keys))
                for plugin in group.settings.listed {
                    let display =
                        plugin.isSafe
                        ? plugin.description
                        : "Unrecognized plugin " + String(Hashing.sha256Hex(plugin.description).prefix(10))
                    var row = CodexPluginRow(claudeID: display, codexID: display, state: "blocked", detail: "")
                    do {
                        try cpRequire(plugin.isSafe, "Unsupported plugin identifier.")
                        let declaration = group.settings.declared[plugin.marketplace]
                        if declaration != nil && declaration?.source == nil {
                            throw CPError.refused("Claude’s marketplace declaration cannot be resolved.")
                        }
                        guard
                            let src = declaration?.source
                                ?? group.members.compactMap({ $0.store.marketplaces[plugin.marketplace]?.source }).first
                        else { throw CPError.refused("Claude marketplace sources disagree or are missing.") }
                        let remote = try CPRemote(src)
                        var found = [(member: String, market: String, identity: DirIdentity, entry: CPSource)]()
                        for member in group.members {
                            try cpRequire(
                                member.store.marketplacesState.isKnown, "A Claude marketplace registry is unreadable.")
                            guard let known = member.store.marketplaces[plugin.marketplace] else { continue }
                            guard let ks = known.source, try CPRemote(ks) == remote, let path = known.clonePath else {
                                throw CPError.refused("Claude marketplace witnesses disagree.")
                            }
                            let w = URL(fileURLWithPath: path)
                            let cat = try CPMarket(w)
                            found.append((member.id, cat.name, try FileOps.directoryIdentity(w.path), try cat.source(plugin.name)))
                        }
                        guard let first = found.min(by: { $0.member < $1.member }),
                            found.allSatisfy({ $0.market == first.market && $0.entry == first.entry })
                        else {
                            throw CPError.refused("No unambiguous Claude marketplace witness.")
                        }
                        let matches = conf.markets.keys.filter { conf.remote($0) == remote }
                        try cpRequire(matches.count < 2, "Two configured marketplaces use that source.")
                        let name = matches.first ?? first.market
                        if matches.isEmpty {
                            try cpRequire(
                                !conf.markets.keys.contains { $0.lowercased() == name.lowercased() },
                                "Marketplace name already belongs to a different source.")
                        }
                        try normalRoots(env, home: home, name: name)
                        row.remote = remote
                        let witnesses = try found.map { item in
                            item.member + ":" + String(item.identity.device) + ":" + String(item.identity.inode) + ":"
                                + Hashing.sha256Hex(try CPStore.encode(item.entry))
                        }.sorted().joined(separator: "|")
                        row.witness = Hashing.sha256Hex(first.member + "|" + witnesses + "|" + group.settingsPath)
                        row.codexID = plugin.name + "@" + name
                        let versions = Set(
                            group.members.compactMap { $0.store.user[plugin]?.version }.map(PluginVersions.stripHashSuffix))
                        if versions.count == 1, let ver = versions.first, CPFiles.safeText(ver, max: 96) {
                            row.claudeVersion = ver
                        }
                        let copy = try installedDir(home, id: PluginID(row.codexID)!)
                        let cache = try CPFiles.path(home, "plugins/cache")
                        let stray = try CPFiles.children(cache).filter { ns in
                            guard PluginID.isSafeName(ns), ns != name, conf.plugins[plugin.name + "@" + ns] == nil,
                                !extras.contains(plugin.name + "@" + ns)
                            else { return false }
                            return try !CPFiles.children(CPFiles.path(cache, ns + "/" + plugin.name)).isEmpty
                        }
                        try cpRequire(stray.isEmpty, "Unregistered files for another copy need inspection in Codex.")
                        row.competitors = Set(Array(conf.plugins.keys) + extras).filter {
                            $0 != row.codexID && PluginID($0)?.name == plugin.name
                        }.sorted()
                        if prefs?.skips[id + "|" + group.id]?.contains(plugin.description) == true {
                            row.state = "skipped"
                            row.detail = "Skipped for this account."
                        } else if let on = conf.plugins[row.codexID] {
                            row.version = copy?.lastPathComponent
                            if !on {
                                row.state = "off"
                                row.detail = "Turned off in Codex."
                            } else if copy == nil {
                                row.state = "inconsistent"
                                row.detail = "Registered, but the installed files are missing."
                            } else if let copy, let artifact = try? CPArtifact(copy, expected: plugin.name),
                                artifact.version == copy.lastPathComponent
                            {
                                row.state = "installed"
                                row.detail = "Installed in Codex."
                                if let cv = row.claudeVersion,
                                    PluginVersions.order(cv, artifact.version) == .orderedDescending
                                {
                                    row.detail += " Claude lists " + cv + "; check the Codex source for an update."
                                }
                                if !matches.isEmpty { row.actions = [.updateMarketplace] }
                            } else {
                                row.state = "inconsistent"
                                row.detail = "The registered package cannot be verified."
                            }
                        } else if copy != nil {
                            row.detail = "Unregistered files remain; inspect them in Codex."
                        } else if !row.competitors.isEmpty {
                            row.state = "covered"
                            row.detail = row.competitors.map { other in
                                if let on = conf.plugins[other] {
                                    return other + (on ? " is registered on." : " is registered off.")
                                }
                                return other + " is cached from the catalog; status unknown."
                            }.joined(separator: " ")
                            row.actions = matches.isEmpty ? [.addMarketplace] : [.installAnyway]
                        } else {
                            row.state = "missing"
                            row.detail =
                                matches.isEmpty
                                ? "Review the marketplace before installing." : "Ready for an install review."
                            row.actions = matches.isEmpty ? [.addMarketplace] : [.install]
                        }
                    } catch {
                        row.state = "blocked"
                        row.actions = []
                        row.detail = CPPublic.error(error)
                    }
                    m.rows.append(row)
                }
                m.extra = conf.plugins.keys.filter { !Set(m.rows.map(\.codexID)).contains($0) }.sorted()
                if prefs == nil {
                    m.blocked = "Codex plugin preferences are unreadable."
                } else if m.slugs.allSatisfy(hidden.contains) {
                    m.blocked = "Only hidden accounts use this folder."
                } else if prefs?.disabledMembers.contains(id) == true {
                    m.blocked = "Sync is off for this account."
                }
            } catch { m.blocked = CPPublic.error(error) }
            if let history {
                let es = history.filter { $0.member == id }
                m.receipts = Array(es.compactMap(\.receipt).suffix(25).reversed())
                m.incidents = CPStore.activeIncidents(es, member: id)
                if !m.incidents.isEmpty { m.blocked = "Inspect and acknowledge the outstanding Codex plugin incident." }
                if es.contains(where: { e in
                    e.kind == .intent && !es.contains(where: { $0.kind == .result && $0.plan == e.plan })
                }) {
                    m.blocked = "An interrupted operation needs read-only recovery."
                }
            } else { m.blocked = "Codex plugin history is damaged. Changes are unavailable." }
            if m.blocked != nil { for i in m.rows.indices { m.rows[i].actions = [] } }
            report.members.append(m)
        }
        if let history {
            let absent = Set(history.map(\.member)).subtracting(members.map(\.id))
            for id in absent.sorted() {
                let events = history.filter { $0.member == id }
                report.unavailableIncidents += CPStore.activeIncidents(events, member: id)
                let ended = Set(events.filter { $0.kind == .result }.map(\.plan))
                if events.contains(where: { $0.kind == .intent && !ended.contains($0.plan) }) {
                    report.unavailablePendingMembers.append(id)
                }
            }
        }
        return report
    }
    static func normalRoots(_ env: PDEnvironment, home: URL, name: String) throws {
        for base in Set([env.home, home]) {
            for rel in CPFiles.manifests {
                let u = try CPFiles.path(try CPFiles.canonical(base), rel)
                if try CPFiles.info(u) != nil {
                    let j = try CPFiles.json(u)
                    guard let n = j["name"]?.stringValue else {
                        throw CPError.refused("Cannot rule out another local marketplace.")
                    }
                    try cpRequire(n.lowercased() != name.lowercased(), "Another local marketplace contributes this name.")
                }
            }
        }
    }
    static func installedDir(_ home: URL, id: PluginID) throws -> URL? {
        try cpRequire(id.isSafe, "Invalid plugin ID.")
        let rel = "plugins/cache/\(id.marketplace)/\(id.name)"
        let d = try CPFiles.path(home, rel)
        let names = try CPFiles.children(d).filter { !$0.hasPrefix(".") }
        if names.isEmpty { return nil }
        guard names.count == 1, PluginID.isSafeName(names[0]) else {
            throw CPError.refused("Installed version is ambiguous.")
        }
        let v = try CPFiles.path(home, rel + "/" + names[0])
        _ = try CPFiles.children(v, missingOK: false)
        return v
    }
    static func catalog(_ home: URL, configured: Set<String>) throws -> [String] {
        let cache = try CPFiles.path(home, "plugins/cache")
        var ids = [String]()
        for m in try CPFiles.children(cache) where !configured.contains(m) && !m.hasPrefix(".") {
            try cpRequire(PluginID.isSafeName(m), "Unknown catalog namespace.")
            for name in try CPFiles.children(CPFiles.path(cache, m)) where !name.hasPrefix(".") {
                let id = PluginID(name: name, marketplace: m)
                try cpRequire(id.isSafe, "Unknown catalog name.")
                let base = try CPFiles.path(cache, m + "/" + name)
                for v in try CPFiles.children(base) where PluginID.isSafeName(v) {
                    let marker = try CPFiles.path(base, v + "/.codex-remote-plugin-install.json")
                    if try CPFiles.info(marker) != nil {
                        ids.append(id.description)
                        break
                    }
                }
            }
        }
        return ids
    }
}
enum CPPublic {
    static func error(_ error: Error) -> String {
        if let e = error as? CPError { return e.localizedDescription }
        return "Could not verify the required files. Inspect this item in Codex."
    }
}

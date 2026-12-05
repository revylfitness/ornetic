import Foundation

/// Plugins and marketplaces in one profile, read straight from its files (no CLI, nothing started).
/// Installed state lives in the folder's `plugins/`; enabled state in its `settings.json`.
public struct PluginInventory: Sendable, Equatable {
    public struct Installed: Sendable, Equatable, Identifiable {
        public var id: String
        public var version: String?
        public var installPath: String?
        public var enabled: Bool
        public var mcpServers: [String: JSONValue]
        public var plugin: String { String(id.split(separator: "@").first ?? Substring(id)) }
        public var marketplace: String? { id.contains("@") ? String(id.split(separator: "@").last!) : nil }
    }
    public struct Marketplace: Sendable, Equatable, Identifiable {
        public var name: String
        /// Argument for `claude plugin marketplace add` (owner/repo, URL or path).
        public var addArgument: String?
        public var id: String { name }
    }

    public var installed: [Installed]
    public var marketplaces: [Marketplace]
    /// enabledPlugins entries in settings.json that aren't installed in this folder.
    public var enabledButMissing: [String]

    public static func read(folder: URL) -> PluginInventory {
        let pdir = folder.appendingPathComponent("plugins")
        let settings = SettingsInfo.read(folder.appendingPathComponent("settings.json"))
        var installed: [Installed] = []
        if let d = try? Data(contentsOf: pdir.appendingPathComponent("installed_plugins.json")),
           let v = try? JSONValue.parse(d), let plugins = v["plugins"]?.objectValue {
            for (id, entries) in plugins {
                let e = entries.arrayValue?.first(where: { $0["scope"]?.stringValue == "user" }) ?? entries.arrayValue?.first
                let path = e?["installPath"]?.stringValue
                installed.append(Installed(id: id, version: e?["version"]?.stringValue, installPath: path,
                                           enabled: settings.enabledPlugins[id] ?? false,
                                           mcpServers: path.map { mcpServers(installPath: URL(fileURLWithPath: $0)) } ?? [:]))
            }
        }
        var markets: [Marketplace] = []
        if let d = try? Data(contentsOf: pdir.appendingPathComponent("known_marketplaces.json")), let v = try? JSONValue.parse(d), let o = v.objectValue {
            for (name, m) in o {
                let src = m["source"]
                let arg = src?["repo"]?.stringValue ?? src?["url"]?.stringValue ?? src?["path"]?.stringValue
                markets.append(Marketplace(name: name, addArgument: arg))
            }
        }
        let ids = Set(installed.map(\.id))
        let missing = settings.enabledPlugins.filter { $0.value && !ids.contains($0.key) }.map(\.key).sorted()
        return PluginInventory(installed: installed.sorted { $0.id < $1.id }, marketplaces: markets.sorted { $0.name < $1.name },
                               enabledButMissing: missing)
    }

    /// MCP servers a plugin declares, from `.mcp.json` or `.claude-plugin/plugin.json`.
    public static func mcpServers(installPath: URL) -> [String: JSONValue] {
        for f in [installPath.appendingPathComponent(".mcp.json"), installPath.appendingPathComponent(".claude-plugin/plugin.json")] {
            if let d = try? Data(contentsOf: f), let v = try? JSONValue.parse(d) {
                if let s = v["mcpServers"]?.objectValue { return s }
                if f.lastPathComponent == ".mcp.json", let o = v.objectValue, o.values.allSatisfy({ $0.objectValue != nil }) { return o }
            }
        }
        return [:]
    }

    /// Servers from enabled plugins, named the way Claude Code shows them.
    public var pluginServers: [PluginServer] {
        installed.filter(\.enabled).flatMap { p in
            p.mcpServers.map { PluginServer(plugin: p.plugin, server: $0.key, definition: $0.value) }
        }.sorted { $0.namespacedName < $1.namespacedName }
    }
}

/// A named list of plugins (and the marketplaces they come from) assigned to profiles.
public struct PluginSets: Codable, Sendable, Equatable {
    public struct PluginSet: Codable, Sendable, Equatable {
        public var name: String
        public var plugins: [String]
        /// marketplace name -> add argument
        public var marketplaces: [String: String]
        public init(name: String, plugins: [String], marketplaces: [String: String]) {
            self.name = name; self.plugins = plugins; self.marketplaces = marketplaces
        }
    }
    public var version: Int = 1
    public var sets: [String: PluginSet] = [:]
    /// identity slug -> set id
    public var assignments: [String: String] = [:]

    public init() {}

    public static func load(_ env: PDEnvironment) -> PluginSets { (try? FileOps.readJSON(PluginSets.self, from: env.pluginSetsFile)) ?? PluginSets() }
    public func save(_ env: PDEnvironment) throws { try FileOps.writeJSON(self, to: env.pluginSetsFile) }

    /// A set from one profile's enabled plugins.
    public static func from(_ inv: PluginInventory, name: String) -> PluginSet {
        let enabled = inv.installed.filter(\.enabled)
        var markets: [String: String] = [:]
        for p in enabled { if let m = p.marketplace, let arg = inv.marketplaces.first(where: { $0.name == m })?.addArgument { markets[m] = arg } }
        return PluginSet(name: name, plugins: enabled.map(\.id).sorted(), marketplaces: markets)
    }
}

public enum PluginPlanBuilder {
    /// Ops to bring each assigned profile up to its plugin set. Installs run once per folder,
    /// enables once per settings file. Uninstalls are offered unticked.
    public static func plan(scan: MachineScan, sets: PluginSets, inventories: [String: PluginInventory]) -> ChangePlan {
        var ops: [PlanOp] = []
        var warnings: [String] = []
        var doneFolders = Set<String>(), doneSettings = Set<String>()
        for i in scan.identities {
            guard let setId = sets.assignments[i.slug], let set = sets.sets[setId], let inv = inventories[i.slug] else { continue }
            if scan.status(i.slug)?.settings.orgManaged == true { warnings.append("\(i.displayName): plugins may be managed by your organization.") }
            let folderNew = doneFolders.insert(i.folderKey).inserted
            let settingsNew = doneSettings.insert(i.settingsKey).inserted
            let have = Dictionary(uniqueKeysWithValues: inv.installed.map { ($0.id, $0) })
            if folderNew {
                let knownMarkets = Set(inv.marketplaces.map(\.name))
                let neededMarkets = Set(set.plugins.compactMap { id in have[id] == nil ? (id.split(separator: "@").count == 2 ? String(id.split(separator: "@")[1]) : nil) : nil })
                for m in neededMarkets.subtracting(knownMarkets).sorted() {
                    guard let arg = set.marketplaces[m] else { warnings.append("\(i.displayName): no source known for marketplace \(m)"); continue }
                    ops.append(PlanOp(kind: .marketplaceAdd, identitySlug: i.slug, name: m, argument: arg))
                }
                for id in set.plugins where have[id] == nil {
                    ops.append(PlanOp(kind: .pluginInstall, identitySlug: i.slug, name: id))
                }
                for p in inv.installed where !set.plugins.contains(p.id) {
                    ops.append(PlanOp(kind: .pluginUninstall, identitySlug: i.slug, name: p.id, included: false,
                                      note: "Not in the set \(set.name). Its data is kept."))
                }
            }
            if settingsNew {
                for id in set.plugins where have[id] != nil && have[id]?.enabled == false {
                    ops.append(PlanOp(kind: .pluginEnable, identitySlug: i.slug, name: id))
                }
            }
        }
        return ChangePlan(title: "Match plugin sets", ops: ops, warnings: warnings)
    }
}

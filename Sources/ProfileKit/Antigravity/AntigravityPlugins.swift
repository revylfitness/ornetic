import Foundation

/// One plugin installed under an Antigravity config folder's `plugins/` directory. Read-only.
public struct AntigravityPluginInfo: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var displayName: String
    public var version: String?
    public var enabled: Bool
    public var skillCount: Int
    public var agentCount: Int
    public var mcpServerCount: Int

    public init(id: String, name: String? = nil, displayName: String, version: String?, enabled: Bool, skillCount: Int, agentCount: Int, mcpServerCount: Int) {
        self.id = id; self.name = name ?? id; self.displayName = displayName; self.version = version; self.enabled = enabled
        self.skillCount = skillCount; self.agentCount = agentCount; self.mcpServerCount = mcpServerCount
    }

    /// Plain summary for the Account page (no banned UI words).
    public var detail: String {
        var parts: [String] = []
        if !enabled { parts.append("Disabled") }
        if let v = version, !v.isEmpty { parts.append(v) }
        var counts: [String] = []
        if skillCount > 0 { counts.append("\(skillCount) skill\(skillCount == 1 ? "" : "s")") }
        if agentCount > 0 { counts.append("\(agentCount) agent\(agentCount == 1 ? "" : "s")") }
        if mcpServerCount > 0 { counts.append("\(mcpServerCount) server\(mcpServerCount == 1 ? "" : "s")") }
        if !counts.isEmpty { parts.append(counts.joined(separator: ", ")) }
        return parts.isEmpty ? (enabled ? "Enabled" : "Disabled") : parts.joined(separator: " · ")
    }
}

/// Reads Antigravity plugins and their bundled MCP servers directly from `<dir>/plugins/`. Read-only.
public enum AntigravityPlugins {
    public struct Report: Sendable, Equatable {
        public var plugins: [AntigravityPluginInfo] = []
        public var pluginServers: [PluginServer] = []
        public init(plugins: [AntigravityPluginInfo] = [], pluginServers: [PluginServer] = []) {
            self.plugins = plugins; self.pluginServers = pluginServers
        }
    }

    public static func read(folder: URL) -> Report {
        let pdir = folder.appendingPathComponent("plugins")
        guard FileOps.isDirectory(pdir),
              let names = try? FileManager.default.contentsOfDirectory(atPath: pdir.path) else {
            return Report()
        }
        let enabledOverrides = readEnabledMap(folder: folder)
        var plugins: [AntigravityPluginInfo] = []
        var servers: [PluginServer] = []
        for entry in names.sorted() where !entry.hasPrefix(".") {
            let dir = pdir.appendingPathComponent(entry)
            guard FileOps.isDirectory(dir) else { continue }
            let manifest = readManifest(dir)
            let mcp = readMCPServers(dir)
            let skillCount = countSkills(dir)
            let agentCount = countAgents(dir)
            guard manifest != nil || !mcp.isEmpty || skillCount > 0 || agentCount > 0 else { continue }
            let name = manifest?["name"]?.stringValue ?? entry
            let display = manifest?["displayName"]?.stringValue ?? name
            let version = manifest?["version"]?.stringValue
            let enabled = enabledOverrides[entry] ?? enabledOverrides[name] ?? true
            plugins.append(AntigravityPluginInfo(id: entry, name: name, displayName: display, version: version, enabled: enabled,
                                                 skillCount: skillCount, agentCount: agentCount, mcpServerCount: mcp.count))
            if enabled {
                for (serverName, def) in mcp {
                    servers.append(PluginServer(plugin: name, server: serverName, definition: def))
                }
            }
        }
        servers.sort { $0.namespacedName < $1.namespacedName }
        return Report(plugins: plugins, pluginServers: servers)
    }

    /// Names of skills installed by any plugin under `<dir>/plugins/*/skills/`.
    public static func pluginSkillNames(folder: URL) -> Set<String> {
        let pdir = folder.appendingPathComponent("plugins")
        guard FileOps.isDirectory(pdir),
              let names = try? FileManager.default.contentsOfDirectory(atPath: pdir.path) else { return [] }
        var out = Set<String>()
        for entry in names where !entry.hasPrefix(".") {
            let sdir = pdir.appendingPathComponent(entry).appendingPathComponent("skills")
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: sdir.path) else { continue }
            for n in items where !n.hasPrefix(".") {
                let p = sdir.appendingPathComponent(n)
                if FileOps.isDirectory(p), let sname = CodexSkills.skillName(p) { out.insert(sname) }
            }
        }
        return out
    }

    private static func readEnabledMap(folder: URL) -> [String: Bool] {
        let cfg = folder.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: cfg),
              let root = try? JSONValue.parse(data),
              let plugins = root["plugins"]?.objectValue else { return [:] }
        var out: [String: Bool] = [:]
        for (k, v) in plugins {
            if let enabled = v["enabled"]?.boolValue { out[k] = enabled }
        }
        return out
    }

    private static func readManifest(_ dir: URL) -> [String: JSONValue]? {
        for rel in ["plugin.json", ".claude-plugin/plugin.json"] {
            let f = dir.appendingPathComponent(rel)
            if let data = try? Data(contentsOf: f), let obj = (try? JSONValue.parse(data))?.objectValue { return obj }
        }
        return nil
    }

    private static func readMCPServers(_ dir: URL) -> [String: JSONValue] {
        let f = dir.appendingPathComponent("mcp_config.json")
        guard let data = try? Data(contentsOf: f),
              let root = try? JSONValue.parse(data),
              let m = root["mcpServers"]?.objectValue else { return [:] }
        return m.mapValues { AntigravityServer.toClaude($0) }
    }

    private static func countSkills(_ dir: URL) -> Int {
        let sdir = dir.appendingPathComponent("skills")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: sdir.path) else { return 0 }
        return names.filter { n in
            !n.hasPrefix(".") && FileOps.exists(sdir.appendingPathComponent(n).appendingPathComponent("SKILL.md"))
        }.count
    }

    private static func countAgents(_ dir: URL) -> Int {
        let adir = dir.appendingPathComponent("agents")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: adir.path) else { return 0 }
        return names.filter { !$0.hasPrefix(".") && $0.hasSuffix(".md") }.count
    }
}

/// Read-only presence check for Antigravity local state files (existence only; never reads credentials).
public enum AntigravityLogin {
    public static func exists(home: URL, dir: URL, isDefault: Bool) -> Bool {
        if isDefault {
            let gemini = home.appendingPathComponent(".gemini")
            return FileOps.exists(gemini.appendingPathComponent("antigravity-cli/jetski_state.pbtxt"))
                || FileOps.exists(gemini.appendingPathComponent("antigravity/antigravity_state.pbtxt"))
        }
        return FileOps.exists(dir.appendingPathComponent("config.json"))
    }
}

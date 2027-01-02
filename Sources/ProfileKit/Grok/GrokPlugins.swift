import Darwin
import Foundation

/// One plugin installed under a Grok Build home (`$GROK_HOME/installed-plugins/` or `$GROK_HOME/plugins/`). Read-only.
public struct GrokPluginInfo: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var displayName: String
    public var version: String?
    public var marketplace: String?
    public var enabled: Bool
    public var skillCount: Int
    public var agentCount: Int
    public var commandCount: Int
    public var hookCount: Int
    public var mcpServerCount: Int

    public init(id: String, name: String, displayName: String, version: String?, marketplace: String?,
                enabled: Bool, skillCount: Int, agentCount: Int, commandCount: Int, hookCount: Int, mcpServerCount: Int) {
        self.id = id; self.name = name; self.displayName = displayName; self.version = version
        self.marketplace = marketplace; self.enabled = enabled; self.skillCount = skillCount
        self.agentCount = agentCount; self.commandCount = commandCount; self.hookCount = hookCount
        self.mcpServerCount = mcpServerCount
    }

    /// Plain summary for the Account page (Copy.banned-clean).
    public var detail: String {
        var parts: [String] = []
        if !enabled { parts.append("Disabled") }
        if let v = version, !v.isEmpty { parts.append(v) }
        if let m = marketplace, !m.isEmpty { parts.append(m) }
        var counts: [String] = []
        if skillCount > 0 { counts.append("\(skillCount) skill\(skillCount == 1 ? "" : "s")") }
        if agentCount > 0 { counts.append("\(agentCount) agent\(agentCount == 1 ? "" : "s")") }
        if commandCount > 0 { counts.append("\(commandCount) command\(commandCount == 1 ? "" : "s")") }
        if hookCount > 0 { counts.append("\(hookCount) hook\(hookCount == 1 ? "" : "s")") }
        if mcpServerCount > 0 { counts.append("\(mcpServerCount) server\(mcpServerCount == 1 ? "" : "s")") }
        if !counts.isEmpty { parts.append(counts.joined(separator: ", ")) }
        return parts.isEmpty ? (enabled ? "Enabled" : "Disabled") : parts.joined(separator: " · ")
    }
}

/// Read-only scanner for Grok Build plugins, bundled MCP servers, skills and agents.
/// Uses bounded O_NOFOLLOW regular-file reads only and never starts a subprocess.
public enum GrokPlugins {
    public struct Report: Sendable, Equatable {
        public var plugins: [GrokPluginInfo] = []
        public var pluginServers: [PluginServer] = []
        public init(plugins: [GrokPluginInfo] = [], pluginServers: [PluginServer] = []) {
            self.plugins = plugins; self.pluginServers = pluginServers
        }
    }

    static let maxReadBytes = 4 << 20

    public static func read(folder: URL) -> Report {
        let (enabledSet, disabledSet) = readEnablement(folder: folder)
        var plugins: [GrokPluginInfo] = []
        var servers: [PluginServer] = []
        var seenDirs = Set<String>()

        func isEnabled(name: String, id: String) -> Bool {
            if disabledSet.contains(name) || disabledSet.contains(id) { return false }
            if enabledSet.isEmpty { return true }
            return enabledSet.contains(name) || enabledSet.contains(id)
        }

        // 1. Registry-installed plugins (`$GROK_HOME/installed-plugins/registry.json`).
        let installedRoot = folder.appendingPathComponent("installed-plugins")
        let regFile = installedRoot.appendingPathComponent("registry.json")
        if let regData = boundedRead(regFile),
           let root = try? JSONValue.parse(regData),
           let repos = root["repos"]?.objectValue {
            for repoKey in repos.keys.sorted() {
                guard let repoObj = repos[repoKey]?.objectValue else { continue }
                let mktName = repoObj["marketplace"]?["source_display_name"]?.stringValue
                let dir: URL
                if let p = repoObj["path"]?.stringValue, !p.isEmpty {
                    dir = URL(fileURLWithPath: p)
                } else {
                    dir = installedRoot.appendingPathComponent(repoKey)
                }
                guard FileOps.isDirectory(dir), seenDirs.insert(FileOps.realPath(dir)).inserted else { continue }
                let pluginEntries = repoObj["plugins"]?.objectValue ?? [:]
                let manifest = readManifest(dir)
                let fallbackName = manifest?["name"]?.stringValue ?? pluginEntries.keys.sorted().first ?? repoKey
                let pluginNames = pluginEntries.isEmpty ? [fallbackName] : pluginEntries.keys.sorted()
                for pname in pluginNames {
                    let entryVersion = pluginEntries[pname]?["version"]?.stringValue ?? manifest?["version"]?.stringValue
                    let display = manifest?["displayName"]?.stringValue ?? pname
                    let id = mktName.map { "\(pname)@\($0)" } ?? pname
                    let enabled = isEnabled(name: pname, id: id)
                    let mcp = readMCPServers(dir, manifest: manifest)
                    plugins.append(GrokPluginInfo(
                        id: id, name: pname, displayName: display, version: entryVersion, marketplace: mktName,
                        enabled: enabled, skillCount: countSkills(dir), agentCount: countAgents(dir),
                        commandCount: countCommands(dir), hookCount: countHooks(dir, manifest: manifest),
                        mcpServerCount: mcp.count))
                    if enabled {
                        for (sName, def) in mcp {
                            servers.append(PluginServer(plugin: pname, server: sName, definition: def))
                        }
                    }
                }
            }
        }

        // 2. Drop-in plugins directly under `$GROK_HOME/plugins/`.
        let dropDir = folder.appendingPathComponent("plugins")
        if FileOps.isDirectory(dropDir),
           let entries = try? FileManager.default.contentsOfDirectory(atPath: dropDir.path) {
            for entry in entries.sorted() where !entry.hasPrefix(".") {
                let dir = dropDir.appendingPathComponent(entry)
                guard FileOps.isDirectory(dir), seenDirs.insert(FileOps.realPath(dir)).inserted else { continue }
                let manifest = readManifest(dir)
                let mcp = readMCPServers(dir, manifest: manifest)
                let skills = countSkills(dir), agents = countAgents(dir), cmds = countCommands(dir), hooks = countHooks(dir, manifest: manifest)
                guard manifest != nil || !mcp.isEmpty || skills > 0 || agents > 0 || cmds > 0 || hooks > 0 else { continue }
                let name = manifest?["name"]?.stringValue ?? entry
                let display = manifest?["displayName"]?.stringValue ?? name
                let version = manifest?["version"]?.stringValue
                let enabled = isEnabled(name: name, id: entry)
                plugins.append(GrokPluginInfo(
                    id: entry, name: name, displayName: display, version: version, marketplace: nil,
                    enabled: enabled, skillCount: skills, agentCount: agents, commandCount: cmds,
                    hookCount: hooks, mcpServerCount: mcp.count))
                if enabled {
                    for (sName, def) in mcp {
                        servers.append(PluginServer(plugin: name, server: sName, definition: def))
                    }
                }
            }
        }

        plugins.sort { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        servers.sort { $0.namespacedName < $1.namespacedName }
        return Report(plugins: plugins, pluginServers: servers)
    }

    /// Names of skills provided by installed Grok Build plugins.
    public static func pluginSkillNames(folder: URL) -> Set<String> {
        var out = Set<String>()
        for dir in pluginDirectories(folder: folder) {
            let sdir = dir.appendingPathComponent("skills")
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: sdir.path) else { continue }
            for n in items where !n.hasPrefix(".") {
                let p = sdir.appendingPathComponent(n)
                if FileOps.isDirectory(p), let sname = CodexSkills.skillName(p) { out.insert(sname) }
            }
        }
        return out
    }

    /// Names of agents provided by installed Grok Build plugins.
    public static func pluginAgentNames(folder: URL) -> Set<String> {
        var out = Set<String>()
        for dir in pluginDirectories(folder: folder) {
            let adir = dir.appendingPathComponent("agents")
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: adir.path) else { continue }
            for n in items where GrokAgents.validFileName(n) {
                let p = adir.appendingPathComponent(n)
                if GrokAgents.isRegularFollowingLinks(p) { out.insert(GrokAgents.agentName(p)) }
            }
        }
        return out
    }

    private static func pluginDirectories(folder: URL) -> [URL] {
        var dirs: [URL] = []
        var seen = Set<String>()
        let installedRoot = folder.appendingPathComponent("installed-plugins")
        if let data = boundedRead(installedRoot.appendingPathComponent("registry.json")),
           let root = try? JSONValue.parse(data),
           let repos = root["repos"]?.objectValue {
            for k in repos.keys.sorted() {
                let dir = repos[k]?["path"]?.stringValue.map { URL(fileURLWithPath: $0) }
                    ?? installedRoot.appendingPathComponent(k)
                if FileOps.isDirectory(dir), seen.insert(FileOps.realPath(dir)).inserted { dirs.append(dir) }
            }
        }
        let dropDir = folder.appendingPathComponent("plugins")
        if let names = try? FileManager.default.contentsOfDirectory(atPath: dropDir.path) {
            for n in names.sorted() where !n.hasPrefix(".") {
                let dir = dropDir.appendingPathComponent(n)
                if FileOps.isDirectory(dir), seen.insert(FileOps.realPath(dir)).inserted { dirs.append(dir) }
            }
        }
        return dirs
    }

    private static func readEnablement(folder: URL) -> (enabled: Set<String>, disabled: Set<String>) {
        guard let data = boundedRead(folder.appendingPathComponent("config.toml")),
              let doc = try? TOMLDocument(data: data),
              let plugins = doc.root["plugins"]?.tableValue else { return ([], []) }
        let enabled = Set((plugins["enabled"]?.arrayValue ?? []).compactMap(\.stringValue))
        let disabled = Set((plugins["disabled"]?.arrayValue ?? []).compactMap(\.stringValue))
        return (enabled, disabled)
    }

    private static func readManifest(_ dir: URL) -> [String: JSONValue]? {
        for rel in [".grok-plugin/plugin.json", ".claude-plugin/plugin.json", "plugin.json"] {
            if let data = boundedRead(dir.appendingPathComponent(rel)),
               let obj = (try? JSONValue.parse(data))?.objectValue { return obj }
        }
        return nil
    }

    private static func readMCPServers(_ dir: URL, manifest: [String: JSONValue]?) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        func merge(_ v: JSONValue) {
            let map = v["mcpServers"]?.objectValue ?? v.objectValue ?? [:]
            for (k, def) in map where def.objectValue != nil { out[k] = def }
        }
        if let data = boundedRead(dir.appendingPathComponent(".mcp.json")),
           let v = try? JSONValue.parse(data) { merge(v) }
        if let m = manifest?["mcpServers"] {
            if let rel = m.stringValue, !rel.hasPrefix("/"), !rel.contains(".."),
               let data = boundedRead(dir.appendingPathComponent(rel)),
               let v = try? JSONValue.parse(data) { merge(v) }
            else { merge(m) }
        }
        return out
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
        return names.filter { GrokAgents.validFileName($0) }.count
    }

    private static func countCommands(_ dir: URL) -> Int {
        let cdir = dir.appendingPathComponent("commands")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: cdir.path) else { return 0 }
        return names.filter { !$0.hasPrefix(".") && $0.hasSuffix(".md") }.count
    }

    private static func countHooks(_ dir: URL, manifest: [String: JSONValue]?) -> Int {
        var total = 0
        func countValue(_ v: JSONValue) {
            let events = (v["hooks"] ?? v).objectValue ?? [:]
            for (_, rows) in events {
                for rule in rows.arrayValue ?? [] { total += (rule["hooks"]?.arrayValue ?? []).count }
            }
        }
        if let data = boundedRead(dir.appendingPathComponent("hooks/hooks.json")),
           let v = try? JSONValue.parse(data) { countValue(v) }
        if let h = manifest?["hooks"] {
            if let rel = h.stringValue, !rel.hasPrefix("/"), !rel.contains(".."),
               let data = boundedRead(dir.appendingPathComponent(rel)),
               let v = try? JSONValue.parse(data) { countValue(v) }
            else { countValue(h) }
        }
        return total
    }

    private static func boundedRead(_ url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= maxReadBytes else { return nil }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > maxReadBytes { return nil }
        }
        return data
    }
}

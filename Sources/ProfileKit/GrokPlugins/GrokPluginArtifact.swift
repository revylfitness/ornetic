import Foundation

/// Reviewed Grok Build plugin artifact. Enumerates active skills, agents, commands, hooks, and MCP servers.
/// Every user-facing line is Copy.banned-clean.
struct GPArtifact: Sendable {
    static let pluginManifests = [".grok-plugin/plugin.json", ".claude-plugin/plugin.json", "plugin.json"]

    let version: String
    var skills: Int = 0
    var agents: Int = 0
    var commands: Int = 0
    var hooks = [String]()
    var servers = [String]()
    var serverDefinitions = [String: JSONValue]()

    init(_ dir: URL, expected: String) throws {
        let m = try CPFiles.manifest(dir, Self.pluginManifests)
        try cpRequire(m["name"]?.stringValue == expected, "The package manifest names a different plugin.")
        guard let keys = m.objectValue?.keys else { throw CPError.refused("Invalid plugin manifest.") }
        let supported: Set<String> = [
            "name", "version", "description", "author", "homepage", "repository", "license", "keywords", "skills",
            "commands", "agents", "dependencies", "hooks", "mcpServers", "interface", "displayName", "category",
            "readme", "icon", "$schema",
        ]
        try cpRequire(
            Set(keys).isSubset(of: supported),
            "This plugin declares a component Ornetic cannot review. Inspect it in Grok Build.")
        for path in [".lsp.json", ".app.json", ".apps.json"] {
            try cpRequire(
                try CPFiles.info(CPFiles.path(dir, path)) == nil,
                "This plugin has an unsupported executable component.")
        }
        version = m["version"]?.stringValue ?? "local"
        try cpRequire(CPFiles.safeText(version, max: 96), "Unsupported version text.")

        func content(_ value: JSONValue) throws -> JSONValue {
            if let s = value.stringValue {
                guard let rel = CPFiles.safeRelative(s), rel != "." else {
                    throw CPError.refused("An external declaration cannot be reviewed.")
                }
                return try CPFiles.json(CPFiles.path(dir, rel))
            }
            return value
        }

        var seen = Set<String>(), declarationCount = 0
        func checkDeclaration(_ depth: Int) throws {
            declarationCount += 1
            try cpRequire(depth <= 12 && declarationCount <= 256, "Too many nested plugin declarations to review.")
        }

        func hookFile(_ input: JSONValue, depth: Int = 0) throws {
            try checkDeclaration(depth)
            let j = try content(input)
            if let a = j.arrayValue {
                for v in a { try hookFile(v, depth: depth + 1) }
                return
            }
            guard let events = (j["hooks"] ?? j).objectValue else { throw CPError.refused("Unknown hook declaration.") }
            for (event, rows) in events.sorted(by: { $0.key < $1.key }) {
                guard PluginID.isSafeName(event), let rules = rows.arrayValue else {
                    throw CPError.refused("Unknown hook event.")
                }
                for rule in rules {
                    let matcher = rule["matcher"]?.stringValue ?? "*"
                    guard CPFiles.safeText(matcher), let actions = rule["hooks"]?.arrayValue else {
                        throw CPError.refused("Unsupported hook rule.")
                    }
                    for h in actions {
                        guard h["type"]?.stringValue == "command", let cmd = h["command"]?.stringValue,
                              CPArtifact.displayable(cmd)
                        else { throw CPError.refused("A hook cannot be shown safely. Review it in Grok Build.") }
                        let text = event + " (" + matcher + "): " + cmd
                        if seen.insert(text).inserted { hooks.append(text) }
                    }
                }
            }
        }
        let hooksFile = try CPFiles.path(dir, "hooks/hooks.json")
        if try CPFiles.info(hooksFile) != nil { try hookFile(CPFiles.json(hooksFile)) }
        if let h = m["hooks"] { try hookFile(h) }

        func serverFile(_ input: JSONValue, depth: Int = 0) throws {
            try checkDeclaration(depth)
            let j = try content(input)
            if let a = j.arrayValue {
                for v in a { try serverFile(v, depth: depth + 1) }
                return
            }
            guard let ds = (j["mcpServers"] ?? j).objectValue else { throw CPError.refused("Unsupported MCP declaration.") }
            for (n, v) in ds.sorted(by: { $0.key < $1.key }) {
                try cpRequire(PluginID.isSafeName(n), "Invalid MCP server name.")
                var action: String
                if let cmd = v["command"]?.stringValue {
                    try cpRequire(
                        v["url"] == nil && (v["type"] == nil || v["type"]?.stringValue == "stdio")
                            && (v["args"] == nil || v["args"]?.arrayValue != nil), "Ambiguous MCP command.")
                    let a = v["args"]?.arrayValue ?? []
                    guard CPArtifact.displayable(cmd), a.allSatisfy({ $0.stringValue.map(CPArtifact.displayable) == true }) else {
                        throw CPError.refused("MCP command cannot be shown safely.")
                    }
                    action = ([cmd] + a.compactMap(\.stringValue)).map { arg in
                        arg.unicodeScalars.allSatisfy {
                            !CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"\\")).contains($0)
                        } ? arg : JSONValue.string(arg).canonicalString
                    }.joined(separator: " ")
                } else if let url = v["url"]?.stringValue, let c = URLComponents(string: url), c.scheme == "https",
                          let host = c.host, !host.isEmpty, c.user == nil, c.password == nil, c.query == nil,
                          c.fragment == nil, CPArtifact.displayable(url)
                {
                    try cpRequire(
                        v["type"] == nil || ["http", "sse", "streamable-http"].contains(v["type"]?.stringValue ?? ""),
                        "Unsupported MCP transport.")
                    let transport = v["type"]?.stringValue ?? "HTTPS"
                    action = transport + " · " + url
                } else {
                    throw CPError.refused("Unknown MCP transport.")
                }
                if let existing = serverDefinitions[n] {
                    try cpRequire(existing == v, "Conflicting MCP declarations.")
                    continue
                }
                serverDefinitions[n] = v
                servers.append(n + ": " + action)
            }
        }
        let mcp = try CPFiles.path(dir, ".mcp.json")
        if try CPFiles.info(mcp) != nil { try serverFile(CPFiles.json(mcp)) }
        if let v = m["mcpServers"] { try serverFile(v) }

        let skillsDir = try CPFiles.path(dir, "skills")
        for s in try CPFiles.children(skillsDir) where !s.hasPrefix(".") {
            let p = try CPFiles.path(skillsDir, s + "/SKILL.md")
            if try CPFiles.info(p) != nil { skills += 1 }
        }
        let agentsDir = try CPFiles.path(dir, "agents")
        agents = try CPFiles.children(agentsDir).filter { GrokAgents.validFileName($0) }.count
        let cmdsDir = try CPFiles.path(dir, "commands")
        commands = try CPFiles.children(cmdsDir).filter { !$0.hasPrefix(".") && $0.hasSuffix(".md") }.count
        hooks.sort()
        servers.sort()
    }

    var summaryLine: String? {
        var parts = [String]()
        if skills > 0 { parts.append("\(skills) skill\(skills == 1 ? "" : "s")") }
        if agents > 0 { parts.append("\(agents) agent\(agents == 1 ? "" : "s")") }
        if commands > 0 { parts.append("\(commands) command\(commands == 1 ? "" : "s")") }
        if !hooks.isEmpty { parts.append("\(hooks.count) hook\(hooks.count == 1 ? "" : "s")") }
        if !servers.isEmpty { parts.append("\(servers.count) MCP server\(servers.count == 1 ? "" : "s")") }
        return parts.isEmpty ? nil : "Includes: " + parts.joined(separator: ", ") + "."
    }
}

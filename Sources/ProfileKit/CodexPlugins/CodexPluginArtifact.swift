import Foundation

/// Raw review text exists only in memory; saved plans retain the digest. UI and CLI call the same reader.
struct CPArtifact: Sendable {
    let version: String
    var hooks = [String](), servers = [String](), ignored = [String]()
    var serverDefinitions = [String: JSONValue]()
    init(_ dir: URL, expected: String) throws {
        let m = try CPFiles.manifest(dir, CPFiles.pluginManifests)
        try cpRequire(m["name"]?.stringValue == expected, "The package manifest names a different plugin.")
        guard let keys = m.objectValue?.keys else { throw CPError.refused("Invalid plugin manifest.") }
        let supported: Set<String> = [
            "name", "version", "description", "author", "homepage", "repository", "license", "keywords", "skills",
            "commands", "agents", "dependencies", "hooks", "mcpServers", "interface", "displayName", "category", "readme",
            "icon", "$schema",
        ]
        try cpRequire(
            Set(keys).isSubset(of: supported), "This plugin declares a component Ornetic cannot review. Inspect it in Codex."
        )
        for path in [".lsp.json", ".app.json", ".apps.json"] {
            try cpRequire(
                try CPFiles.info(CPFiles.path(dir, path)) == nil, "This plugin has an unsupported executable component.")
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
                        guard h["type"]?.stringValue == "command", let cmd = h["command"]?.stringValue, Self.displayable(cmd)
                        else { throw CPError.refused("A hook cannot be shown safely. Review it in Codex.") }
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
                    guard Self.displayable(cmd), a.allSatisfy({ $0.stringValue.map(Self.displayable) == true }) else {
                        throw CPError.refused("MCP command cannot be shown safely.")
                    }
                    action = ([cmd] + a.compactMap(\.stringValue)).map { arg in
                        arg.unicodeScalars.allSatisfy {
                            !CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"\\")).contains($0)
                        } ? arg : JSONValue.string(arg).canonicalString
                    }.joined(separator: " ")
                } else if let url = v["url"]?.stringValue, let c = URLComponents(string: url), c.scheme == "https",
                    let host = c.host, !host.isEmpty, c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
                    Self.displayable(url)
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
        let agents = try CPFiles.children(CPFiles.path(dir, "agents")).filter { $0.hasSuffix(".md") }.count
        if agents > 0 { ignored.append("Codex ignores \(agents) Claude agent\(agents==1 ? "" : "s").") }
        if m["dependencies"] != nil { ignored.append("Codex ignores the declared plugin dependencies.") }
        hooks.sort()
        servers.sort()
    }
    static func displayable(_ text: String) -> Bool {
        CPFiles.safeText(text, max: 1024)
            && !["bearer ", "password=", "token=", "api_key=", "authorization:"].contains { text.lowercased().contains($0) }
    }
}

extension PluginInventory {
    /// No remote/cache-only badge. Read the bounded registered artifact, reject conflicting declarations.
    public static func read(identity: Identity) -> PluginInventory {
        if identity.isAntigravity {
            let report = AntigravityPlugins.read(folder: identity.dir)
            let serversByPlugin = Dictionary(grouping: report.pluginServers, by: \.plugin)
            let installed = report.plugins.map { p in
                let mcp = Dictionary(uniqueKeysWithValues: (serversByPlugin[p.name] ?? []).map { ($0.server, $0.definition) })
                return Installed(id: p.id, version: p.version, installPath: identity.dir.appendingPathComponent("plugins/\(p.id)").path,
                                 enabled: p.enabled, mcpServers: mcp)
            }
            return .init(installed: installed, marketplaces: [], enabledButMissing: [])
        }
        if identity.isGrok {
            let report = GrokPlugins.read(folder: identity.dir)
            let serversByPlugin = Dictionary(grouping: report.pluginServers, by: \.plugin)
            let installed = report.plugins.map { p in
                let mcp = Dictionary(uniqueKeysWithValues: (serversByPlugin[p.name] ?? []).map { ($0.server, $0.definition) })
                return Installed(id: p.id, version: p.version, installPath: identity.dir.appendingPathComponent("installed-plugins").path,
                                 enabled: p.enabled, mcpServers: mcp)
            }
            return .init(installed: installed, marketplaces: [], enabledButMissing: [])
        }
        guard identity.isCodex else { return read(folder: identity.dir) }
        var installed = [Installed]()
        if let home = try? CPFiles.canonical(identity.dir), let conf = try? CPConfig(home) {
            for (id, on) in conf.plugins.sorted(by: { $0.key < $1.key }) where on {
                guard let d = PluginID(id), d.isSafe, let dir = try? CodexPluginReport.installedDir(home, id: d),
                    let a = try? CPArtifact(dir, expected: d.name), a.version == dir.lastPathComponent
                else { continue }
                installed.append(
                    .init(id: id, version: a.version, installPath: dir.path, enabled: true, mcpServers: a.serverDefinitions))
            }
        }
        let copies = Dictionary(grouping: installed, by: \.plugin)
        return .init(installed: installed.filter { copies[$0.plugin]?.count == 1 }, marketplaces: [], enabledButMissing: [])
    }
}

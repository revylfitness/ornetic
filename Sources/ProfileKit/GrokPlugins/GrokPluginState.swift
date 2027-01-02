import Darwin
import Foundation

public enum GrokPluginAction: String, Codable, Sendable {
    case addMarketplace, install, installAnyway, updateMarketplace, updatePlugin
}

public struct GrokPluginPrefs: Codable, Sendable {
    var version = 1
    public internal(set) var autoInstall = false, autoUpdate = false
    public var disabledMembers = [String]()
    public var follows = [String: String]()
    public var skips = [String: [String]]()

    public static let automationReason =
        "This Grok Build version cannot protect a shared account during automatic changes. Review changes manually."

    static func file(_ env: PDEnvironment) -> URL {
        env.appSupport.appendingPathComponent("grok-plugin-prefs.json")
    }

    static func load(_ env: PDEnvironment) throws -> Self {
        let u = file(env)
        guard try CPFiles.info(u) != nil else { return Self() }
        let d = try CPFiles.data(u)
        let j = try JSONValue.parse(d)
        guard let o = j.objectValue,
              Set(o.keys) == ["version", "autoInstall", "autoUpdate", "disabledMembers", "follows", "skips"],
              case .int(1)? = o["version"]
        else { throw CPError.refused("Grok Build plugin preferences are unreadable.") }
        return try JSONDecoder().decode(Self.self, from: d)
    }

    public static func damagedEvidence(_ env: PDEnvironment) throws -> String {
        guard (try? load(env)) == nil else { throw CPError.refused("The preferences are already readable.") }
        return Hashing.sha256Hex(try CPFiles.data(file(env)))
    }

    public static func resetDamaged(_ env: PDEnvironment, evidence: String) throws {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        try cpRequire(try damagedEvidence(env) == evidence, "Preferences changed since review.")
        try FileOps.writeJSON(Self(), to: file(env))
    }

    public static func change(_ env: PDEnvironment, _ update: (inout Self) -> Void) throws {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        var p = try load(env)
        update(&p)
        p.autoInstall = false
        p.autoUpdate = false
        try FileOps.writeJSON(p, to: file(env))
    }
}

/// Normalized view of `$GROK_HOME/config.toml` for plugin synchronization.
/// Unrelated TOML tables stay private and are compared only via keyed canonical digest.
struct GPConfig: Sendable {
    struct MarketEntry: Equatable, Sendable {
        let name: String
        let git: String?
        let branch: String?
        let remote: CPRemote?
        let rawTable: [String: TOMLValue]
    }

    let root: [String: TOMLValue]
    let markets: [MarketEntry]
    let enabled: [String]
    let disabled: [String]
    let paths: [String]

    init(_ home: URL) throws {
        let file = try CPFiles.path(home, "config.toml")
        root = try CPFiles.info(file) == nil ? [:] : TOMLDocument(data: CPFiles.data(file)).root

        var entries = [MarketEntry]()
        var seenNames = Set<String>()
        if let mktVal = root["marketplace"] {
            guard let mktTable = mktVal.tableValue else {
                throw CPError.refused("Malformed marketplace configuration.")
            }
            if let srcVal = mktTable["sources"] {
                guard let arr = srcVal.arrayValue else {
                    throw CPError.refused("Malformed marketplace list.")
                }
                for item in arr {
                    guard let t = item.tableValue else {
                        throw CPError.refused("Malformed marketplace entry.")
                    }
                    guard let name = t["name"]?.stringValue,
                          CPFiles.safeText(name, max: 128),
                          !name.contains("/"), !name.contains("@"), name != ".", name != ".."
                    else {
                        throw CPError.refused("Invalid marketplace name.")
                    }
                    try cpRequire(seenNames.insert(name.lowercased()).inserted, "Duplicate marketplace name.")
                    let git = t["git"]?.stringValue
                    let branch = t["branch"]?.stringValue
                    if t["branch"] != nil && branch == nil {
                        throw CPError.refused("Invalid marketplace branch.")
                    }
                    var parsedRemote: CPRemote? = nil
                    if let git {
                        let ref: String?
                        if let branch {
                            ref = branch.hasPrefix("refs/heads/") ? String(branch.dropFirst("refs/heads/".count)) : branch
                        } else {
                            ref = nil
                        }
                        parsedRemote = try? CPRemote(git, ref: ref)
                    }
                    entries.append(MarketEntry(name: name, git: git, branch: branch, remote: parsedRemote, rawTable: t))
                }
            }
        }
        markets = entries

        func stringList(_ v: TOMLValue?, label: String) throws -> [String] {
            guard let v else { return [] }
            guard let arr = v.arrayValue else { throw CPError.refused("Malformed \(label) list.") }
            var out = [String]()
            for item in arr {
                guard let s = item.stringValue else { throw CPError.refused("Malformed \(label) entry.") }
                out.append(s)
            }
            return out
        }

        if let pVal = root["plugins"] {
            guard let pTable = pVal.tableValue else { throw CPError.refused("Malformed plugin configuration.") }
            enabled = try stringList(pTable["enabled"], label: "enabled plugin")
            disabled = try stringList(pTable["disabled"], label: "disabled plugin")
            paths = try stringList(pTable["paths"], label: "plugin path")
        } else {
            enabled = []
            disabled = []
            paths = []
        }
    }

    var marketNames: Set<String> { Set(markets.map(\.name)) }

    func market(named name: String) -> MarketEntry? {
        markets.first { $0.name == name }
    }

    func matchingMarkets(remote: CPRemote) -> [MarketEntry] {
        markets.filter { $0.remote == remote }
    }

    func isEnabled(pluginName: String, id: String) -> Bool {
        if disabled.contains(pluginName) || disabled.contains(id) { return false }
        if enabled.isEmpty { return true }
        return enabled.contains(pluginName) || enabled.contains(id)
    }

    func isDisabled(pluginName: String, id: String) -> Bool {
        disabled.contains(pluginName) || disabled.contains(id)
    }

    func hasExternalPaths(home: URL, userHome: URL) -> Bool {
        guard !paths.isEmpty else { return false }
        let canonHome = (try? CPFiles.canonical(home).path) ?? home.standardizedFileURL.path
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let expanded: URL
            if trimmed == "~" {
                expanded = userHome
            } else if trimmed.hasPrefix("~/") {
                expanded = userHome.appendingPathComponent(String(trimmed.dropFirst(2)))
            } else if trimmed.hasPrefix("/") {
                expanded = URL(fileURLWithPath: trimmed)
            } else {
                expanded = home.appendingPathComponent(trimmed)
            }
            let resolved = (try? CPFiles.canonical(expanded).path) ?? expanded.standardizedFileURL.path
            if resolved != canonHome && !resolved.hasPrefix(canonHome + "/") {
                return true
            }
        }
        return false
    }

    /// Computes Grok Build's deterministic marketplace name from a canonical GitHub remote URL.
    static func derivedMarketName(for remote: CPRemote) throws -> String {
        let base = URL(string: remote.url)?.deletingPathExtension().lastPathComponent ?? ""
        try cpRequire(PluginID.isSafeName(base), "Invalid marketplace repository name.")
        return base
    }

    /// Computes a keyed digest of `config.toml` after applying an optional rehearsed delta.
    func digest(
        _ key: Data,
        addingMarketplace: [String: TOMLValue]? = nil,
        pluginsDelta: [String: TOMLValue]? = nil
    ) -> String {
        var tree = root
        if let addingMarketplace {
            var mktTable = tree["marketplace"]?.tableValue ?? [:]
            var arr = mktTable["sources"]?.arrayValue ?? []
            arr.append(.table(addingMarketplace))
            mktTable["sources"] = .array(arr)
            tree["marketplace"] = .table(mktTable)
        }
        if let pluginsDelta {
            var pTable = tree["plugins"]?.tableValue ?? [:]
            if let e = pluginsDelta["enabled"] {
                pTable["enabled"] = e
            } else {
                pTable.removeValue(forKey: "enabled")
            }
            if let d = pluginsDelta["disabled"] {
                pTable["disabled"] = d
            } else {
                pTable.removeValue(forKey: "disabled")
            }
            if pTable.isEmpty {
                tree.removeValue(forKey: "plugins")
            } else {
                tree["plugins"] = .table(pTable)
            }
        }
        return Hashing.hmacHex(key: key, TOMLCanonical.encode(.table(tree)))
    }
}

/// Strictly inspects `$HOME/.claude/plugins/installed_plugins.json` and `$HOME/.claude/settings.json`
/// via bounded, non-symlink `CPFiles` reads. Fails closed if either file exists and is symlinked or malformed.
struct ClaudeCompatCoverage: Sendable {
    let activeIDs: Set<String>
    let digest: String

    static func read(_ env: PDEnvironment, key: Data? = nil) throws -> Self {
        let claudeDir = env.defaultFolder
        guard let dirStat = try CPFiles.info(claudeDir) else {
            return .init(activeIDs: [], digest: hash("absent|absent", key: key))
        }
        try cpRequire(
            (dirStat.st_mode & S_IFMT) == S_IFDIR && dirStat.st_uid == getuid(),
            "Default Claude folder cannot be verified for plugin coverage.")

        let regURL = try CPFiles.path(claudeDir, "plugins/installed_plugins.json")
        let settingsURL = try CPFiles.path(claudeDir, "settings.json")

        let regData: Data?
        if try CPFiles.info(regURL) != nil {
            regData = try CPFiles.data(regURL)
        } else {
            regData = nil
        }

        let settingsData: Data?
        if try CPFiles.info(settingsURL) != nil {
            settingsData = try CPFiles.data(settingsURL)
        } else {
            settingsData = nil
        }

        let regDigest = regData.map(Hashing.sha256Hex) ?? "absent"
        let settingsDigest = settingsData.map(Hashing.sha256Hex) ?? "absent"
        let proof = hash(regDigest + "|" + settingsDigest, key: key)

        guard let regData, let settingsData else {
            return .init(activeIDs: [], digest: proof)
        }

        let regJSON = try JSONValue.parse(regData)
        guard let regObj = regJSON.objectValue,
              case .int(2)? = regObj["version"],
              let pluginsMap = regObj["plugins"]?.objectValue
        else { throw CPError.refused("Default Claude plugin registry is unreadable.") }

        let settingsJSON = try JSONValue.parse(settingsData)
        guard let settingsObj = settingsJSON.objectValue else {
            throw CPError.refused("Default Claude settings file is unreadable.")
        }
        let enabledPlugins: [String: Bool]
        if let ep = settingsObj["enabledPlugins"] {
            guard let epObj = ep.objectValue else {
                throw CPError.refused("Default Claude enabled plugins list is unreadable.")
            }
            var flags = [String: Bool]()
            for (k, v) in epObj {
                guard let b = v.boolValue else {
                    throw CPError.refused("Default Claude enabled plugins entry is invalid.")
                }
                flags[k] = b
            }
            enabledPlugins = flags
        } else {
            enabledPlugins = [:]
        }

        var active = Set<String>()
        for (pluginID, rawEntries) in pluginsMap {
            guard let entries = rawEntries.arrayValue else {
                throw CPError.refused("Default Claude plugin registry entry is invalid.")
            }
            guard enabledPlugins[pluginID] == true else { continue }
            for entry in entries {
                guard entry.objectValue != nil, let scope = entry["scope"]?.stringValue else {
                    throw CPError.refused("Default Claude plugin scope entry is invalid.")
                }
                guard scope == "user", let installPath = entry["installPath"]?.stringValue, !installPath.isEmpty else {
                    continue
                }
                var st = stat()
                if stat(installPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR {
                    active.insert(pluginID)
                    break
                }
            }
        }
        return .init(activeIDs: active, digest: proof)
    }

    private static func hash(_ text: String, key: Data?) -> String {
        if let key { return Hashing.hmacHex(key: key, text) }
        return Hashing.sha256Hex(text)
    }
}

/// Bounded read of `$GROK_HOME/installed-plugins/registry.json`.
struct GPRegistry: Sendable {
    struct Entry: Sendable, Equatable {
        let repoKey: String
        let pluginName: String
        let marketplaceName: String?
        let sourceURL: String?
        let subdir: String
        let version: String?
        let dir: URL
    }

    let entries: [Entry]
    let repoKeys: Set<String>

    static func read(_ home: URL) throws -> Self {
        let installedRoot = try CPFiles.path(home, "installed-plugins")
        let regFile = try CPFiles.path(installedRoot, "registry.json")
        guard try CPFiles.info(regFile) != nil else {
            return .init(entries: [], repoKeys: [])
        }
        let j = try CPFiles.json(regFile)
        guard let root = j.objectValue,
              case .int(1)? = root["version"],
              let repos = root["repos"]?.objectValue
        else { throw CPError.refused("Grok Build plugin registry is unreadable.") }

        var out = [Entry]()
        var keys = Set<String>()
        let canonRoot = try CPFiles.canonical(installedRoot).path

        for repoKey in repos.keys.sorted() {
            try cpRequire(PluginID.isSafeName(repoKey), "Invalid installed plugin folder name.")
            guard let repoObj = repos[repoKey]?.objectValue else {
                throw CPError.refused("Malformed installed plugin entry.")
            }
            keys.insert(repoKey)
            let dir = try CPFiles.path(installedRoot, repoKey)
            if let declaredPath = repoObj["path"]?.stringValue, !declaredPath.isEmpty {
                let expectedPath = installedRoot.appendingPathComponent(repoKey).standardizedFileURL.path
                let declaredResolved = (try? CPFiles.canonical(URL(fileURLWithPath: declaredPath)).path)
                    ?? URL(fileURLWithPath: declaredPath).standardizedFileURL.path
                let dirResolved = (try? CPFiles.canonical(dir).path) ?? expectedPath
                try cpRequire(
                    declaredResolved == dirResolved && dirResolved.hasPrefix(canonRoot + "/"),
                    "An installed plugin points outside this account.")
            }
            let mktObj = repoObj["marketplace"]?.objectValue
            let mktName = mktObj?["source_display_name"]?.stringValue
            let sourceURL = mktObj?["source_url_or_path"]?.stringValue
            let rawSubdir = mktObj?["plugin_subdir"]?.stringValue ?? "."
            let subdir = rawSubdir.isEmpty ? "." : (CPFiles.safeRelative(rawSubdir) ?? rawSubdir)
            guard let pluginsObj = repoObj["plugins"]?.objectValue, !pluginsObj.isEmpty else {
                throw CPError.refused("Installed plugin registration is missing plugin metadata.")
            }
            for pluginName in pluginsObj.keys.sorted() {
                try cpRequire(PluginID.isSafeName(pluginName), "Invalid installed plugin name.")
                let version = pluginsObj[pluginName]?["version"]?.stringValue
                out.append(Entry(
                    repoKey: repoKey, pluginName: pluginName, marketplaceName: mktName,
                    sourceURL: sourceURL, subdir: subdir, version: version, dir: dir))
            }
        }
        return .init(entries: out, repoKeys: keys)
    }

    func logicalID(for entry: Entry) -> String {
        entry.marketplaceName.map { entry.pluginName + "@" + $0 } ?? entry.pluginName
    }
}

public struct GrokPluginRow: Codable, Hashable, Sendable, Identifiable {
    public let claudeID: String
    public var id: String { claudeID }
    public var grokID: String
    public var pluginName: String
    public var claudeMarketName: String
    public var grokMarketName: String
    public var state: String
    public var detail: String
    public var version: String?
    public var claudeVersion: String?
    public var competitors: [String] = []
    public var actions: [GrokPluginAction] = []
    var remote: CPRemote?
    var configuredURL: String?
    var witness: String?
}

public struct GrokPluginMember: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let names: [String]
    public let slugs: [String]
    public let home: URL
    let identity: DirIdentity
    public var group: String?
    public var groups: [String] = []
    public var groupLabels: [String: String] = [:]
    public var blocked: String?
    public var rows: [GrokPluginRow] = []
    public var extra: [String] = []
    public var receipts: [GrokPluginReceipt] = []
    public var incidents: [GrokPluginReceipt] = []

    static func key(path: String, identity: DirIdentity?) -> String {
        let physical = identity.map { String($0.device) + ":" + String($0.inode) } ?? "unresolved"
        return "gk-" + String(Hashing.sha256Hex(path + "|" + physical).prefix(16))
    }
}

public struct GrokPluginReport: Encodable, Equatable, Sendable {
    public var members: [GrokPluginMember] = []
    public var unavailableIncidents: [GrokPluginReceipt] = []
    public var unavailablePendingMembers: [String] = []
    public let autoInstallAvailable = false
    public let autoUpdateAvailable = false
    public var autoInstallConfigured = false
    public var autoUpdateConfigured = false
    public let reason = GrokPluginPrefs.automationReason
    public init() {}

    /// Resolve Grok Build account folders without reading plugin or config contents.
    static func physicalMembers(_ env: PDEnvironment, registry: Registry) -> [GrokPluginMember] {
        var reg = registry
        for i in reg.entries.indices { reg.entries[i].hidden = false }
        let ids = ProfileScanner.scan(env, registry: &reg, save: false).filter(\.isGrok)
        let groups = Dictionary(grouping: ids) { (try? FileOps.strictRealPath($0.dir)) ?? $0.dir.path }
        return groups.sorted(by: { $0.key < $1.key }).map { path, accounts in
            let ident = try? FileOps.directoryIdentity(path)
            return GrokPluginMember(
                id: GrokPluginMember.key(path: path, identity: ident),
                names: accounts.map(\.displayName),
                slugs: accounts.map(\.slug),
                home: URL(fileURLWithPath: path),
                identity: ident ?? .init(device: 0, inode: 0))
        }
    }

    public static func read(_ env: PDEnvironment) -> Self {
        let original = Registry.load(env)
        let members = physicalMembers(env, registry: original)
        let hidden = Set(original.entries.filter { $0.hidden && $0.tool == .grok }.map(\.slug)).union(
            AppSettings.load(env).hiddenAccounts)
        let cw = PluginWorld.read(env)
        let prefs = try? GrokPluginPrefs.load(env)
        let history = try? GPStore(env: env).events()
        var report = Self()
        report.autoInstallConfigured = prefs?.autoInstall ?? false
        report.autoUpdateConfigured = prefs?.autoUpdate ?? false
        let paths = Set(members.map { $0.home.path })

        let claudeCoverageResult: Result<ClaudeCompatCoverage, Error> = Result {
            try ClaudeCompatCoverage.read(env)
        }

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
                for k in ["installed-plugins", "marketplace-cache", "plugins"] { _ = try CPFiles.path(home, k) }
                try cpRequire(
                    !paths.contains { $0 != path && ($0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")) },
                    "This account overlaps another registered account.")
                let conf = try GPConfig(home)
                try cpRequire(
                    !conf.hasExternalPaths(home: home, userHome: env.home),
                    "This account loads plugins from folders outside its Grok Build home. Inspect it in Grok Build.")
                let claudeCoverage = try claudeCoverageResult.get()
                let reg = try GPRegistry.read(home)
                guard let group, group.settings.state.isKnown else {
                    throw CPError.refused("Choose a readable Claude settings group.")
                }

                // Count bare plugin names installed across all marketplaces to detect ambiguous `grok plugin update <name>`.
                let installedByLogical = Dictionary(grouping: reg.entries, by: { reg.logicalID(for: $0) })
                let bareCounts = Dictionary(grouping: reg.entries, by: \.pluginName).mapValues(\.count)

                for plugin in group.settings.listed {
                    let display =
                        plugin.isSafe
                        ? plugin.description
                        : "Unrecognized plugin " + String(Hashing.sha256Hex(plugin.description).prefix(10))
                    var row = GrokPluginRow(
                        claudeID: display, grokID: display, pluginName: plugin.name,
                        claudeMarketName: plugin.marketplace, grokMarketName: plugin.marketplace,
                        state: "blocked", detail: "")
                    do {
                        try cpRequire(plugin.isSafe, "Unsupported plugin identifier.")
                        let declaration = group.settings.declared[plugin.marketplace]
                        if declaration != nil && declaration?.source == nil {
                            throw CPError.refused("Claude's marketplace declaration cannot be resolved.")
                        }
                        guard let src = declaration?.source
                            ?? group.members.compactMap({ $0.store.marketplaces[plugin.marketplace]?.source }).first
                        else { throw CPError.refused("Claude marketplace entries disagree or are missing.") }
                        let remote = try CPRemote(src)

                        var found = [(member: String, market: String, identity: DirIdentity, entry: CPSource)]()
                        for member in group.members {
                            try cpRequire(
                                member.store.marketplacesState.isKnown, "A Claude marketplace registry is unreadable.")
                            guard let known = member.store.marketplaces[plugin.marketplace] else { continue }
                            guard let ks = known.source, try CPRemote(ks) == remote, let clonePath = known.clonePath else {
                                throw CPError.refused("Claude marketplace witnesses disagree.")
                            }
                            let w = URL(fileURLWithPath: clonePath)
                            let cat = try CPMarket(w)
                            found.append((member.id, cat.name, try FileOps.directoryIdentity(w.path), try cat.source(plugin.name)))
                        }
                        guard let first = found.min(by: { $0.member < $1.member }),
                              found.allSatisfy({ $0.market == first.market && $0.entry == first.entry })
                        else { throw CPError.refused("No unambiguous Claude marketplace witness.") }

                        let matches = conf.matchingMarkets(remote: remote)
                        try cpRequire(matches.count < 2, "Two configured marketplaces use that repository.")
                        let derived = try GPConfig.derivedMarketName(for: remote)
                        let grokMarket = matches.first?.name ?? derived
                        try cpRequire(PluginID.isSafeName(grokMarket), "Marketplace name is not supported for sync.")
                        let configuredURL = matches.first?.git ?? remote.url
                        if matches.isEmpty {
                            try cpRequire(
                                !conf.markets.contains { $0.name.lowercased() == grokMarket.lowercased() },
                                "Marketplace name already belongs to a different repository.")
                        }

                        row.remote = remote
                        row.configuredURL = configuredURL
                        row.grokMarketName = grokMarket
                        row.grokID = plugin.name + "@" + grokMarket
                        let witnesses = try found.map { item in
                            item.member + ":" + String(item.identity.device) + ":" + String(item.identity.inode) + ":"
                                + Hashing.sha256Hex(try GPStore.encode(item.entry))
                        }.sorted().joined(separator: "|")
                        row.witness = Hashing.sha256Hex(first.member + "|" + witnesses + "|" + group.settingsPath)

                        let versions = Set(
                            group.members.compactMap { $0.store.user[plugin]?.version }.map(PluginVersions.stripHashSuffix))
                        if versions.count == 1, let ver = versions.first, CPFiles.safeText(ver, max: 96) {
                            row.claudeVersion = ver
                        }

                        let exactMatches = installedByLogical[row.grokID] ?? []
                        try cpRequire(exactMatches.count <= 1, "Multiple local copies match this plugin. Inspect in Grok Build.")
                        let installedEntry = exactMatches.first

                        var competitors = reg.entries.filter {
                            reg.logicalID(for: $0) != row.grokID && $0.pluginName == plugin.name
                        }.map { reg.logicalID(for: $0) }
                        let claudeLoaded = claudeCoverage.activeIDs.contains(plugin.description)
                        if claudeLoaded { competitors.append("claude:" + plugin.description) }
                        row.competitors = Array(Set(competitors)).sorted()

                        if prefs?.skips[id + "|" + group.id]?.contains(plugin.description) == true {
                            row.state = "skipped"
                            row.detail = "Skipped for this account."
                        } else if let entry = installedEntry {
                            let isDisabled = conf.isDisabled(pluginName: plugin.name, id: row.grokID)
                            let isOn = conf.isEnabled(pluginName: plugin.name, id: row.grokID)
                            let dirExists = (try? CPFiles.info(entry.dir)) != nil
                            let artifact = dirExists ? (try? GPArtifact(entry.dir, expected: plugin.name)) : nil
                            row.version = entry.version ?? artifact?.version

                            if isDisabled || !isOn {
                                row.state = "off"
                                row.detail = "Turned off in Grok Build."
                            } else if !dirExists {
                                row.state = "inconsistent"
                                row.detail = "Registered, but the installed files are missing."
                            } else if let artifact {
                                row.state = "installed"
                                row.detail = "Installed in Grok Build."
                                if let cv = row.claudeVersion,
                                   PluginVersions.order(cv, entry.version ?? artifact.version) == .orderedDescending
                                {
                                    row.detail += " Claude lists " + cv + "; check the Grok Build marketplace for an update."
                                }
                                if !matches.isEmpty {
                                    var acts: [GrokPluginAction] = [.updateMarketplace]
                                    if (bareCounts[plugin.name] ?? 0) == 1 {
                                        acts.append(.updatePlugin)
                                    }
                                    row.actions = acts
                                }
                            } else {
                                row.state = "inconsistent"
                                row.detail = "The registered package cannot be verified."
                            }
                        } else if claudeLoaded {
                            row.state = "covered"
                            row.detail = "Already loaded from Claude."
                            row.actions = matches.isEmpty ? [.addMarketplace] : [.installAnyway]
                        } else if !row.competitors.isEmpty {
                            row.state = "covered"
                            row.detail = row.competitors.map { other in
                                let otherName = PluginID(other)?.name ?? other
                                let on = conf.isEnabled(pluginName: otherName, id: other)
                                return other + (on ? " is registered on." : " is registered off.")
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
                        row.detail = GPPublic.error(error)
                    }
                    m.rows.append(row)
                }

                let listedGrokIDs = Set(m.rows.map(\.grokID))
                m.extra = reg.entries.map { reg.logicalID(for: $0) }
                    .filter { !listedGrokIDs.contains($0) }
                    .sorted()

                if prefs == nil {
                    m.blocked = "Grok Build plugin preferences are unreadable."
                } else if m.slugs.allSatisfy(hidden.contains) {
                    m.blocked = "Only hidden accounts use this folder."
                } else if prefs?.disabledMembers.contains(id) == true {
                    m.blocked = "Sync is off for this account."
                }
            } catch {
                m.blocked = GPPublic.error(error)
            }

            if let history {
                let es = history.filter { $0.member == id }
                m.receipts = Array(es.compactMap(\.receipt).suffix(25).reversed())
                m.incidents = GPStore.activeIncidents(es, member: id)
                if !m.incidents.isEmpty { m.blocked = "Inspect and acknowledge the outstanding Grok Build plugin incident." }
                if es.contains(where: { e in
                    e.kind == .intent && !es.contains(where: { $0.kind == .result && $0.plan == e.plan })
                }) {
                    m.blocked = "An interrupted operation needs read-only recovery."
                }
            } else {
                m.blocked = "Grok Build plugin history is damaged. Changes are unavailable."
            }
            if m.blocked != nil { for i in m.rows.indices { m.rows[i].actions = [] } }
            report.members.append(m)
        }

        if let history {
            let absent = Set(history.map(\.member)).subtracting(members.map(\.id))
            for id in absent.sorted() {
                let events = history.filter { $0.member == id }
                report.unavailableIncidents += GPStore.activeIncidents(events, member: id)
                let ended = Set(events.filter { $0.kind == .result }.map(\.plan))
                if events.contains(where: { $0.kind == .intent && !ended.contains($0.plan) }) {
                    report.unavailablePendingMembers.append(id)
                }
            }
        }
        return report
    }
}

enum GPPublic {
    static func error(_ error: Error) -> String {
        if let e = error as? CPError { return e.localizedDescription }
        return "Could not verify the required files. Inspect this item in Grok Build."
    }
}

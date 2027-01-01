import Darwin
import Foundation

struct GPInstalled: Codable, Equatable, Sendable {
    var sourceURL: String
    var subdir: String
    var version: String
    var enabled: Bool
    var digest: String
}

/// Normalized snapshot of one Grok Build marketplace and its installed plugins.
/// Keyed by logical `pluginName@grokMarket` (never raw `<8-hex>` `repo_key`) so offline rehearsal
/// and live apply compare identically despite different `$GROK_HOME` paths.
struct GPImage: Codable, Equatable, Sendable {
    var head: String?
    var checkout: String?
    var cacheID: String?
    var sources: [String: CPSource] = [:]
    var installed: [String: GPInstalled] = [:]
    /// Logical digest of sibling installed plugins (outside `market`), verifying live apply never mutates them.
    var otherInstalled: [String: String] = [:]

    static func readLockfileSafe(_ url: URL) throws {
        guard let st = try CPFiles.info(url) else { return }
        try cpRequire(
            (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == getuid() && st.st_nlink == 1 && st.st_size <= 256,
            "An unexpected lock file needs inspection in Grok Build.")
    }

    static func readGitOriginURL(_ checkoutDir: URL) throws -> String {
        let cfg = try CPFiles.path(checkoutDir, ".git/config")
        let text = String(decoding: try CPFiles.data(cfg, limit: 8192), as: UTF8.self)
        var inOrigin = false
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inOrigin = (line == "[remote \"origin\"]")
                continue
            }
            if inOrigin {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2 && parts[0].lowercased() == "url" { return parts[1] }
            }
        }
        throw CPError.refused("The marketplace checkout has no Git origin URL.")
    }

    /// Reads the live `.git/HEAD` branch name (if symbolic `refs/heads/<branch>`), else nil.
    static func readHeadBranch(_ checkoutDir: URL) -> String? {
        guard let headURL = try? CPFiles.path(checkoutDir, ".git/HEAD"),
              let data = try? CPFiles.data(headURL, limit: 1024)
        else { return nil }
        let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("ref: refs/heads/") else { return nil }
        let branch = String(line.dropFirst("ref: refs/heads/".count))
        return CPFiles.safeRelative(branch) == branch ? branch : nil
    }

    /// Validates `marketplace-cache/` and maps each configured `git` URL to its 16-hex `cacheID` directory.
    static func scanMarketplaceCache(_ home: URL, config: GPConfig) throws -> [String: String] {
        let cacheDir = try CPFiles.path(home, "marketplace-cache")
        guard try CPFiles.info(cacheDir) != nil else { return [:] }
        let configuredURLs = Set(config.markets.compactMap(\.git))
        let children = try CPFiles.children(cacheDir)

        var urlToCacheID = [String: String]()
        var knownDirs = Set<String>()
        var lockNames = [String]()

        for name in children {
            if name.hasSuffix(".lock") {
                lockNames.append(name)
                continue
            }
            try cpRequire(GrokPluginCLI.isValidCacheID(name), "Unexpected entry in Grok Build marketplace cache.")
            let dir = try CPFiles.path(cacheDir, name)
            guard let st = try CPFiles.info(dir), (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
                throw CPError.refused("Malformed Grok Build marketplace cache directory.")
            }
            try cpRequire(
                try CPFiles.info(CPFiles.path(dir, ".git/index.lock")) == nil,
                "An unfinished Git operation remains in the Grok Build marketplace cache.")
            let originURL = try readGitOriginURL(dir)
            try cpRequire(
                configuredURLs.contains(originURL),
                "An unregistered marketplace checkout needs inspection in Grok Build.")
            try cpRequire(
                urlToCacheID[originURL] == nil,
                "Duplicate marketplace cache directories need inspection in Grok Build.")
            urlToCacheID[originURL] = name
            knownDirs.insert(name)
        }

        for lockName in lockNames {
            let cid = String(lockName.dropLast(".lock".count))
            try cpRequire(
                GrokPluginCLI.isValidCacheID(cid) && knownDirs.contains(cid),
                "An unexpected marketplace lock file needs inspection in Grok Build.")
            try readLockfileSafe(try CPFiles.path(cacheDir, lockName))
        }
        return urlToCacheID
    }

    static func read(
        _ home: URL, market: String, wanted: String, configuredURL: String, expectedCacheID: String? = nil
    ) throws -> Self {
        let config = try GPConfig(home)
        let cacheMap = try scanMarketplaceCache(home, config: config)
        let reg = try GPRegistry.read(home)

        // Strict validation of `installed-plugins/`: only `registry.json`, optional bounded `registry.lock`,
        // and `<repo_key>` directories matching `registry.json` 1-to-1.
        let installedRoot = try CPFiles.path(home, "installed-plugins")
        if try CPFiles.info(installedRoot) != nil {
            var diskDirs = Set<String>()
            for name in try CPFiles.children(installedRoot) {
                let item = try CPFiles.path(installedRoot, name)
                if name == "registry.json" {
                    guard let st = try CPFiles.info(item), (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
                        throw CPError.refused("Invalid Grok Build plugin registry file.")
                    }
                } else if name == "registry.lock" {
                    try readLockfileSafe(item)
                } else {
                    guard let st = try CPFiles.info(item), (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(),
                          reg.repoKeys.contains(name)
                    else { throw CPError.refused("Unregistered files in installed plugins need inspection in Grok Build.") }
                    diskDirs.insert(name)
                }
            }
            try cpRequire(diskDirs == reg.repoKeys, "Registered plugin directories are missing or inconsistent.")
        }

        var out = Self()
        let configuredMarket = config.market(named: market)
        let foundCacheID = configuredMarket?.git.flatMap { cacheMap[$0] } ?? cacheMap[configuredURL]

        if let cid = foundCacheID {
            try cpRequire(configuredMarket != nil, "Marketplace cache exists without a matching config entry.")
            if let expectedCacheID {
                try cpRequire(cid == expectedCacheID, "Marketplace cache identifier changed unexpectedly.")
            }
            let root = try CPFiles.path(home, "marketplace-cache/" + cid)
            let cat = try CPMarket(root)
            out.head = try CPFiles.head(root)
            out.checkout = try CPFiles.tree(root, ignoreGit: true)
            out.cacheID = cid

            let marketEntries = reg.entries.filter { $0.marketplaceName == market }
            for n in Set(marketEntries.map(\.pluginName) + [wanted]).sorted() {
                out.sources[n] = try cat.source(n)
            }
        } else {
            let marketEntries = reg.entries.filter { $0.marketplaceName == market }
            try cpRequire(
                configuredMarket == nil && marketEntries.isEmpty,
                "The marketplace checkout is missing.")
        }

        for entry in reg.entries {
            let logical = reg.logicalID(for: entry)
            let enabled = config.isEnabled(pluginName: entry.pluginName, id: logical)
            let digest = try CPFiles.tree(entry.dir)
            let version = entry.version ?? (try? GPArtifact(entry.dir, expected: entry.pluginName).version) ?? "local"
            if entry.marketplaceName == market {
                try cpRequire(out.installed[logical] == nil, "Duplicate plugin registration for \(logical).")
                out.installed[logical] = GPInstalled(
                    sourceURL: entry.sourceURL ?? configuredURL,
                    subdir: entry.subdir,
                    version: version,
                    enabled: enabled,
                    digest: digest)
            } else {
                let fp = "\(enabled ? 1 : 0)|\(version)|\(digest)"
                try cpRequire(out.otherInstalled[logical] == nil, "Duplicate sibling plugin registration.")
                out.otherInstalled[logical] = fp
            }
        }
        return out
    }

    func checkListing(
        _ l: (markets: [JSONValue], installed: [JSONValue]),
        home: URL, market: String, configuredURL: String, remote: CPRemote
    ) throws {
        let rows = l.markets.filter { $0["name"]?.stringValue?.lowercased() == market.lowercased() }
        if head == nil {
            try cpRequire(rows.isEmpty, "The marketplace name is already in use.")
            return
        }
        guard rows.count == 1, let r = rows.first,
              r["name"]?.stringValue == market,
              r["kind"]?.stringValue == "git",
              let u = r["gitUrl"]?.stringValue ?? r["source"]?["url"]?.stringValue,
              u == configuredURL,
              try CPRemote(u).url == remote.url
        else { throw CPError.refused("Grok Build resolves a different marketplace.") }

        if let ref = remote.ref {
            let listedRef = r["gitRef"]?.stringValue
            let listedBranch = r["source"]?["branch"]?.stringValue
            let branchMatches = listedBranch == ref || listedBranch == "refs/heads/" + ref
            try cpRequire(listedRef == ref || branchMatches, "Grok Build resolves a different Git ref.")
        }

        let canonInstalledRoot = try CPFiles.canonical(home).appendingPathComponent("installed-plugins").path
        let reported = l.installed.filter { $0["marketplace"]?.stringValue == market }
        var reportedIDs = Set<String>()
        for item in reported {
            guard item["status"]?.stringValue == "installed",
                  let n = item["name"]?.stringValue,
                  let p = item["path"]?.stringValue
            else { throw CPError.refused("Grok Build returned an unreadable installed plugin entry.") }
            let id = n + "@" + market
            try cpRequire(reportedIDs.insert(id).inserted, "Duplicate installed plugin reported by Grok Build.")
            guard let expected = installed[id] else {
                throw CPError.refused("Installed registrations disagree with Grok Build.")
            }
            let resolvedPath = (try? CPFiles.canonical(URL(fileURLWithPath: p)).path)
                ?? URL(fileURLWithPath: p).standardizedFileURL.path
            try cpRequire(
                resolvedPath.hasPrefix(canonInstalledRoot + "/"),
                "Installed plugin path lies outside this account.")
            if let v = item["version"]?.stringValue, !v.isEmpty {
                try cpRequire(v == expected.version, "Installed plugin version disagrees with Grok Build.")
            }
        }
        try cpRequire(reportedIDs == Set(installed.keys), "Installed registrations disagree with Grok Build.")
    }
}

struct GPEvidence: Codable, Equatable, Sendable {
    var config: String
    var image: GPImage
}

public struct GrokPluginPlan: Codable, Sendable, Identifiable {
    public let v: Int
    public let id: String
    public let created: Date
    public let member: String
    let memberIdentity: DirIdentity
    let group: String
    let witness: String
    public let desired: String
    public let plugin: String
    public let claudeMarketName: String
    public let grokMarketName: String
    public let action: GrokPluginAction
    let remote: CPRemote
    let configuredURL: String
    let cacheID: String
    let competitors: [String]
    let competitorProof: String
    let before: GPEvidence, after: GPEvidence
    let mirrors: [String: String]
    let listed: [String: Bool]
    let prerequisites: [String]
    let originalConfig: String
    /// Expected `[plugins]` enabled/disabled snapshot after this step, used for chained batches.
    let afterPluginsEnabled: [String]
    let afterPluginsDisabled: [String]
    let anchors: [String: DirIdentity]
    let binaryDigest: String
    let helperDigest: String
    let scopeDigest: String
    /// Optional disclosure note carried into review rendering (e.g., update cap or untouched Grok-only plugins).
    let notes: [String]

    public var source: String { remote.url }
    public var market: String { grokMarketName }

    public static func isID(_ s: String) -> Bool {
        s.hasPrefix("gp-") && UUID(uuidString: String(s.dropFirst(3)))?.uuidString.lowercased() == String(s.dropFirst(3))
    }

    var op: GrokPluginCLI.Operation {
        .init(
            action: action,
            grokMarket: grokMarketName,
            plugin: plugin,
            remote: remote,
            configuredURL: configuredURL,
            cacheID: cacheID)
    }

    public var title: String {
        switch action {
        case .addMarketplace: "Add marketplace " + grokMarketName
        case .install, .installAnyway: "Install " + plugin
        case .updateMarketplace: "Update marketplace " + grokMarketName
        case .updatePlugin: "Update " + plugin
        }
    }
}

struct GPCapture {
    let cli: GrokPluginCLI
    let dir: URL
    private(set) var refs = [String: (String, String?)]()

    var mirrors: [String: URL] {
        Dictionary(uniqueKeysWithValues: refs.keys.map { ($0, dir.appendingPathComponent(Hashing.sha256Hex($0) + ".git")) })
    }

    init(_ cli: GrokPluginCLI, _ name: String) throws {
        self.cli = cli
        dir = cli.area.appendingPathComponent(name)
        try FileOps.ensureDirectory(dir)
    }

    mutating func add(_ remote: CPRemote, commit: String? = nil, preferredBranch: String? = nil) throws {
        if let old = refs[remote.url] {
            try cpRequire(
                (commit == nil || old.0 == commit) && old.1 == remote.ref,
                "This marketplace requires conflicting Git references.")
            return
        }
        let mirror = dir.appendingPathComponent(Hashing.sha256Hex(remote.url) + ".git")
        _ = try cli.git(["init", "--bare", "-q", mirror.path])
        let args = ["--git-dir", mirror.path]
        _ = try cli.git(
            args + ["fetch", "--no-tags", "--no-recurse-submodules", remote.url, commit ?? remote.ref ?? "HEAD"],
            network: true)
        let sha = try cli.git(args + ["rev-parse", "--verify", "FETCH_HEAD^{commit}"])
        try cpRequire(CPFiles.pin(sha) && (commit == nil || sha == commit), "The captured commit differs from the review.")
        let tree = try cli.git(args + ["ls-tree", "-r", "--full-tree", sha])
        let rows = tree.split(separator: "\n")
        try cpRequire(
            rows.count <= 20_000
                && rows.allSatisfy { line in
                    !line.hasPrefix("160000 ") && !line.hasSuffix("\t.gitmodules") && !line.hasSuffix("/.gitmodules")
                }, "This repository is too large or uses submodules.")
        _ = try CPFiles.tree(mirror)
        let branch: String
        if let ref = remote.ref, !CPFiles.pin(ref) {
            try cpRequire(!ref.hasPrefix("refs/"), "Fully qualified Git refs are unsupported.")
            branch = ref
        } else if let preferredBranch, CPFiles.safeRelative(preferredBranch) == preferredBranch {
            branch = preferredBranch
        } else {
            branch = "main"
        }
        _ = try cli.git(args + ["update-ref", "refs/heads/" + branch, sha])
        _ = try cli.git(args + ["symbolic-ref", "HEAD", "refs/heads/" + branch])
        refs[remote.url] = (sha, remote.ref)
    }

    func seals() throws -> [String: String] {
        try mirrors.mapValues { try CPFiles.tree($0) }
    }
}

struct GPSelection {
    let env: PDEnvironment
    let member: GrokPluginMember
    let row: GrokPluginRow
    let remote: CPRemote
    let configuredURL: String
    let id: PluginID
    let list: [String: Bool]
    let scope: String

    func competingEvidence(_ key: Data) throws -> String {
        let config = try GPConfig(member.home)
        let reg = try GPRegistry.read(member.home)
        let claudeCompat = try ClaudeCompatCoverage.read(env, key: key)
        var sealed = ["claude-compat|" + claudeCompat.digest]
        for raw in row.competitors {
            if raw.hasPrefix("claude:") {
                let cid = String(raw.dropFirst("claude:".count))
                sealed.append(raw + "|" + (claudeCompat.activeIDs.contains(cid) ? "active" : "inactive"))
                continue
            }
            guard let pid = PluginID(raw), pid.isSafe else {
                throw CPError.refused("A competing plugin is ambiguous.")
            }
            let matching = reg.entries.filter { reg.logicalID(for: $0) == raw }
            let bytes: String
            if let entry = matching.first {
                bytes = try CPFiles.tree(entry.dir)
            } else {
                bytes = "missing"
            }
            let on = config.isEnabled(pluginName: pid.name, id: raw)
            sealed.append(raw + "|" + (on ? "on" : "off") + "|" + bytes)
        }
        return Hashing.hmacHex(key: key, sealed.sorted().joined(separator: "\n"))
    }

    init(_ env: PDEnvironment, member mid: String, desired: String, action: GrokPluginAction) throws {
        self.env = env
        let report = GrokPluginReport.read(env)
        guard let member = report.members.first(where: { $0.id == mid }),
              member.blocked == nil,
              let group = member.group,
              let row = member.rows.first(where: { $0.claudeID == desired }),
              row.actions.contains(action),
              let remote = row.remote,
              let configuredURL = row.configuredURL,
              let id = PluginID(row.grokID),
              row.witness != nil
        else { throw CPError.refused("This action is unavailable or changed. Review this account again.") }

        self.member = member
        self.row = row
        self.remote = remote
        self.configuredURL = configuredURL
        self.id = id

        var ls = [String: Bool]()
        for r in member.rows { ls[r.grokID] = r.state != "skipped" && r.state != "blocked" }
        let reg = try GPRegistry.read(member.home)
        if action == .updateMarketplace {
            for entry in reg.entries where entry.marketplaceName == id.marketplace {
                let lid = reg.logicalID(for: entry)
                try cpRequire(ls[lid] != false, "A skipped or uncertain sibling prevents this marketplace update.")
            }
        }
        if action == .updatePlugin {
            let bareCount = reg.entries.filter { $0.pluginName == id.name }.count
            try cpRequire(
                bareCount == 1,
                "Multiple installed plugins share the name \(id.name). Update it directly in Grok Build.")
        }
        list = ls
        scope = Hashing.sha256Hex(
            ([group, member.slugs.sorted().joined(separator: ";")]
                + member.rows.map {
                    "\($0.claudeID)|\($0.grokID)|\($0.witness ?? "")|\($0.remote?.url ?? "")|\($0.remote?.ref ?? "")|\($0.configuredURL ?? "")|\($0.state == "skipped")"
                }).joined(separator: "\n"))
    }
}

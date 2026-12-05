import Foundation

struct CPInstalled: Codable, Equatable, Sendable {
    var on: Bool
    var version: String
    var digest: String
}
struct CPImage: Codable, Equatable, Sendable {
    var head: String?
    var checkout: String?
    var sources: [String: CPSource] = [:]
    var files: [String: CPInstalled] = [:]
    static func read(_ home: URL, _ market: String, _ wanted: String) throws -> Self {
        let config = try CPConfig(home)
        let root = try CPFiles.path(home, ".tmp/marketplaces/" + market)
        let entries = config.plugins.filter { PluginID($0.key)?.marketplace == market }
        var out = Self()
        if try CPFiles.info(root) != nil {
            let cat = try CPMarket(root)
            try cpRequire(cat.name == market, "The checkout names a different marketplace.")
            out.head = try CPFiles.head(root)
            out.checkout = try CPFiles.tree(root, ignoreGit: true)
            for n in Set(entries.keys.compactMap { PluginID($0)?.name } + [wanted]) { out.sources[n] = try cat.source(n) }
        } else {
            try cpRequire(entries.isEmpty && config.markets[market] == nil, "The marketplace checkout is missing.")
        }
        for (id, on) in entries {
            guard let pid = PluginID(id), let dir = try CodexPluginReport.installedDir(home, id: pid) else {
                throw CPError.refused("A registered plugin's files cannot be verified.")
            }
            var digest: String
            let admin = try CPFiles.path(dir, ".git")
            if try CPFiles.info(admin) != nil, let src = out.sources[pid.name], src.repo == nil, src.path == ".",
                let head = out.head
            {
                // A native root install literally copies .git. Compare *every* administrative byte to its
                // source at readback. Reflog timestamps and index stat fields differ across independent clones.
                // A mismatch is represented by the raw digest and can never equal a verified root install.
                let actual = try CPFiles.tree(admin)
                let checkout = try CPFiles.tree(CPFiles.path(root, ".git"))
                if actual == checkout {
                    digest = Hashing.sha256Hex("root-copy:" + head + ":" + (try CPFiles.tree(dir, ignoreGit: true)))
                } else {
                    digest = Hashing.sha256Hex("unmatched-git:" + actual + ":" + (try CPFiles.tree(dir, ignoreGit: true)))
                }
            } else {
                digest = try CPFiles.tree(dir)
            }
            out.files[id] = .init(on: on, version: dir.lastPathComponent, digest: digest)
        }
        let cache = try CPFiles.path(home, "plugins/cache/" + market)
        for n in try CPFiles.children(cache) where !n.hasPrefix(".") {
            try cpRequire(entries[n + "@" + market] != nil, "Unregistered package files need inspection in Codex.")
        }
        return out
    }

    func checkListing(
        _ l: (markets: [JSONValue], plugins: [JSONValue], installed: [JSONValue]), home: URL, market: String,
        remote: CPRemote
    ) throws {
        let rows = l.markets.filter { $0["name"]?.stringValue?.lowercased() == market.lowercased() }
        if head == nil {
            try cpRequire(rows.isEmpty, "The marketplace name is already in use.")
            return
        }
        let root = try CPFiles.path(home, ".tmp/marketplaces/" + market)
        guard rows.count == 1, let r = rows.first, r["name"]?.stringValue == market, r["root"]?.stringValue == root.path,
            r["marketplaceSource"]?["sourceType"]?.stringValue == "git",
            let url = r["marketplaceSource"]?["source"]?.stringValue,
            try CPRemote(url).url == remote.url
        else { throw CPError.refused("Codex resolves a different marketplace.") }
        let reported = Set(
            l.installed.filter { $0["marketplaceName"]?.stringValue == market }.compactMap { $0["pluginId"]?.stringValue })
        try cpRequire(reported == Set(files.keys), "Installed registrations disagree with Codex.")
        for (n, source) in sources {
            let id = n + "@" + market
            let matches = l.plugins.filter { $0["pluginId"]?.stringValue == id }
            guard matches.count == 1, let row = matches.first, row["name"]?.stringValue == n,
                row["marketplaceName"]?.stringValue == market,
                row["installPolicy"]?.stringValue == "AVAILABLE", let obj = row["source"]?.objectValue
            else { throw CPError.refused("This plugin lacks a unique, installable listing.") }
            if let expected = files[id] {
                try cpRequire(
                    row["installed"]?.boolValue == true && row["enabled"]?.boolValue == expected.on,
                    "Plugin enablement changed.")
            }
            if source.repo == nil {
                let path = source.path == "." ? root : root.appendingPathComponent(source.path)
                try cpRequire(
                    Set(obj.keys) == ["source", "path"] && obj["source"]?.stringValue == "local"
                        && obj["path"]?.stringValue.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
                            == path.standardizedFileURL.path,
                    "The selected package path changed.")
            } else {
                var v = obj
                // The CLI uses 'git_subdir' / 'gitSubdir' in its typed wire enum.
                if ["git_subdir", "gitSubdir"].contains(v["source"]?.stringValue ?? "") {
                    v["source"] = .string("git-subdir")
                }
                try cpRequire(try CPSource(.object(v)) == source, "The selected external pin or path changed.")
            }
        }
    }
}

struct CPEvidence: Codable, Equatable, Sendable {
    var config: String
    var image: CPImage
}
public struct CodexPluginPlan: Codable, Sendable, Identifiable {
    public let v: Int
    public let id: String
    public let created: Date
    public let member: String
    let memberIdentity: DirIdentity
    let group: String
    let witness: String
    public let desired: String
    public let plugin: String
    public let market: String
    public let action: CodexPluginAction
    let remote: CPRemote
    let competitors: [String]
    let competitorProof: String
    let before: CPEvidence, after: CPEvidence
    let mirrors: [String: String]  // canonical source -> digest; path derived from the source, never supplied by a plan
    let listed: [String: Bool]
    let prerequisites: [String]
    let originalConfig: String
    let anchors: [String: DirIdentity]
    let helperDigest: String
    let scopeDigest: String
    public var source: String { remote.url }
    public static func isID(_ s: String) -> Bool {
        s.hasPrefix("cp-") && UUID(uuidString: String(s.dropFirst(3)))?.uuidString.lowercased() == String(s.dropFirst(3))
    }
    var op: CodexPluginCLI.Operation { .init(action: action, market: market, plugin: plugin, remote: remote) }
    public var title: String {
        switch action {
        case .addMarketplace: "Add marketplace " + market
        case .install, .installAnyway: "Install " + plugin
        case .updateMarketplace: "Update " + market
        }
    }
}
struct CPCapture {
    let cli: CodexPluginCLI
    let dir: URL
    private(set) var refs = [String: (String, String?)]()
    var mirrors: [String: URL] {
        Dictionary(uniqueKeysWithValues: refs.keys.map { ($0, dir.appendingPathComponent(Hashing.sha256Hex($0) + ".git")) })
    }
    init(_ cli: CodexPluginCLI, _ name: String) throws {
        self.cli = cli
        dir = cli.area.appendingPathComponent(name)
        try FileOps.ensureDirectory(dir)
    }
    mutating func add(_ remote: CPRemote, commit: String? = nil) throws {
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
                }, "This source is too large or uses submodules.")
        _ = try CPFiles.tree(mirror)
        var branch = "captured"
        if let ref = remote.ref, !CPFiles.pin(ref) {
            try cpRequire(!ref.hasPrefix("refs/"), "This qualified launcher does not support a fully qualified ref.")
            branch = ref
        }
        _ = try cli.git(args + ["update-ref", "refs/heads/" + branch, sha])
        _ = try cli.git(args + ["symbolic-ref", "HEAD", "refs/heads/" + branch])
        refs[remote.url] = (sha, remote.ref)
    }
    func seals() throws -> [String: String] { try mirrors.mapValues { try CPFiles.tree($0) } }
}

struct CPSelection {
    let member: CodexPluginMember, row: CodexPluginRow, remote: CPRemote, id: PluginID
    let list: [String: Bool], scope: String
    func competingEvidence(_ key: Data) throws -> String {
        let config = try CPConfig(member.home)
        var sealed = [String]()
        for raw in row.competitors {
            guard let id = PluginID(raw), id.isSafe else { throw CPError.refused("A competing plugin is ambiguous.") }
            let parent = try CPFiles.path(member.home, "plugins/cache/" + id.marketplace + "/" + id.name)
            let bytes = try CPFiles.info(parent) == nil ? "missing" : CPFiles.tree(parent)
            sealed.append(raw + "|" + (config.plugins[raw].map { $0 ? "on" : "off" } ?? "unregistered") + "|" + bytes)
        }
        return Hashing.hmacHex(key: key, sealed.sorted().joined(separator: "\n"))
    }
    init(_ env: PDEnvironment, member mid: String, desired: String, action: CodexPluginAction) throws {
        let report = CodexPluginReport.read(env)
        guard let member = report.members.first(where: { $0.id == mid }), member.blocked == nil, let group = member.group,
            let row = member.rows.first(where: { $0.claudeID == desired }), row.actions.contains(action),
            let remote = row.remote, let id = PluginID(row.codexID), row.witness != nil
        else { throw CPError.refused("This action is unavailable or changed. Review this account again.") }
        self.member = member
        self.row = row
        self.remote = remote
        self.id = id
        var ls = [String: Bool]()
        for r in member.rows { ls[r.codexID] = r.state != "skipped" && r.state != "blocked" }
        let reg = try CPConfig(member.home)
        if action == .updateMarketplace {
            for name in reg.plugins.keys where PluginID(name)?.marketplace == id.marketplace {
                try cpRequire(ls[name] != false, "A skipped or uncertain sibling prevents this marketplace update.")
            }
        }
        list = ls
        scope = Hashing.sha256Hex(
            ([group, member.slugs.sorted().joined(separator: ";")]
                + member.rows.map {
                    "\($0.claudeID)|\($0.codexID)|\($0.witness ?? "")|\($0.remote?.url ?? "")|\($0.remote?.ref ?? "")|\($0.state == "skipped")"
                }).joined(separator: "\n"))
    }
}

extension CodexPluginCLI {
    static func response(_ r: ProcessResult, op: Operation, home: URL, target: CPImage? = nil) -> String {
        guard let j = try? JSONValue.parse(r.stdout), j.objectValue != nil else { return "unknown" }
        if let name = j["marketplaceName"]?.stringValue, name != op.market { return "wrong" }
        if op.action == .install || op.action == .installAnyway {
            if let id = j["pluginId"]?.stringValue, id != op.plugin + "@" + op.market { return "wrong" }
            if let name = j["name"]?.stringValue, name != op.plugin { return "wrong" }
        }
        switch op.action {
        case .addMarketplace:
            guard let name = j["marketplaceName"]?.stringValue, let path = j["installedRoot"]?.stringValue else {
                return "unknown"
            }
            guard name == op.market && path == home.appendingPathComponent(".tmp/marketplaces/" + op.market).path else {
                return "wrong"
            }
            return j["alreadyAdded"]?.boolValue == false && r.ok ? "ok" : "unknown"
        case .install, .installAnyway:
            guard let id = j["pluginId"]?.stringValue, let path = j["installedPath"]?.stringValue,
                let v = j["version"]?.stringValue
            else { return "unknown" }
            let expected = home.appendingPathComponent("plugins/cache/" + op.market + "/" + op.plugin + "/" + v)
            guard PluginID.isSafeName(v), j["name"]?.stringValue == op.plugin,
                j["marketplaceName"]?.stringValue == op.market, id == op.plugin + "@" + op.market, path == expected.path
            else { return "wrong" }
            if let target, target.files[id]?.version != v { return "wrong" }
            return r.ok ? "ok" : "unknown"
        case .updateMarketplace:
            guard let selected = j["selectedMarketplaces"]?.arrayValue, let roots = j["upgradedRoots"]?.arrayValue,
                let errors = j["errors"]?.arrayValue
            else { return "unknown" }
            guard selected == [.string(op.market)],
                roots.isEmpty || roots == [.string(home.appendingPathComponent(".tmp/marketplaces/" + op.market).path)]
            else { return "wrong" }
            if !r.ok || !errors.isEmpty { return "unknown" }
            return roots.isEmpty ? "noChange" : "ok"
        }
    }
}

import Darwin
import Foundation

public struct CodexPluginReview: Identifiable, Sendable {
    public let plan: CodexPluginPlan
    public let account: String, folder: String, lines: [String]
    /// Consent is tied to this rendering and these sealed bytes. It is never a preference.
    let consent: String
    public var id: String { plan.id }
    public static let notice =
        "Until this finishes, don’t start a new Codex session for this account or change its plugin settings. A simultaneous change could be lost. This review covers what Ornetic applies now; Codex may update it again when it starts."
    public var text: String {
        ([plan.title, account + " · " + folder] + lines + [Self.notice, "Ornetic cannot undo this change."]).joined(
            separator: "\n")
    }
}

public struct CodexPluginService: Sendable {
    let env: PDEnvironment
    var helper: URL?, fixture: [String: URL] = [:]
    /// Synthetic contract tests can place a second native writer exactly between return and observation.
    var fixtureAfterReturn: (@Sendable () throws -> Void)?
    var store: CPStore { .init(env: env) }
    public init(env: PDEnvironment) { self.env = env }
    func launcher(_ id: String) throws -> CodexPluginCLI {
        let area = try CPFiles.path(store.folder(id), "stage")
        var reg = Registry.load(env)
        for i in reg.entries.indices { reg.entries[i].hidden = false }
        let accounts = ProfileScanner.scan(env, registry: &reg, save: false).map(\.dir).filter { FileOps.isDirectory($0) }
        return try CodexPluginCLI(env: env, area: area, helper: helper, fixture: fixture, protecting: accounts)
    }
    func member(_ id: String) throws -> CodexPluginMember {
        guard let m = CodexPluginReport.read(env).members.first(where: { $0.id == id }) else {
            throw CPError.refused("This Codex account is unavailable.")
        }
        return m
    }
    static func anchors(_ home: URL) throws -> [String: DirIdentity] {
        var ids = [String: DirIdentity]()
        for rel in [".tmp", ".tmp/marketplaces", "plugins", "plugins/cache"] {
            let u = try CPFiles.path(home, rel)
            if try CPFiles.info(u) != nil { ids[rel] = try FileOps.directoryIdentity(u.path) }
        }
        return ids
    }
    static func bounds(_ home: URL, market: String) throws {
        for name in [
            "tmp", "tmp/arg0-macos", ".tmp", ".tmp/marketplaces", "plugins", "plugins/cache", "plugins/cache/" + market,
        ] {
            let p = try CPFiles.path(home, name)
            if let st = try CPFiles.info(p) {
                try cpRequire(st.st_mode & S_IFMT == S_IFDIR, "An account path is not a directory.")
            }
        }
        try cpRequire(
            try !CPFiles.children(CPFiles.path(home, "plugins/cache/" + market)).contains {
                $0.hasPrefix("plugin-install-")
            }, "Unfinished Codex plugin staging needs inspection.")
        let markets = try CPFiles.children(CPFiles.path(home, ".tmp/marketplaces"))
        try cpRequire(
            !markets.contains { $0.hasPrefix("marketplace-backup-") },
            "An unfinished Codex marketplace backup needs inspection.")
        for name in [".tmp/.staging", ".tmp/marketplaces/.staging", "plugins/.marketplace-plugin-source-staging"] {
            try cpRequire(
                try CPFiles.children(CPFiles.path(home, name)).isEmpty,
                "An unfinished Codex operation has staging files in this account.")
        }
    }
    static func origin(_ home: URL, market: String, remote: CPRemote) throws {
        let root = try CPFiles.path(home, ".tmp/marketplaces/" + market + "/.git")
        let config = String(decoding: try CPFiles.data(CPFiles.path(root, "config"), limit: 8192), as: UTF8.self)
        var section = ""
        var origin: String?
        var seen = Set<String>()
        for line in config.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = line
                continue
            }
            let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            try cpRequire(pair.count == 2, "Unknown Git checkout settings.")
            let k = pair[0].lowercased()
            let v = pair[1]
            try cpRequire(seen.insert(section + ":" + k).inserted, "Ambiguous Git checkout configuration.")
            switch section {
            case "[core]":
                let allowed = [
                    "repositoryformatversion": ["0"], "filemode": ["true", "false"], "bare": ["false"],
                    "logallrefupdates": ["true"], "ignorecase": ["true", "false"], "precomposeunicode": ["true", "false"],
                ]
                try cpRequire(allowed[k]?.contains(v) == true, "Unsupported Git checkout configuration.")
            case "[remote \"origin\"]":
                if k == "url" {
                    origin = v
                } else {
                    try cpRequire(
                        k == "fetch" && v == "+refs/heads/*:refs/remotes/origin/*", "Unsupported Git origin configuration.")
                }
            default:
                try cpRequire(
                    section.hasPrefix("[branch \"") && section.hasSuffix("\"]")
                        && ((k == "remote" && v == "origin")
                            || (k == "merge" && v.hasPrefix("refs/heads/") && CPFiles.safeRelative(v) != nil)),
                    "Unsupported Git checkout settings.")
            }
        }
        try cpRequire(origin == remote.url, "The checkout does not retain its canonical Git origin.")
        for rel in [
            "objects/info/alternates", "objects/info/http-alternates", "commondir", "config.worktree", "modules",
            "info/grafts", "refs/replace", "index.lock",
        ] {
            try cpRequire(
                try CPFiles.info(CPFiles.path(root, rel)) == nil,
                "The checkout is shared, incomplete or uses an external source.")
        }
        let hooks = try CPFiles.children(CPFiles.path(root, "hooks"))
        try cpRequire(hooks.allSatisfy { $0.hasSuffix(".sample") }, "This Git checkout contains an active Git hook.")
        // A file:// clone owns its object files; do not accept local-clone hardlinks or promisors.
        let objects = try CPFiles.path(root, "objects")
        for d in try CPFiles.children(objects) {
            let dir = try CPFiles.path(objects, d)
            for f in try CPFiles.children(dir) {
                guard let st = try CPFiles.info(CPFiles.path(dir, f)), st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
                    !f.hasSuffix(".promisor")
                else { throw CPError.refused("The Git object store is not independent.") }
            }
        }
    }
    func observation(_ m: CodexPluginMember, _ market: String, _ name: String, _ remote: CPRemote, key: Data) throws
        -> CPEvidence
    {
        try cpRequire(try FileOps.directoryIdentity(m.home.path) == m.identity, "The account folder changed.")
        try Self.bounds(m.home, market: market)
        let c = try CPConfig(m.home)
        let im = try CPImage.read(m.home, market, name)
        if im.head != nil {
            try cpRequire(c.remote(market) == remote, "The configured Git source or ref changed.")
            try Self.origin(m.home, market: market, remote: remote)
        }
        return .init(config: c.digest(key), image: im)
    }
    private func check(_ r: ProcessResult, _ op: CodexPluginCLI.Operation, _ home: URL) throws {
        try cpRequire(
            ["ok", "noChange"].contains(CodexPluginCLI.response(r, op: op, home: home)),
            "The offline rehearsal did not return the expected result.")
    }
    private func project(
        _ cli: CodexPluginCLI, _ op: CodexPluginCLI.Operation, _ outer: String?, _ files: [String: CPInstalled],
        _ dir: String, _ includeExternal: Bool
    ) throws -> (URL, CPCapture) {
        let home = cli.area.appendingPathComponent(dir)
        try FileOps.ensureDirectory(home)
        var capture = try CPCapture(cli, dir + "-sources")
        try capture.add(op.remote, commit: outer)
        let add = CodexPluginCLI.Operation(action: .addMarketplace, market: op.market, plugin: op.plugin, remote: op.remote)
        try check(cli.mutation(add, home: home, mirrors: capture.mirrors, shadow: true), add, home)
        let repo = try CPFiles.path(home, ".tmp/marketplaces/" + op.market)
        let catalog = try CPMarket(repo)
        try cpRequire(
            catalog.name == op.market && (try CPFiles.head(repo)) == capture.refs[op.remote.url]?.0,
            "The source resolved to a different marketplace.")
        try Self.origin(home, market: op.market, remote: op.remote)
        for n in Set(files.keys.compactMap { PluginID($0)?.name } + [op.plugin]).sorted() {
            let source = try catalog.source(n)
            if includeExternal, let external = source.repo { try capture.add(external, commit: source.sha) }
        }
        for id in files.keys.sorted() {
            guard let p = PluginID(id) else { throw CPError.refused("Invalid installed ID.") }
            let install = CodexPluginCLI.Operation(action: .install, market: op.market, plugin: p.name, remote: op.remote)
            try check(cli.mutation(install, home: home, mirrors: capture.mirrors, shadow: true), install, home)
        }
        if files.values.contains(where: { !$0.on }) {
            // Synthetic projection only. Never copy the member's config, trust, or unrelated settings.
            let config = home.appendingPathComponent("config.toml")
            let src =
                "[marketplaces.\"\(op.market)\"]\nsource_type = \"git\"\nsource = \"\(op.remote.url)\"\n"
                + (op.remote.ref.map { "ref = \"\($0)\"\n" } ?? "")
            let flags = files.keys.sorted().map { "[plugins.\"\($0)\"]\nenabled = \(files[$0]!.on)\n" }.joined(
                separator: "\n")
            try FileOps.atomicWrite(Data((src + "\n" + flags).utf8), to: config)
        }
        return (home, capture)
    }

    /// User initiated only. All mutating commands in this method target private projections.
    public func prepare(member mid: String, desired: String, action: CodexPluginAction) throws -> CodexPluginReview {
        try prepare(member: mid, desired: desired, action: action, previous: [])
    }
    func prepare(member mid: String, desired: String, action: CodexPluginAction, previous: [CodexPluginPlan]) throws
        -> CodexPluginReview
    {
        let sel = try CPSelection(env, member: mid, desired: desired, action: action)
        let m = sel.member
        let market = sel.id.marketplace
        let name = sel.id.name
        try store.gate(member: mid, market: market, allowVerification: true)
        try store.validateSupport(members: CodexPluginReport.read(env).members)
        try pruneExpired()
        let anchors = try Self.anchors(m.home)
        let key = try store.key(create: true)
        let id = "cp-" + UUID().uuidString.lowercased()
        let folder = try store.folder(id)
        let stage = folder.appendingPathComponent("stage")
        try FileOps.ensureDirectory(stage)
        var saved = false
        defer { if !saved { try? FileManager.default.removeItem(at: folder) } }
        let cli = try launcher(id)
        let op = CodexPluginCLI.Operation(action: action, market: market, plugin: name, remote: sel.remote)
        try cli.version()
        let disk = try observation(m, market, name, sel.remote, key: key)
        try disk.image.checkListing(cli.list(m.home), home: m.home, market: market, remote: sel.remote)
        let config = try CPConfig(m.home)
        var before = disk
        let prior = previous.map { $0.plugin + "@" + $0.market }
        for priorStep in previous {
            try cpRequire(
                action == .install && priorStep.action == .install && priorStep.memberIdentity == m.identity
                    && priorStep.originalConfig == disk.config && priorStep.scopeDigest == sel.scope,
                "A batch input changed during preparation.")
            if priorStep.market == market {
                let id = priorStep.plugin + "@" + market
                try cpRequire(
                    priorStep.before.image.head == disk.image.head && priorStep.before.image.checkout == disk.image.checkout
                        && config.plugins[id] == nil, "The marketplace changed during preparation.")
                before.image.sources[priorStep.plugin] = priorStep.after.image.sources[priorStep.plugin]
                before.image.files[id] = priorStep.after.image.files[id]
            }
        }
        before.config = config.digest(key, prior: prior)
        var target = before
        var mirrors: CPCapture
        let afterHome: URL
        if action == .addMarketplace {
            try cpRequire(
                before.image.head == nil && config.markets[market] == nil, "The marketplace name is already in use.")
            (afterHome, mirrors) = try project(cli, op, nil, [:], "reviewed", false)
            target.config = config.digest(key, market: market, remote: sel.remote)
        } else {
            guard let head = before.image.head else { throw CPError.refused("Review the marketplace first.") }
            let (shadow, current) = try project(cli, op, head, before.image.files, "reviewed", true)
            let reconstructed = try CPImage.read(shadow, market, name)
            try cpRequire(
                reconstructed == before.image, "The current checkout or installed files differ from the verified source.")
            try reconstructed.checkListing(cli.list(shadow, shadow: true), home: shadow, market: market, remote: sel.remote)
            afterHome = shadow
            if action == .updateMarketplace {
                let (candidate, incoming) = try project(cli, op, nil, [:], "candidate", false)
                let cat = try CPMarket(CPFiles.path(candidate, ".tmp/marketplaces/" + market))
                mirrors = incoming
                for n in Set(before.image.files.keys.compactMap { PluginID($0)?.name } + [name]) {
                    let src = try cat.source(n)
                    if let ext = src.repo { try mirrors.add(ext, commit: src.sha) }
                }
            } else {
                try cpRequire(before.image.files[sel.id.description] == nil, "This plugin is already registered in Codex.")
                target.config = config.digest(key, adding: sel.id.description, prior: prior)
                mirrors = current
            }
            try check(cli.mutation(op, home: shadow, mirrors: mirrors.mirrors, shadow: true), op, shadow)
        }
        target.image = try CPImage.read(afterHome, market, name)
        try target.image.checkListing(cli.list(afterHome, shadow: true), home: afterHome, market: market, remote: sel.remote)
        let expectedKeys = Set(before.image.files.keys).union(
            [.install, .installAnyway].contains(action) ? [sel.id.description] : [])
        try cpRequire(
            Set(target.image.files.keys) == expectedKeys && target.image.head == mirrors.refs[sel.remote.url]?.0,
            "The rehearsal changed an unexpected registration or checkout.")
        for (k, v) in before.image.files {
            try cpRequire(target.image.files[k]?.on == v.on, "The rehearsal changed an enabled flag.")
        }
        if action != .updateMarketplace {
            for (k, v) in before.image.files {
                try cpRequire(target.image.files[k] == v, "The rehearsal changed another plugin.")
            }
        }
        try cpRequire(
            try observation(m, market, name, sel.remote, key: key) == disk,
            "This account changed while preparing the review.")
        guard let group = m.group, let witness = sel.row.witness else {
            throw CPError.refused("The Claude source is unavailable.")
        }
        let plan = CodexPluginPlan(
            v: 1, id: id, created: Date(), member: mid, memberIdentity: m.identity, group: group, witness: witness,
            desired: desired, plugin: name, market: market, action: action, remote: sel.remote,
            competitors: sel.row.competitors, competitorProof: try sel.competingEvidence(key), before: before, after: target,
            mirrors: try mirrors.seals(), listed: sel.list, prerequisites: previous.map(\.id), originalConfig: disk.config,
            anchors: anchors, helperDigest: cli.helperDigest, scopeDigest: sel.scope)
        let review = try render(plan, m, key: key)
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        try store.gate(member: mid, market: market, allowVerification: true)
        try store.save(plan, key: key)
        saved = true
        // A new, independently captured source can supply the missing proof about this marketplace.
        // Keep the original receipt unchanged; it never becomes an Ornetic success.
        for e in try store.events() where e.receipt?.outcome == .needsVerification && e.member == mid && e.market == market {
            guard let prior = try? store.load(e.plan), prior.remote == plan.remote,
                prior.memberIdentity == plan.memberIdentity,
                plan.before.image.head != nil,
                plan.before.config == prior.after.config || plan.before.config == prior.before.config
            else { continue }
            let proof = action == .updateMarketplace ? plan.after.image : nil
            if proof == plan.before.image {
                try store.append(.init(kind: .verified, plan: e.plan, member: mid, market: market))
            }
        }
        return review
    }
    func mirrorPaths(_ p: CodexPluginPlan, _ cli: CodexPluginCLI) throws -> [String: URL] {
        let dir = p.action == .updateMarketplace ? "candidate-sources" : "reviewed-sources"
        let root = try CPFiles.path(cli.area, dir)
        var paths = [String: URL]()
        for (url, digest) in p.mirrors {
            let u = try CPFiles.path(root, Hashing.sha256Hex(url) + ".git")
            try cpRequire(try CPFiles.tree(u) == digest, "The frozen input is missing or changed. Prepare a new review.")
            paths[url] = u
        }
        return paths
    }
    private func render(_ p: CodexPluginPlan, _ m: CodexPluginMember, key: Data) throws -> CodexPluginReview {
        let root = try CPFiles.path(store.folder(p.id), "stage/reviewed")
        try cpRequire(try CPImage.read(root, p.market, p.plugin) == p.after.image, "The staged files have changed.")
        var lines = [
            "Source: " + p.remote.url, "Ref: " + (p.remote.ref ?? "repository default"),
            "Reviewed revision: " + (p.after.image.head ?? "unknown"),
        ]
        if p.action == .addMarketplace { lines.append("Adds this marketplace only. No plugin is installed.") }
        if !p.competitors.isEmpty { lines.append("Other copies: " + p.competitors.joined(separator: ", ")) }
        let ids =
            p.action == .updateMarketplace
            ? p.after.image.files.keys.sorted()
            : ([.install, .installAnyway].contains(p.action) ? [p.plugin + "@" + p.market] : [])
        let catalog = try CPMarket(CPFiles.path(root, ".tmp/marketplaces/" + p.market))
        for id in ids {
            guard let plugin = PluginID(id), let dir = try CodexPluginReport.installedDir(root, id: plugin),
                let to = p.after.image.files[id], let source = p.after.image.sources[plugin.name]
            else { throw CPError.refused("Missing staged plugin.") }
            let artifact = try CPArtifact(dir, expected: plugin.name)
            let old = p.before.image.files[id]
            try cpRequire(artifact.version == to.version, "The staged plugin version is ambiguous.")
            var change = "new"
            if let old {
                change =
                    old.digest == to.digest
                    ? "unchanged"
                    : old.version == to.version
                        ? "contents changed at the same version"
                        : PluginVersions.order(to.version, old.version) == .orderedAscending ? "downgrade" : "changed"
            }
            lines.append(
                "\(id): \(old?.version ?? "missing") → \(to.version) (\(change); \(to.on ? "enabled":"stays off"); \(p.listed[id] == true ? "listed":"Codex only")). Files: \(to.digest.prefix(16))."
            )
            if let from = p.before.image.sources[plugin.name], from != source {
                lines.append("Package source: " + from.reviewText + " → " + source.reviewText)
            } else {
                lines.append("Package source: " + source.reviewText)
            }
            if catalog.dependencies.contains(plugin.name)
                && !artifact.ignored.contains(where: { $0.contains("dependencies") })
            {
                lines.append("Codex ignores the marketplace entry’s declared plugin dependencies.")
            }
            lines += artifact.hooks.map { "Hook: " + $0 } + artifact.servers.map { "MCP: " + $0 } + artifact.ignored
        }
        if ids.contains(where: { p.after.image.files[$0] != nil }) {
            lines.append("Hook trust and server credentials are managed by Codex.")
        }
        let token = Hashing.hmacHex(
            key: key, p.id + Hashing.sha256Hex(try CPStore.encode(p)) + Hashing.sha256Hex(lines.joined(separator: "\n")))
        return .init(plan: p, account: m.names.joined(separator: ", "), folder: m.home.path, lines: lines, consent: token)
    }
    public func review(_ id: String) throws -> CodexPluginReview {
        let p = try store.load(id)
        try cpRequire(
            Date().timeIntervalSince(p.created) < 86400 && p.created <= Date(), "This review expired. Prepare a new one.")
        return try render(p, member(p.member), key: store.key())
    }
    public static func message(_ error: Error) -> String { CPPublic.error(error) }
}

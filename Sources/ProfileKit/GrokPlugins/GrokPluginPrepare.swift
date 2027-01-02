import Darwin
import Foundation

public struct GrokPluginReview: Identifiable, Sendable {
    public let plan: GrokPluginPlan
    public let account: String, folder: String, lines: [String]
    /// Consent is tied to this rendering and these sealed bytes. It is never a preference.
    let consent: String
    public var id: String { plan.id }

    public static let notice =
        "Until this finishes, don’t start a new Grok Build session for this account or change its plugin settings. A simultaneous change could be lost. This review covers what Ornetic applies now; Grok Build may update it again when it starts."

    public var text: String {
        ([plan.title, account + " · " + folder] + lines + [Self.notice, "Ornetic cannot undo this change."]).joined(
            separator: "\n")
    }
}

public struct GrokPluginService: Sendable {
    let env: PDEnvironment
    var helper: URL?, fixture: [String: URL] = [:]
    /// Synthetic contract tests can place a second native writer exactly between return and observation.
    var fixtureAfterReturn: (@Sendable () throws -> Void)?
    var store: GPStore { .init(env: env) }

    public init(env: PDEnvironment) { self.env = env }

    func launcher(_ id: String) throws -> GrokPluginCLI {
        let area = try CPFiles.path(store.folder(id), "stage")
        var reg = Registry.load(env)
        for i in reg.entries.indices { reg.entries[i].hidden = false }
        let accounts = ProfileScanner.scan(env, registry: &reg, save: false).map(\.dir).filter { FileOps.isDirectory($0) }
        return try GrokPluginCLI(env: env, area: area, helper: helper, fixture: fixture, protecting: accounts)
    }

    func member(_ id: String) throws -> GrokPluginMember {
        guard let m = GrokPluginReport.read(env).members.first(where: { $0.id == id }) else {
            throw CPError.refused("This Grok Build account is unavailable.")
        }
        return m
    }

    static func anchors(_ home: URL) throws -> [String: DirIdentity] {
        var ids = [String: DirIdentity]()
        for rel in ["installed-plugins", "marketplace-cache", "plugins"] {
            let u = try CPFiles.path(home, rel)
            if try CPFiles.info(u) != nil { ids[rel] = try FileOps.directoryIdentity(u.path) }
        }
        return ids
    }

    static func bounds(_ home: URL) throws {
        for name in ["installed-plugins", "marketplace-cache", "plugins"] {
            let p = try CPFiles.path(home, name)
            if let st = try CPFiles.info(p) {
                try cpRequire(st.st_mode & S_IFMT == S_IFDIR, "An account path is not a directory.")
            }
        }
    }

    static func origin(_ checkoutDir: URL, expectedURL: String) throws {
        let root = try CPFiles.path(checkoutDir, ".git")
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
                    let validFetch = v == "+refs/heads/*:refs/remotes/origin/*"
                        || (v.hasPrefix("+refs/heads/") && v.contains(":refs/remotes/origin/"))
                    try cpRequire(k == "fetch" && validFetch, "Unsupported Git origin configuration.")
                }
            default:
                try cpRequire(
                    section.hasPrefix("[branch \"") && section.hasSuffix("\"]")
                        && ((k == "remote" && v == "origin")
                            || (k == "merge" && v.hasPrefix("refs/heads/") && CPFiles.safeRelative(v) != nil)),
                    "Unsupported Git checkout settings.")
            }
        }
        try cpRequire(origin == expectedURL, "The checkout does not retain its expected Git origin.")
        for rel in [
            "objects/info/alternates", "objects/info/http-alternates", "commondir", "config.worktree", "modules",
            "info/grafts", "refs/replace", "index.lock",
        ] {
            try cpRequire(
                try CPFiles.info(CPFiles.path(root, rel)) == nil,
                "The checkout is shared, incomplete or uses an external repository.")
        }
        let hooks = try CPFiles.children(CPFiles.path(root, "hooks"))
        try cpRequire(hooks.allSatisfy { $0.hasSuffix(".sample") }, "This Git checkout contains an active Git hook.")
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

    func observation(
        _ m: GrokPluginMember, market: String, name: String, remote: CPRemote, configuredURL: String,
        expectedCacheID: String? = nil, key: Data
    ) throws -> GPEvidence {
        try cpRequire(try FileOps.directoryIdentity(m.home.path) == m.identity, "The account folder changed.")
        try Self.bounds(m.home)
        let c = try GPConfig(m.home)
        let im = try GPImage.read(
            m.home, market: market, wanted: name, configuredURL: configuredURL, expectedCacheID: expectedCacheID)
        if let cid = im.cacheID {
            let entry = c.market(named: market)
            try cpRequire(
                entry?.remote == remote && entry?.git == configuredURL,
                "The configured Git repository or ref changed.")
            try Self.origin(try CPFiles.path(m.home, "marketplace-cache/" + cid), expectedURL: configuredURL)
        }
        return .init(config: c.digest(key), image: im)
    }

    private func check(_ r: ProcessResult, _ op: GrokPluginCLI.Operation, _ home: URL) throws {
        try cpRequire(
            ["ok", "noChange"].contains(GrokPluginCLI.response(r, op: op, home: home)),
            "The offline rehearsal did not return the expected result.")
    }

    /// Writes only `[plugins]` enablement (`enabled` / `disabled`) into a synthetic staging `config.toml`,
    /// preserving any existing `[[marketplace.sources]]` entries in that staging file.
    private static func writeStagingPlugins(home: URL, enabled: [String], disabled: [String]) throws {
        let cfgURL = home.appendingPathComponent("config.toml")
        let existing = (try? Data(contentsOf: cfgURL)) ?? Data()
        let doc = existing.isEmpty ? nil : (try? TOMLDocument(data: existing))
        var lines = [String]()
        if let sources = doc?.root["marketplace"]?.tableValue?["sources"]?.arrayValue {
            for item in sources {
                guard let t = item.tableValue, let n = t["name"]?.stringValue, let g = t["git"]?.stringValue else {
                    continue
                }
                lines.append("[[marketplace.sources]]")
                lines.append("name = " + CodexServerEditor.formatValue(.string(n)))
                lines.append("git = " + CodexServerEditor.formatValue(.string(g)))
                if let b = t["branch"]?.stringValue {
                    lines.append("branch = " + CodexServerEditor.formatValue(.string(b)))
                }
                lines.append("")
            }
        }
        if !enabled.isEmpty || !disabled.isEmpty {
            lines.append("[plugins]")
            if !enabled.isEmpty {
                lines.append("enabled = " + CodexServerEditor.formatValue(.array(enabled.map { .string($0) })))
            }
            if !disabled.isEmpty {
                lines.append("disabled = " + CodexServerEditor.formatValue(.array(disabled.map { .string($0) })))
            }
            lines.append("")
        }
        try FileOps.atomicWrite(Data(lines.joined(separator: "\n").utf8), to: cfgURL)
    }

    private func project(
        _ cli: GrokPluginCLI,
        op: GrokPluginCLI.Operation,
        outerCommit: String?,
        preferredBranch: String?,
        installed: [String: GPInstalled],
        liveEnabled: [String],
        liveDisabled: [String],
        dir: String,
        preSeededMirrors: [String: URL]? = nil
    ) throws -> (home: URL, capture: GPCapture?, mirrors: [String: URL], head: String, cacheID: String) {
        let home = cli.area.appendingPathComponent(dir)
        try FileOps.ensureDirectory(home)

        let mirrors: [String: URL]
        var capture: GPCapture? = nil
        let expectedHead: String
        if let preSeededMirrors {
            mirrors = preSeededMirrors
            guard let mirrorURL = preSeededMirrors[op.remote.url] else {
                throw CPError.refused("Missing frozen mirror for chained update.")
            }
            expectedHead = try cli.git(["--git-dir", mirrorURL.path, "rev-parse", "--verify", "HEAD^{commit}"])
        } else {
            var cap = try GPCapture(cli, dir + "-sources")
            try cap.add(op.remote, commit: outerCommit, preferredBranch: preferredBranch)
            mirrors = cap.mirrors
            expectedHead = cap.refs[op.remote.url]?.0 ?? ""
            capture = cap
        }

        let add = GrokPluginCLI.Operation(
            action: .addMarketplace, grokMarket: op.grokMarket, plugin: op.plugin,
            remote: op.remote, configuredURL: op.configuredURL, cacheID: nil)
        try check(cli.mutation(add, home: home, mirrors: mirrors, shadow: true), add, home)

        let addedConf = try GPConfig(home)
        let cacheMap = try GPImage.scanMarketplaceCache(home, config: addedConf)
        guard let cid = cacheMap[op.configuredURL], GrokPluginCLI.isValidCacheID(cid) else {
            throw CPError.refused("The marketplace cache identifier could not be sealed.")
        }
        let repo = try CPFiles.path(home, "marketplace-cache/" + cid)
        _ = try CPMarket(repo)
        try cpRequire(
            addedConf.market(named: op.grokMarket)?.git == op.configuredURL
                && (try CPFiles.head(repo)) == expectedHead,
            "The repository resolved to a different marketplace.")
        try Self.origin(repo, expectedURL: op.configuredURL)

        // Seed only the live `[plugins]` enablement lists (never sibling marketplaces or secrets).
        if !liveEnabled.isEmpty || !liveDisabled.isEmpty {
            try Self.writeStagingPlugins(home: home, enabled: liveEnabled, disabled: liveDisabled)
        }

        for id in installed.keys.sorted() {
            guard let p = PluginID(id) else { throw CPError.refused("Invalid installed ID.") }
            let inst = GrokPluginCLI.Operation(
                action: .install, grokMarket: op.grokMarket, plugin: p.name,
                remote: op.remote, configuredURL: op.configuredURL, cacheID: cid)
            try check(cli.mutation(inst, home: home, mirrors: mirrors, shadow: true), inst, home)
        }
        // Restore exact live enablement after seeding installed plugins so rehearsal matches live `config.toml` `[plugins]`.
        if !installed.isEmpty || !liveEnabled.isEmpty || !liveDisabled.isEmpty {
            try Self.writeStagingPlugins(home: home, enabled: liveEnabled, disabled: liveDisabled)
        }
        return (home, capture, mirrors, expectedHead, cid)
    }

    /// Copies verified frozen mirrors from a prior step (Step 1 of `prepareUpdates`) into this step's staging directory
    /// so Steps 2..N require zero network access.
    private func copyFrozenMirrors(from prior: GrokPluginPlan, to stageArea: URL) throws -> [String: URL] {
        let priorStage = try CPFiles.path(store.folder(prior.id), "stage")
        let srcDirName = prior.action == .updateMarketplace ? "candidate-sources" : "reviewed-sources"
        let srcRoot = try CPFiles.path(priorStage, srcDirName)
        let dstRoot = try CPFiles.path(stageArea, "reviewed-sources")
        try FileOps.ensureDirectory(dstRoot)
        var out = [String: URL]()
        for (url, digest) in prior.mirrors {
            let leaf = Hashing.sha256Hex(url) + ".git"
            let src = try CPFiles.path(srcRoot, leaf)
            try cpRequire(try CPFiles.tree(src) == digest, "Frozen mirror changed during chained preparation.")
            let dst = dstRoot.appendingPathComponent(leaf)
            try FileManager.default.copyItem(at: src, to: dst)
            try cpRequire(try CPFiles.tree(dst) == digest, "Copied mirror verification failed.")
            out[url] = dst
        }
        return out
    }

    /// User initiated only. All mutating commands in this method target private staging projections.
    public func prepare(member mid: String, desired: String, action: GrokPluginAction) throws -> GrokPluginReview {
        try prepareStep(member: mid, desired: desired, action: action, previous: [], notes: [])
    }

    func prepareStep(
        member mid: String, desired: String, action: GrokPluginAction, previous: [GrokPluginPlan], notes: [String]
    ) throws -> GrokPluginReview {
        let sel = try GPSelection(env, member: mid, desired: desired, action: action)
        let m = sel.member
        let market = sel.id.marketplace
        let name = sel.id.name
        try store.gate(member: mid, market: market, allowVerification: true)
        try store.validateSupport(members: GrokPluginReport.read(env).members)
        try pruneExpired()
        let anchors = try Self.anchors(m.home)
        let key = try store.key(create: true)
        let id = "gp-" + UUID().uuidString.lowercased()
        let folder = try store.folder(id)
        let stage = folder.appendingPathComponent("stage")
        try FileOps.ensureDirectory(stage)
        var saved = false
        defer { if !saved { try? FileManager.default.removeItem(at: folder) } }

        let cli = try launcher(id)
        try cli.version()
        let disk = try observation(
            m, market: market, name: name, remote: sel.remote, configuredURL: sel.configuredURL, key: key)
        try disk.image.checkListing(
            cli.list(m.home), home: m.home, market: market, configuredURL: sel.configuredURL, remote: sel.remote)
        let config = try GPConfig(m.home)

        // Compute `before` state, chaining prior steps cleanly for BOTH install batches and updateMarketplace -> updatePlugin chains.
        var before = disk
        var beforeEnabled = config.enabled
        var beforeDisabled = config.disabled
        var inheritedMirrors: [String: URL]? = nil
        var inheritedSeals: [String: String]? = nil
        var priorStepForUpdateChain: GrokPluginPlan? = nil

        if !previous.isEmpty {
            if action == .install {
                for priorStep in previous {
                    try cpRequire(
                        priorStep.action == .install && priorStep.memberIdentity == m.identity
                            && priorStep.originalConfig == disk.config && priorStep.scopeDigest == sel.scope,
                        "A batch input changed during preparation.")
                    if priorStep.grokMarketName == market {
                        let pid = priorStep.plugin + "@" + market
                        try cpRequire(
                            priorStep.before.image.head == disk.image.head
                                && priorStep.before.image.checkout == disk.image.checkout
                                && disk.image.installed[pid] == nil,
                            "The marketplace changed during preparation.")
                        before.image.sources[priorStep.plugin] = priorStep.after.image.sources[priorStep.plugin]
                        before.image.installed[pid] = priorStep.after.image.installed[pid]
                    }
                    beforeEnabled = priorStep.afterPluginsEnabled
                    beforeDisabled = priorStep.afterPluginsDisabled
                }
                let priorDelta = Self.pluginsTable(enabled: beforeEnabled, disabled: beforeDisabled)
                before.config = config.digest(key, pluginsDelta: priorDelta)
            } else if action == .updatePlugin {
                guard let firstStep = previous.first,
                      firstStep.action == .updateMarketplace,
                      firstStep.grokMarketName == market,
                      firstStep.memberIdentity == m.identity,
                      firstStep.originalConfig == disk.config,
                      firstStep.scopeDigest == sel.scope
                else { throw CPError.refused("Invalid update chain preconditions.") }
                for extra in previous.dropFirst() {
                    try cpRequire(
                        extra.action == .updatePlugin && extra.grokMarketName == market
                            && extra.memberIdentity == m.identity && extra.originalConfig == disk.config
                            && extra.scopeDigest == sel.scope,
                        "An earlier update step changed during preparation.")
                }
                let lastStep = previous.last!
                before = lastStep.after
                beforeEnabled = lastStep.afterPluginsEnabled
                beforeDisabled = lastStep.afterPluginsDisabled
                inheritedMirrors = try copyFrozenMirrors(from: firstStep, to: stage)
                inheritedSeals = firstStep.mirrors
                priorStepForUpdateChain = firstStep
            } else {
                throw CPError.refused("Unsupported chained action.")
            }
        }

        let liveHeadBranch: String?
        if let cid = disk.image.cacheID {
            let liveCheckout = try CPFiles.path(m.home, "marketplace-cache/" + cid)
            liveHeadBranch = GPImage.readHeadBranch(liveCheckout)
        } else {
            liveHeadBranch = nil
        }

        var target = before
        let afterHome: URL
        let sealedCacheID: String
        let expectedHead: String
        let mirrorSeals: [String: String]
        let afterEnabled: [String]
        let afterDisabled: [String]

        if action == .addMarketplace {
            try cpRequire(
                before.image.head == nil && config.market(named: market) == nil,
                "The marketplace name is already in use.")
            let addOp = GrokPluginCLI.Operation(
                action: .addMarketplace, grokMarket: market, plugin: name,
                remote: sel.remote, configuredURL: sel.configuredURL, cacheID: nil)
            let proj = try project(
                cli, op: addOp, outerCommit: nil, preferredBranch: nil, installed: [:],
                liveEnabled: [], liveDisabled: [], dir: "reviewed")
            afterHome = proj.home
            sealedCacheID = proj.cacheID
            expectedHead = proj.head
            mirrorSeals = try proj.capture!.seals()
            let addedConf = try GPConfig(afterHome)
            guard let addedEntry = addedConf.market(named: market)?.rawTable else {
                throw CPError.refused("Rehearsal did not register the marketplace.")
            }
            target.config = config.digest(key, addingMarketplace: addedEntry)
            afterEnabled = beforeEnabled
            afterDisabled = beforeDisabled
        } else {
            guard let head = before.image.head, let cid = before.image.cacheID else {
                throw CPError.refused("Review the marketplace first.")
            }
            sealedCacheID = cid
            let baseOp = GrokPluginCLI.Operation(
                action: action, grokMarket: market, plugin: name,
                remote: sel.remote, configuredURL: sel.configuredURL, cacheID: cid)

            if let firstStep = priorStepForUpdateChain, let frozenMirrors = inheritedMirrors, let seals = inheritedSeals {
                // Chained Step 2..N (`.updatePlugin` after `.updateMarketplace`):
                // Reconstruct `shadow` at Step 1's OLD marketplace commit with pre-update plugins, then advance
                // marketplace cache to Step 1's NEW commit, then replay prior `.updatePlugin` steps offline so `shadow`
                // matches `before` byte-for-byte before running this step's `grok plugin update <name>`.
                let oldHead = firstStep.before.image.head!
                let oldProj = try project(
                    cli, op: baseOp, outerCommit: oldHead, preferredBranch: liveHeadBranch,
                    installed: firstStep.before.image.installed,
                    liveEnabled: beforeEnabled, liveDisabled: beforeDisabled, dir: "reviewed")
                let shadow = oldProj.home
                try cpRequire(oldProj.cacheID == cid, "Marketplace cache identifier mismatch during chained rehearsal.")
                let mktUp = GrokPluginCLI.Operation(
                    action: .updateMarketplace, grokMarket: market, plugin: name,
                    remote: sel.remote, configuredURL: sel.configuredURL, cacheID: cid)
                try check(cli.mutation(mktUp, home: shadow, mirrors: frozenMirrors, shadow: true), mktUp, shadow)
                for prevUpdate in previous.dropFirst() {
                    let prevOp = GrokPluginCLI.Operation(
                        action: .updatePlugin, grokMarket: market, plugin: prevUpdate.plugin,
                        remote: sel.remote, configuredURL: sel.configuredURL, cacheID: cid)
                    try check(cli.mutation(prevOp, home: shadow, mirrors: frozenMirrors, shadow: true), prevOp, shadow)
                }
                var reconstructed = try GPImage.read(
                    shadow, market: market, wanted: name, configuredURL: sel.configuredURL, expectedCacheID: cid)
                try cpRequire(reconstructed.otherInstalled.isEmpty, "Unexpected staging plugins.")
                reconstructed.otherInstalled = before.image.otherInstalled
                try cpRequire(
                    reconstructed == before.image,
                    "The chained staging state differs from the verified previous step.")
                try check(cli.mutation(baseOp, home: shadow, mirrors: frozenMirrors, shadow: true), baseOp, shadow)
                afterHome = shadow
                expectedHead = head
                mirrorSeals = seals
                afterEnabled = beforeEnabled
                afterDisabled = beforeDisabled
                target.config = before.config
            } else {
                // Single-step `.install`, `.installAnyway`, `.updateMarketplace`, or standalone `.updatePlugin`.
                let proj = try project(
                    cli, op: baseOp, outerCommit: head, preferredBranch: liveHeadBranch,
                    installed: before.image.installed,
                    liveEnabled: beforeEnabled, liveDisabled: beforeDisabled, dir: "reviewed")
                try cpRequire(proj.cacheID == cid, "Marketplace cache identifier mismatch during rehearsal.")
                let shadow = proj.home
                var reconstructed = try GPImage.read(
                    shadow, market: market, wanted: name, configuredURL: sel.configuredURL, expectedCacheID: cid)
                try cpRequire(reconstructed.otherInstalled.isEmpty, "Unexpected staging plugins.")
                reconstructed.otherInstalled = before.image.otherInstalled
                try cpRequire(
                    reconstructed == before.image,
                    "The current checkout or installed files differ from the verified repository.")
                try reconstructed.checkListing(
                    cli.list(shadow, shadow: true), home: shadow, market: market,
                    configuredURL: sel.configuredURL, remote: sel.remote)
                afterHome = shadow

                if action == .updateMarketplace {
                    let cand = try project(
                        cli, op: baseOp, outerCommit: nil, preferredBranch: liveHeadBranch,
                        installed: [:], liveEnabled: [], liveDisabled: [], dir: "candidate")
                    try cpRequire(cand.cacheID == cid, "Incoming marketplace cache identifier changed.")
                    try check(cli.mutation(baseOp, home: shadow, mirrors: cand.mirrors, shadow: true), baseOp, shadow)
                    expectedHead = cand.head
                    mirrorSeals = try cand.capture!.seals()
                    afterEnabled = beforeEnabled
                    afterDisabled = beforeDisabled
                    target.config = before.config
                } else if action == .updatePlugin {
                    try check(cli.mutation(baseOp, home: shadow, mirrors: proj.mirrors, shadow: true), baseOp, shadow)
                    expectedHead = head
                    mirrorSeals = try proj.capture!.seals()
                    afterEnabled = beforeEnabled
                    afterDisabled = beforeDisabled
                    target.config = before.config
                } else {
                    try cpRequire(
                        before.image.installed[sel.id.description] == nil,
                        "This plugin is already registered in Grok Build.")
                    try check(cli.mutation(baseOp, home: shadow, mirrors: proj.mirrors, shadow: true), baseOp, shadow)
                    expectedHead = head
                    mirrorSeals = try proj.capture!.seals()
                    let afterConf = try GPConfig(shadow)
                    afterEnabled = afterConf.enabled
                    afterDisabled = afterConf.disabled
                    let delta = Self.pluginsTable(enabled: afterEnabled, disabled: afterDisabled)
                    target.config = config.digest(key, pluginsDelta: delta)
                }
            }
        }

        var nextImage = try GPImage.read(
            afterHome, market: market, wanted: name, configuredURL: sel.configuredURL, expectedCacheID: sealedCacheID)
        try cpRequire(nextImage.otherInstalled.isEmpty, "The rehearsal touched an unrelated plugin.")
        nextImage.otherInstalled = before.image.otherInstalled
        target.image = nextImage
        try target.image.checkListing(
            cli.list(afterHome, shadow: true), home: afterHome, market: market,
            configuredURL: sel.configuredURL, remote: sel.remote)

        let expectedKeys = Set(before.image.installed.keys).union(
            [.install, .installAnyway].contains(action) ? [sel.id.description] : [])
        try cpRequire(
            Set(target.image.installed.keys) == expectedKeys
                && target.image.head == expectedHead
                && target.image.cacheID == sealedCacheID,
            "The rehearsal changed an unexpected registration or checkout.")
        for (k, v) in before.image.installed {
            try cpRequire(target.image.installed[k]?.enabled == v.enabled, "The rehearsal changed an enabled flag.")
        }
        if action != .updatePlugin {
            for (k, v) in before.image.installed {
                try cpRequire(target.image.installed[k] == v, "The rehearsal changed another plugin.")
            }
        } else {
            for (k, v) in before.image.installed where k != sel.id.description {
                try cpRequire(target.image.installed[k] == v, "The rehearsal changed a sibling plugin.")
            }
        }

        try cpRequire(
            try observation(m, market: market, name: name, remote: sel.remote, configuredURL: sel.configuredURL, key: key) == disk,
            "This account changed while preparing the review.")
        guard let group = m.group, let witness = sel.row.witness else {
            throw CPError.refused("The Claude list is unavailable.")
        }

        let plan = GrokPluginPlan(
            v: 1, id: id, created: Date(), member: mid, memberIdentity: m.identity, group: group, witness: witness,
            desired: desired, plugin: name, claudeMarketName: sel.row.claudeMarketName, grokMarketName: market,
            action: action, remote: sel.remote, configuredURL: sel.configuredURL, cacheID: sealedCacheID,
            competitors: sel.row.competitors, competitorProof: try sel.competingEvidence(key),
            before: before, after: target, mirrors: mirrorSeals, listed: sel.list,
            prerequisites: previous.map(\.id), originalConfig: disk.config,
            afterPluginsEnabled: afterEnabled, afterPluginsDisabled: afterDisabled,
            anchors: anchors, binaryDigest: cli.binaryDigest, helperDigest: cli.helperDigest,
            scopeDigest: sel.scope, notes: notes)
        let review = try render(plan, m, key: key)

        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        try store.gate(member: mid, market: market, allowVerification: true)
        try store.save(plan, key: key)
        saved = true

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

    private static func pluginsTable(enabled: [String], disabled: [String]) -> [String: TOMLValue] {
        var t = [String: TOMLValue]()
        if !enabled.isEmpty { t["enabled"] = .array(enabled.map { .string($0) }) }
        if !disabled.isEmpty { t["disabled"] = .array(disabled.map { .string($0) }) }
        return t
    }

    func mirrorPaths(_ p: GrokPluginPlan, _ cli: GrokPluginCLI) throws -> [String: URL] {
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

    private func render(_ p: GrokPluginPlan, _ m: GrokPluginMember, key: Data) throws -> GrokPluginReview {
        let root = try CPFiles.path(store.folder(p.id), "stage/reviewed")
        var stagedImage = try GPImage.read(
            root, market: p.grokMarketName, wanted: p.plugin,
            configuredURL: p.configuredURL, expectedCacheID: p.cacheID)
        stagedImage.otherInstalled = p.after.image.otherInstalled
        try cpRequire(stagedImage == p.after.image, "The staged files have changed.")

        var lines = [
            "Repository: " + p.remote.url,
            "Ref: " + (p.remote.ref ?? "repository default"),
            "Reviewed revision: " + (p.after.image.head ?? "unknown"),
        ]
        if p.claudeMarketName != p.grokMarketName {
            lines.append("Marketplace name in Grok Build: " + p.grokMarketName + " (Claude calls it " + p.claudeMarketName + ").")
        }
        if p.action == .addMarketplace {
            lines.append("Adds this marketplace only. No plugin is installed.")
        } else if p.action == .updateMarketplace {
            lines.append("Updates the cached marketplace repository only. Installed plugin copies are updated in the following steps.")
        }
        if !p.competitors.isEmpty {
            lines.append("Other copies: " + p.competitors.joined(separator: ", "))
        }

        let ids: [String]
        switch p.action {
        case .addMarketplace, .updateMarketplace: ids = []
        case .install, .installAnyway, .updatePlugin: ids = [p.plugin + "@" + p.grokMarketName]
        }

        if !ids.isEmpty {
            let reg = try GPRegistry.read(root)
            for id in ids {
                guard let plugin = PluginID(id),
                      let entry = reg.entries.first(where: { reg.logicalID(for: $0) == id }),
                      let to = p.after.image.installed[id],
                      let pkgSource = p.after.image.sources[plugin.name]
                else { throw CPError.refused("Missing staged plugin.") }
                let artifact = try GPArtifact(entry.dir, expected: plugin.name)
                let old = p.before.image.installed[id]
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
                    "\(id): \(old?.version ?? "missing") → \(to.version) (\(change); \(to.enabled ? "enabled" : "stays off"); \(p.listed[id] == true ? "listed" : "Grok Build only")). Files: \(to.digest.prefix(16))."
                )
                if let from = p.before.image.sources[plugin.name], from != pkgSource {
                    lines.append("Package path: " + from.reviewText + " → " + pkgSource.reviewText)
                } else {
                    lines.append("Package path: " + pkgSource.reviewText)
                }
                if let summary = artifact.summaryLine { lines.append(summary) }
                lines += artifact.hooks.map { "Hook: " + $0 } + artifact.servers.map { "MCP: " + $0 }
            }
            if [.install, .installAnyway].contains(p.action) {
                lines.append("Approving this review passes --trust to Grok Build so its declared hooks and MCP servers can run in future sessions.")
            }
            lines.append("Hook trust and server credentials are controlled by Grok Build.")
        }
        lines += p.notes

        let token = Hashing.hmacHex(
            key: key,
            p.id + Hashing.sha256Hex(try GPStore.encode(p)) + Hashing.sha256Hex(lines.joined(separator: "\n")))
        return .init(plan: p, account: m.names.joined(separator: ", "), folder: m.home.path, lines: lines, consent: token)
    }

    public func review(_ id: String) throws -> GrokPluginReview {
        let p = try store.load(id)
        try cpRequire(
            Date().timeIntervalSince(p.created) < 86400 && p.created <= Date(),
            "This review expired. Prepare a new one.")
        return try render(p, member(p.member), key: store.key())
    }

    public static func message(_ error: Error) -> String { GPPublic.error(error) }
}

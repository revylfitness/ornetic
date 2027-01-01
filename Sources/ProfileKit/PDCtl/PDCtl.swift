import Foundation

/// `pdctl`: the command-line face of Ornetic. Same engine as the app.
public struct PDCtl {
    var env: PDEnvironment
    var runner: ClaudeRunning
    var store: SecretStore
    var probes: Probes
    var out: (String) -> Void
    var err: (String) -> Void
    var stdinReader: () -> String?

    public init(env: PDEnvironment, runner: ClaudeRunning? = nil, store: SecretStore = AppKeychain(), probes: Probes? = nil,
                out: @escaping (String) -> Void = { print($0) },
                err: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
                stdinReader: @escaping () -> String? = { readLine(strippingNewline: true) }) {
        self.env = env
        self.runner = runner ?? ClaudeCLI(env: env)
        self.store = store
        self.probes = probes ?? .live(env)
        self.out = out; self.err = err; self.stdinReader = stdinReader
    }

    public static let usage = """
    pdctl — Ornetic from the command line

      scan [--json]                     List profiles, logins, servers and sessions
      findings                          Things worth knowing about each profile
      import [--save] [--exclude a,b]   Propose a catalog from current servers (dry run unless --save)
      drift [--profile slug] [--json]   Compare each profile with the catalog
      plan match [--profile slug]... [--save]
                                        Build "Make all profiles match"
      plans                             List saved plans (servers and plugins)
      show <plan-id>                    Show one plan
      apply <plan-id> [--profile slug]... [--yes]
                                        Apply a saved plan (only listed profiles, if given)
      undo <plan-id> [--apply]          Build (and optionally apply) the undo of an applied plan
      reconcile                         Settle changes interrupted by a crash
      links [--json]                    Shared-file status for every profile
      plugins --codex [--json]          Codex coverage and review options by account
      plan plugins --codex              Show Codex candidates; --prepare stages a manual review
      plugins --grok [--json]           Grok Build coverage and review options by account
      plan plugins --grok               Show Grok Build candidates; --prepare stages a manual review
      plugins [--json]                  Plugins in each group of accounts that share settings
      plugins --demo [mixed|split]      The same, for demo data
      plugins check [--profile slug]... Check marketplaces for plugin updates
      plugins resume [--yes]            Resume plugin sync after it stopped
      plan plugins [--profile slug]... [--update] [--save]
                                        Install missing plugins (and update, with --update)
      secret set NAME [--profile slug]  Save a variable value (read from stdin) in the Keychain
      secret list | check NAME | rm NAME [--profile slug]
      env <slug>                        Shell exports to run Claude Code as that profile
      shims install|remove|status [--codex|--grok]
                                        claude-<slug>, codex-<slug> or grok-<slug> commands in ~/.local/bin
      open <slug> [--cwd DIR]           Open Claude Code for a profile in Terminal
      doctor                            Check claude, app data, journal, secrets and the S4 spike
    """

    // MARK: Entry

    @discardableResult
    public func run(_ argv: [String]) -> Int32 {
        var args = argv
        guard !args.isEmpty else { out(Self.usage); return 0 }
        if CodexPluginCtl.handles(args) { return CodexPluginCtl(env: env, out: out, err: err, read: stdinReader).run(args) }
        if GrokPluginCtl.handles(args) { return GrokPluginCtl(env: env, out: out, err: err, read: stdinReader).run(args) }
        if PluginCtl.handles(args) {
            return PluginCtl(env: env, claude: runner, out: out, err: err, stdinReader: stdinReader).run(args)
        }
        let cmd = args.removeFirst()
        do {
            switch cmd {
            case "scan": return try scan(json: args.contains("--json"))
            case "findings": return findings()
            case "import": return try importCmd(args)
            case "drift": return try drift(args)
            case "plan": return try plan(args)
            case "plans": return plans()
            case "show": return try show(args)
            case "apply": return try apply(args)
            case "undo": return try undo(args)
            case "reconcile": return reconcile()
            case "links": return links(json: args.contains("--json"))
            case "secret": return try secret(args)
            case "env": return try envCmd(args)
            case "shims": return try shims(args)
            case "open": return try openCmd(args)
            case "doctor": return doctor()
            case "codex-roundtrip": return codexRoundTrip(args)
            case "help", "-h", "--help": out(Self.usage); return 0
            default: err("Unknown command \(cmd).\n\n" + Self.usage); return 2
            }
        } catch {
            err("Error: \(error.localizedDescription)")
            return 1
        }
    }

    /// Left out of the usage list: the live check of a Codex settings file (`CodexRoundTrip`).
    func codexRoundTrip(_ args: [String]) -> Int32 {
        guard let path = positional(args).first else {
            err("Usage: pdctl codex-roundtrip <codex-home> [--support <folder>]"); return 2
        }
        var e = env
        if let support = values(args, "--support").first {
            e.appSupport = URL(fileURLWithPath: (support as NSString).expandingTildeInPath).standardizedFileURL
        }
        let home = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        return CodexRoundTrip(env: e, runner: runner, out: out).run(home: home)
    }

    // MARK: Helpers

    func machine() -> MachineScan {
        var reg = Registry.load(env)
        return MachineScan.run(env, registry: &reg, probes: probes)
    }

    func values(_ args: [String], _ flag: String) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == flag, i + 1 < args.count { out.append(args[i + 1]); i += 2 } else { i += 1 }
        }
        return out
    }

    func positional(_ args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        let valued: Set<String> = ["--profile", "--exclude", "--cwd", "--support"]
        while i < args.count {
            if valued.contains(args[i]) { i += 2; continue }
            if !args[i].hasPrefix("--") { out.append(args[i]) }
            i += 1
        }
        return out
    }

    func table(_ rows: [[String]]) -> String {
        guard let first = rows.first else { return "" }
        var widths = Array(repeating: 0, count: first.count)
        for r in rows { for (i, c) in r.enumerated() where i < widths.count { widths[i] = max(widths[i], c.count) } }
        return rows.map { r in
            r.enumerated().map { i, c in i == r.count - 1 ? c : c.padding(toLength: widths[i], withPad: " ", startingAt: 0) }.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    func printJSON(_ v: JSONValue) { out(v.prettyString) }

    func catalogOrThrow() throws -> Catalog {
        guard let c = Catalog.load(env) else { throw PDError.notFound("No catalog yet. Run `pdctl import --save` or use the app's first-run import.") }
        return c
    }

    func report(_ scan: MachineScan, _ catalog: Catalog) -> DriftReport {
        // Each provider reports servers only from its own installed plugins.
        let inventories = Dictionary(uniqueKeysWithValues: scan.identities.map { ($0.slug, PluginInventory.read(identity: $0)) })
        return PlanBuilder.driftReport(env: env, scan: scan, catalog: catalog, canonicalizer: Canonicalizer(runner: runner, env: env),
                                       pluginServers: inventories.mapValues(\.pluginServers))
    }

    // MARK: Commands

    func scan(json: Bool) throws -> Int32 {
        let s = machine()
        if json {
            let arr: [JSONValue] = s.identities.map { i in
                let st = s.status(i.slug)!
                var o: [String: JSONValue] = [
                    "slug": .string(i.slug), "name": .string(i.displayName), "dir": .string(i.dir.path),
                    "default": .bool(i.isDefault), "keychainItem": .bool(st.keychainItem),
                    "login": .string(st.kind.rawValue), "mcpServers": .array(st.config.mcpServers.keys.sorted().map { .string($0) }),
                    "sessions": .int(Int64(st.sessions.count)), "folderPeers": .array(s.groups.folderPeers(of: i).map { .string($0) }),
                    "settingsPeers": .array(s.groups.settingsPeers(of: i).map { .string($0) }),
                ]
                switch st.config.status {
                case .ok: o["config"] = "ok"
                case .missing: o["config"] = "missing"
                case .unreadable(let w): o["config"] = .string("unreadable: \(w)")
                }
                if let e = st.email { o["email"] = .string(e) }
                return .object(o)
            }
            printJSON(.array(arr))
            return 0
        }
        var rows = [["PROFILE", "FOLDER", "LOGIN", "KEYCHAIN", "MCP", "SESSIONS", "SHARES"]]
        for i in s.identities {
            let st = s.status(i.slug)!
            let cfg: String
            switch st.config.status { case .ok: cfg = "\(st.config.mcpServers.count)"; case .missing: cfg = "no file"; case .unreadable: cfg = "unreadable" }
            let peers = (s.groups.folderPeers(of: i) + s.groups.settingsPeers(of: i)).filter { $0 != i.slug }
            rows.append([i.slug, i.dir.tildePath(home: env.home), st.email ?? st.kind.label, st.keychainItem ? "yes" : "no", cfg,
                         st.sessions.isEmpty ? "-" : st.sessions.map(\.launcherName).joined(separator: ","),
                         Array(Set(peers)).sorted().joined(separator: ",")])
        }
        out(table(rows))
        return 0
    }

    func findings() -> Int32 {
        let f = Findings.compute(scan: machine(), env: env)
        if f.isEmpty { out("Nothing to report."); return 0 }
        for x in f {
            let mark = x.severity == .warning ? "!" : (x.severity == .notice ? "•" : "·")
            out("\(mark) [\(x.identitySlug)] \(x.title) — \(x.detail)")
            for p in x.paths.prefix(5) { out("    \(p.replacingOccurrences(of: env.home.path, with: "~"))") }
            if x.paths.count > 5 { out("    … and \(x.paths.count - 5) more") }
        }
        return 0
    }

    func importCmd(_ args: [String]) throws -> Int32 {
        let s = machine()
        var excl = s.importExclusions()
        for e in values(args, "--exclude").flatMap({ $0.split(separator: ",").map(String.init) }) { excl[e] = "excluded on the command line" }
        let p = Importer.propose(scan: s, exclude: excl)
        let core = p.catalog.sets[p.coreSetId]!
        out("Core set: \(core.serverIds.count) servers")
        out("  " + core.serverIds.compactMap { p.catalog.servers[$0]?.name }.sorted().joined(separator: ", "))
        out("Profiles managed: \(p.included.joined(separator: ", "))")
        for (k, v) in p.excluded.sorted(by: { $0.key < $1.key }) { out("Left alone: \(k) (\(v))") }
        for n in p.notes { out("Note: \(n)") }
        if args.contains("--save") {
            if Catalog.load(env) != nil && !args.contains("--force") { throw PDError.refused("A catalog already exists. Use --force to replace it.") }
            try env.ensureAppDirs()
            try p.catalog.save(env)
            out("Saved \(env.catalogFile.path)")
        } else {
            out("(dry run — add --save to keep it)")
        }
        return 0
    }

    func drift(_ args: [String]) throws -> Int32 {
        let s = machine()
        let c = try catalogOrThrow()
        let r = report(s, c)
        let only = Set(values(args, "--profile"))
        if args.contains("--json") {
            var o: [String: JSONValue] = [:]
            for (slug, rows) in r.rows where only.isEmpty || only.contains(slug) {
                o[slug] = .array(rows.map { .object(["name": .string($0.name), "state": .string($0.state.rawValue),
                                                     "badges": .array($0.badges.map { .string($0.label) })]) })
            }
            printJSON(.object(o)); return 0
        }
        for i in s.identities where only.isEmpty || only.contains(i.slug) {
            guard r.managed.contains(i.slug) else { out("\(i.slug): not managed"); continue }
            let rows = r.rows(for: i.slug)
            let drifted = rows.filter { $0.state.isDrift }
            let counts = Dictionary(grouping: rows, by: \.state).mapValues(\.count)
            out("\(i.slug): " + DriftState.allCases.compactMap { st in counts[st].map { "\($0) \(st.label.lowercased())" } }.joined(separator: ", "))
            for d in drifted { out("    \(d.state.label): \(d.name)" + (d.badges.isEmpty ? "" : "  [" + d.badges.map(\.label).joined(separator: "; ") + "]")) }
        }
        for w in r.warnings { out("Warning: \(w)") }
        return 0
    }

    func describe(_ p: ChangePlan) {
        out("\(p.title)  [\(p.id)]  \(p.status.rawValue)")
        out("  \(p.summaryLine)")
        for slug in Set(p.ops.map(\.identitySlug)).sorted() {
            out("  \(slug):")
            for op in p.ops where op.identitySlug == slug {
                out("    [\(op.included ? "x" : " ")] \(op.summary)" + (op.note.map { " — \($0)" } ?? ""))
            }
        }
        for w in p.warnings { out("  Warning: \(w)") }
    }

    func plan(_ args: [String]) throws -> Int32 {
        guard positional(args).first == "match" else { throw PDError.precondition("Usage: pdctl plan match [--profile slug]... [--save]") }
        let s = machine()
        let c = try catalogOrThrow()
        let only = Set(values(args, "--profile"))
        let p = PlanBuilder.makeAllMatch(scan: s, report: report(s, c), only: only.isEmpty ? nil : only)
        describe(p)
        if args.contains("--save") { try env.ensureAppDirs(); try p.save(env); out("Saved plan \(p.id)") }
        return 0
    }

    func plans() -> Int32 {
        let all = ChangePlan.all(env)
        let pluginPlans = PluginPlan.all(env)
        if all.isEmpty && pluginPlans.isEmpty { out("No plans."); return 0 }
        let history = pluginPlans.isEmpty ? nil : PluginHistory.load(env)
        let pluginRows = pluginPlans.map {
            [$0.id, history?.status($0, now: Date()).rawValue ?? "unknown", "Plugin installs and updates", PluginCtl.summary($0)]
        }
        out(table([["ID", "STATUS", "TITLE", "SUMMARY"]] + all.map { [$0.id, $0.status.rawValue, $0.title, $0.summaryLine] } + pluginRows))
        return 0
    }

    func show(_ args: [String]) throws -> Int32 {
        guard let id = positional(args).first else { throw PDError.precondition("Usage: pdctl show <plan-id>") }
        describe(try ChangePlan.load(env, id: id))
        return 0
    }

    func apply(_ args: [String]) throws -> Int32 {
        guard let id = positional(args).first else { throw PDError.precondition("Usage: pdctl apply <plan-id> [--profile slug]...") }
        var p = try ChangePlan.load(env, id: id)
        guard p.status == .pending || p.status == .partial else { throw PDError.refused("Plan \(id) is \(p.status.rawValue)") }
        let only = Set(values(args, "--profile"))
        let s = machine()
        let targets = only.isEmpty ? Set(p.identitySlugs) : only
        let busy = targets.filter { !(s.status($0)?.sessions.isEmpty ?? true) }
        if !busy.isEmpty { out("Note: Claude Code is running for \(busy.sorted().joined(separator: ", ")); those sessions pick up changes after a restart.") }
        if !args.contains("--yes") {
            describe(p)
            out("Apply\(only.isEmpty ? "" : " to \(only.sorted().joined(separator: ", "))")? Type yes:")
            guard stdinReader()?.lowercased() == "yes" else { out("Cancelled."); return 1 }
        }
        try env.ensureAppDirs()
        try BackupStore.ensureInitialSnapshot(env, identities: s.identities)
        let ex = PlanExecutor(env: env, runner: runner, identities: s.identities)
        let r = ex.apply(&p, onlyIdentities: only.isEmpty ? nil : only)
        for res in r.results { out("  \(res.status.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) \(res.identitySlug): \(res.summary)" + (res.message.map { " — \($0)" } ?? "")) }
        if !only.isEmpty {
            // Partial apply: keep the rest pending as its own plan.
            let rest = p.ops.filter { !only.contains($0.identitySlug) }
            if !rest.isEmpty {
                var remaining = ChangePlan(title: p.title, ops: rest, warnings: p.warnings)
                remaining.status = .pending
                try remaining.save(env)
                out("Remaining changes for other profiles saved as plan \(remaining.id)")
            }
        }
        out(r.ok ? "Done. Plan \(p.id) applied." : "Finished with \(r.failures.count) problem(s). Plan \(p.id) is \(p.status.rawValue).")
        return r.ok ? 0 : 1
    }

    func undo(_ args: [String]) throws -> Int32 {
        guard let id = positional(args).first else { throw PDError.precondition("Usage: pdctl undo <plan-id> [--apply]") }
        let p = try ChangePlan.load(env, id: id)
        let s = machine()
        let ex = PlanExecutor(env: env, runner: runner, identities: s.identities)
        guard var u = ex.undoPlan(for: p) else { out("Nothing to undo for \(id)."); return 0 }
        try u.save(env)
        describe(u)
        if args.contains("--apply") {
            let r = ex.apply(&u)
            for res in r.results { out("  \(res.status.rawValue) \(res.identitySlug): \(res.summary)" + (res.message.map { " — \($0)" } ?? "")) }
            return r.ok ? 0 : 1
        }
        out("Saved undo plan \(u.id). Run `pdctl apply \(u.id)` to apply it.")
        return 0
    }

    func reconcile() -> Int32 {
        let s = machine()
        let notes = PlanExecutor(env: env, runner: runner, identities: s.identities).reconcile()
        out(notes.isEmpty ? "Nothing interrupted." : notes.joined(separator: "\n"))
        return 0
    }

    func links(json: Bool) -> Int32 {
        let s = machine()
        let cfg = LinkConfig.load(env)
        var rows = [["PROFILE"] + LinkItem.all.map(\.name)]
        var done = Set<String>()
        for i in s.identities where i.isClaude && done.insert(i.folderKey).inserted {
            rows.append([i.slug] + LinkItem.all.map { LinkInspector.status(item: $0, folder: i.dir, source: cfg.source).label })
        }
        out("Shared source: \(cfg.source.tildePath(home: env.home))")
        out(table(rows))
        return 0
    }

    func secret(_ args: [String]) throws -> Int32 {
        let pos = positional(args)
        let slug = values(args, "--profile").first
        switch pos.first {
        case "list":
            let items = store.list()
            out(items.isEmpty ? "No saved variables." : items.map { "\($0.name)" + ($0.identitySlug.map { " (\($0) only)" } ?? "") }.joined(separator: "\n"))
        case "set":
            guard pos.count >= 2 else { throw PDError.precondition("Usage: pdctl secret set NAME [--profile slug]  (value on stdin)") }
            guard let v = stdinReader(), !v.isEmpty else { throw PDError.precondition("No value on stdin") }
            try store.set(pos[1], value: v, identitySlug: slug)
            try? SecretChanges.recordSet(env, store: store, name: pos[1], slug: slug, value: v)
            out("Saved \(pos[1])\(slug.map { " for \($0)" } ?? "").")
        case "check":
            // Reads the value without printing it: proves the Keychain lets this binary read it.
            guard pos.count >= 2 else { throw PDError.precondition("Usage: pdctl secret check NAME [--profile slug]") }
            if store.get(pos[1], identitySlug: slug) != nil { out("\(pos[1]): readable"); return 0 }
            out("\(pos[1]): not found or not readable"); return 1
        case "rm":
            guard pos.count >= 2 else { throw PDError.precondition("Usage: pdctl secret rm NAME [--profile slug]") }
            try store.delete(pos[1], identitySlug: slug)
            try? SecretChanges.recordDelete(env, name: pos[1], slug: slug)
            out("Removed \(pos[1]).")
        default:
            throw PDError.precondition("Usage: pdctl secret set|list|check|rm")
        }
        return 0
    }

    func envCmd(_ args: [String]) throws -> Int32 {
        guard let slug = positional(args).first else { throw PDError.precondition("Usage: pdctl env <slug>") }
        var reg = Registry.load(env)
        let ids = ProfileScanner.scan(env, registry: &reg)
        guard let i = ids.first(where: { $0.slug == slug }) else { throw PDError.notFound("No profile \(slug). Known: \(ids.map(\.slug).joined(separator: ", "))") }
        let r = EnvHelper.environment(for: i, catalog: Catalog.load(env), store: store)
        out(EnvHelper.shellText(r, identity: i).trimmingCharacters(in: .newlines))
        return 0
    }

    func shims(_ args: [String]) throws -> Int32 {
        let toolFlags = ["--codex", "--grok", "--antigravity"].filter { args.contains($0) }
        if toolFlags.count > 1 {
            err("Choose at most one of --codex, --grok, or --antigravity.")
            return 2
        }
        var reg = Registry.load(env)
        let ids = ProfileScanner.scan(env, registry: &reg)
        let tool: Identity.Tool = args.contains("--codex") ? .codex : (args.contains("--grok") ? .grok : (args.contains("--antigravity") ? .antigravity : .claude))
        switch positional(args).first {
        case "install":
            let done = try Launcher.installShims(ids, env: env, tool: tool)
            var s = AppSettings.load(env)
            if tool == .claude { s.shimsInstalled = true }
            else if tool == .codex { s.codexCommands = true }
            else if tool == .grok { s.grokCommands = true }
            try s.save(env)
            out(done.map { $0.replacingOccurrences(of: env.home.path, with: "~") }.joined(separator: "\n"))
            for i in ids where i.tool == tool && Launcher.shimState(i, env: env) == .foreign { out("Skipped \(Launcher.shimName(i)): a different file already has that name.") }
        case "remove":
            let r = Launcher.removeShims(env: env, tool: tool)
            var s = AppSettings.load(env)
            if tool == .claude { s.shimsInstalled = false }
            else if tool == .codex { s.codexCommands = false }
            else if tool == .grok { s.grokCommands = false }
            try s.save(env)
            out(r.isEmpty ? "No shims." : "Removed:\n" + r.joined(separator: "\n"))
        default:
            out(table([["COMMAND", "STATE"]] + ids.map { [Launcher.shimName($0), "\(Launcher.shimState($0, env: env))"] }))
        }
        return 0
    }

    func openCmd(_ args: [String]) throws -> Int32 {
        guard let slug = positional(args).first else { throw PDError.precondition("Usage: pdctl open <slug> [--cwd DIR]") }
        var reg = Registry.load(env)
        guard let i = ProfileScanner.scan(env, registry: &reg).first(where: { $0.slug == slug }) else { throw PDError.notFound("No profile \(slug)") }
        let cwd = values(args, "--cwd").first.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        try Launcher.open(i, cwd: cwd, env: env, terminalApp: AppSettings.load(env).terminalApp)
        out("Opened \(i.displayName) in \(AppSettings.load(env).terminalApp).")
        return 0
    }

    func doctor() -> Int32 {
        var problems = 0
        func check(_ ok: Bool, _ good: String, _ bad: String) { out((ok ? "ok    " : "FAIL  ") + (ok ? good : bad)); if !ok { problems += 1 } }
        check(env.claudePath != nil, "claude: \(env.claudePath?.path ?? "")", "claude not found (set its path in Settings)")
        if env.claudePath != nil { out("      version: \(runner.version() ?? "unknown")") }
        check((try? env.ensureAppDirs()) != nil, "app data: \(env.appSupport.path)", "can't create \(env.appSupport.path)")
        let s = machine()
        out("ok    \(s.identities.count) profiles: \(s.identities.map(\.slug).joined(separator: ", "))")
        let presentLogins = s.identities.filter { st in
            guard let status = s.status(st.slug) else { return false }
            return status.keychainItem || status.loginFile
        }.count
        out("      saved logins: \(presentLogins) present, \(s.identities.count - presentLogins) absent")
        out("      catalog: \(Catalog.load(env).map { "\($0.servers.count) servers" } ?? "none yet")")
        if let cat = Catalog.load(env) {
            let fp = SecretChanges.refresh(env, store: store)
            let stale = SecretChanges.staleSessions(identities: s.identities.map { ($0, s.status($0.slug)?.sessions ?? []) }, catalog: cat, fingerprints: fp)
            check(stale.isEmpty, "secrets: no session predates a variable change",
                  "secrets: \(stale.count) session(s) started before a variable they use changed: " +
                  stale.map { "pid \($0.session.pid) (\($0.identitySlug): \($0.variables.joined(separator: ", ")))" }.joined(separator: "; ") + " — restart them")
        }
        let unfinished = Journal(url: env.journalFile).unfinished()
        check(unfinished.isEmpty, "journal: no interrupted changes", "journal: \(unfinished.count) interrupted change(s) — run `pdctl reconcile`")
        // S4: does a launchctl variable reach claude started by a GUI app?
        var settings = AppSettings.load(env)
        let gui = s.sessions.filter { $0.bundleID != nil && $0.bundleID != "com.apple.Terminal" && $0.bundleID != "dev.local.profiledeck" }
        let spikeSet = (try? Subprocess.run("/bin/launchctl", ["getenv", "PD_SPIKE"], environment: ["PATH": "/usr/bin:/bin"], timeout: 5))?.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if let res = settings.s4Result {
            out("ok    S4 (launchctl variables reach GUI-launched claude): \(res)")
        } else if !spikeSet {
            out("      S4: not started (launchctl PD_SPIKE not set)")
        } else if gui.isEmpty {
            out("      S4: waiting — no Claude Code session started by a GUI app is running")
        } else if gui.contains(where: \.hasSpikeVar) {
            settings.s4Result = "pass"; try? settings.save(env)
            out("ok    S4: pass — \(gui.filter(\.hasSpikeVar).map(\.launcherName).joined(separator: ", ")) passed the variable to claude")
        } else {
            out("      S4: not yet seen — \(gui.count) GUI-started session(s) lack PD_SPIKE (they may predate it; restart the app and check again)")
        }
        out(problems == 0 ? "All good." : "\(problems) problem(s).")
        return problems == 0 ? 0 : 1
    }
}

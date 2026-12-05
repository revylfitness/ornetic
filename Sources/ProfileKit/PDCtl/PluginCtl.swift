import Foundation

/// `pdctl` plugin commands (plan §2.11). `main` routes here before `.live()` is built, so these never start a login
/// shell or save a scan. Read-only commands spawn nothing but `claude --version`.
public struct PluginCtl {
    public static let cantFindClaude = "Can't find claude. Open Ornetic once, or add claude to PATH."
    public static let noUndoText = "Can't be undone in Ornetic. Uninstalling in Claude can turn this plugin off and clear its shared options for every account using this settings file. Other folders may keep their installed copies."
    public static let demoScenarios = ["mixed", "split"]
    public static let demoCLIVersion = "2.1.332"
    public static let usage = """
    Plugin commands:
      pdctl plugins [--json]                       Plugins in each group of accounts that share settings
      pdctl plugins --demo [mixed|split] [--json]  The same, for demo data
      pdctl plugins check [--profile slug]...      Check marketplaces for plugin updates
      pdctl plugins resume [--yes]                 Resume plugin sync after it stopped
      pdctl plan plugins [--profile slug]... [--update] [--save]
      pdctl apply pp-… [--yes] [--profile slug]...
      pdctl show pp-…
      pdctl undo pp-…                              (plugin plans can't be undone)
    """

    public var env: PDEnvironment
    public var claude: (any ClaudeRunning)?
    public var cliVersion: () -> String?
    public var readWorld: (PDEnvironment) -> PluginWorld
    public var now: () -> Date
    public var lockDeadline: TimeInterval
    public var cache: FileDigestCache
    public var liveness: PluginLiveness
    public var out: (String) -> Void
    public var err: (String) -> Void
    public var stdinReader: () -> String?

    public init(env: PDEnvironment, claude: (any ClaudeRunning)?, cliVersion: (() -> String?)? = nil,
                readWorld: @escaping (PDEnvironment) -> PluginWorld = { PluginWorld.read($0) },
                now: @escaping () -> Date = Date.init, lockDeadline: TimeInterval = AppLock.userDeadline,
                cache: FileDigestCache = .shared, liveness: PluginLiveness = .system,
                out: @escaping (String) -> Void = { print($0) },
                err: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
                stdinReader: @escaping () -> String? = { readLine(strippingNewline: true) }) {
        self.env = env
        self.claude = claude
        self.cliVersion = cliVersion ?? { claude?.version() }
        self.readWorld = readWorld
        self.now = now
        self.lockDeadline = lockDeadline
        self.cache = cache
        self.liveness = liveness
        self.out = out
        self.err = err
        self.stdinReader = stdinReader
    }

    // MARK: Routing

    static let otherValuedFlags: Set<String> = ["--profile", "--exclude", "--cwd", "--support"]

    /// Whether `args` (after `pdctl`) is a plugin command: `plugins …`, `plan plugins …`, or `apply`/`show`/`undo`
    /// with a `pp-` plan ID.
    public static func handles(_ args: [String]) -> Bool {
        guard let cmd = args.first else { return false }
        let first = firstPositional(Array(args.dropFirst()))
        switch cmd {
        case "plugins": return true
        case "plan": return first == "plugins"
        case "apply", "show", "undo": return first?.hasPrefix(PluginPlan.idPrefix) ?? false
        default: return false
        }
    }

    static func firstPositional(_ args: [String]) -> String? {
        var i = 0
        while i < args.count {
            if otherValuedFlags.contains(args[i]) { i += 2; continue }
            if args[i].hasPrefix("-") { i += 1; continue }
            return args[i]
        }
        return nil
    }

    /// The real machine, without a login shell or saved scan: `claude` from Ornetic's cached path or `PATH`.
    public static func runLive(_ args: [String], home: URL = URL(fileURLWithPath: NSHomeDirectory()), appSupport: URL? = nil,
                               processPATH: String? = ProcessInfo.processInfo.environment["PATH"],
                               out: @escaping (String) -> Void = { print($0) },
                               err: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
                               stdinReader: @escaping () -> String? = { readLine(strippingNewline: true) }) -> Int32 {
        if args.first == "plugins", args.contains("--demo") {
            let demoEnv = PDEnvironment(home: FileManager.default.temporaryDirectory)
            return PluginCtl(env: demoEnv, claude: nil, out: out, err: err, stdinReader: stdinReader).run(args)
        }
        let env = PDEnvironment.liveNoScan(home: home, appSupport: appSupport, processPATH: processPATH)
        let claude: (any ClaudeRunning)? = env.claudePath != nil ? ClaudeCLI(env: env) : nil
        return PluginCtl(env: env, claude: claude, out: out, err: err, stdinReader: stdinReader).run(args)
    }

    // MARK: Parsing

    struct UsageError: Error {
        var message: String
        init(_ message: String) { self.message = message }
    }

    struct Parsed {
        var flags: Set<String> = []
        var values: [String: [String]] = [:]
        var positionals: [String] = []
        var profiles: [String] { values["--profile"] ?? [] }
        var used: Set<String> { flags.union(values.keys) }
    }

    /// Valued flags take the next token, so they're read before positionals. Unknown flags and missing values are
    /// usage errors.
    static func parse(_ args: [String], bools: Set<String>, valued: Set<String> = []) throws -> Parsed {
        var p = Parsed()
        var i = 0
        while i < args.count {
            let a = args[i]
            if valued.contains(a) {
                guard i + 1 < args.count, !args[i + 1].hasPrefix("-"), !args[i + 1].isEmpty else { throw UsageError("\(a) needs a value.") }
                p.values[a, default: []].append(args[i + 1])
                i += 2
            } else if bools.contains(a) {
                p.flags.insert(a)
                i += 1
            } else if a.hasPrefix("-") {
                throw UsageError("Unknown option \(a).")
            } else {
                p.positionals.append(a)
                i += 1
            }
        }
        return p
    }

    static func only(_ p: Parsed, _ allowed: Set<String>, _ command: String) throws {
        if let bad = p.used.subtracting(allowed).sorted().first { throw UsageError("\(bad) doesn't apply to pdctl \(command).") }
    }

    // MARK: Run

    public func run(_ args: [String]) -> Int32 {
        do {
            guard let cmd = args.first else { throw UsageError("Missing command.") }
            let rest = Array(args.dropFirst())
            switch cmd {
            case "plugins": return try plugins(rest)
            case "plan": return try planPlugins(rest)
            case "apply": return try apply(rest)
            case "show": return try show(rest)
            case "undo": return try undo(rest)
            default: throw UsageError("Unknown command \(cmd).")
            }
        } catch let e as UsageError {
            err(e.message)
            err(Self.usage)
            return 2
        } catch {
            err("Error: \(error.localizedDescription)")
            return 1
        }
    }

    func plugins(_ rest: [String]) throws -> Int32 {
        let p = try Self.parse(rest, bools: ["--json", "--demo", "--yes"], valued: ["--profile"])
        if p.flags.contains("--demo") {
            try Self.only(p, ["--demo", "--json"], "plugins --demo")
            guard p.positionals.count <= 1 else { throw UsageError("pdctl plugins --demo takes one scenario.") }
            return demo(p.positionals.first ?? "mixed", json: p.flags.contains("--json"))
        }
        switch p.positionals.first {
        case nil:
            try Self.only(p, ["--json"], "plugins")
            guard claude != nil else { err(Self.cantFindClaude); return 1 }
            return report(version: cliVersion(), json: p.flags.contains("--json"))
        case "check"?:
            try Self.only(p, ["--profile"], "plugins check")
            guard p.positionals.count == 1 else { throw UsageError("Unexpected \(p.positionals[1]).") }
            return try check(profiles: p.profiles)
        case "resume"?:
            try Self.only(p, ["--yes"], "plugins resume")
            guard p.positionals.count == 1 else { throw UsageError("Unexpected \(p.positionals[1]).") }
            return resume(yes: p.flags.contains("--yes"))
        case let x?:
            throw UsageError("Unknown plugins command \(x).")
        }
    }

    // MARK: Shared helpers

    /// Member keys for the selected profiles; nil when none were named. Unknown slugs and empty selections are usage
    /// errors.
    func select(_ world: PluginWorld, _ slugs: [String]) throws -> Set<String>? {
        guard !slugs.isEmpty else { return nil }
        var keys = Set<String>()
        for s in slugs {
            if let m = world.groups.flatMap(\.members).first(where: { $0.accounts.contains { $0.slug == s } }) {
                keys.insert(m.key)
            } else if !world.unreadableAccounts.contains(where: { $0.account.slug == s }) {
                throw UsageError("Unknown profile \(s).")
            }
        }
        if keys.isEmpty { throw UsageError("None of those profiles can be read, so nothing is selected.") }
        return keys
    }

    public static func memberNames(_ world: PluginWorld) -> [String: String] {
        var n: [String: String] = [:]
        for g in world.groups { for m in g.members { n[m.key] = m.name } }
        return n
    }

    public static func name(_ key: String, _ names: [String: String]) -> String {
        names[key] ?? "a folder Ornetic can't see now (\(PluginMember.id(forKey: key)))"
    }

    public static func tilde(_ path: String, _ world: PluginWorld) -> String {
        URL(fileURLWithPath: path).tildePath(home: world.home)
    }

    public static func version(_ r: PluginRecord?) -> String? {
        r?.version ?? r?.gitCommitSha.map { String($0.prefix(12)) }
    }

    public static func version(_ i: ProofNode.Installed?) -> String? {
        i?.version ?? i?.commit.map { String($0.prefix(12)) }
    }

    public static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

    func confirm(_ question: String) -> Bool {
        out("\(question) [y/N]")
        let a = (stdinReader() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return a == "y" || a == "yes"
    }

    var waitingNote: () -> Void {
        { [err] in err("Waiting for another plugin change to finish…") }
    }

    // MARK: plugins [--json]

    func report(version: String?, json: Bool) -> Int32 {
        let world = readWorld(env)
        let history = PluginHistory.load(env)
        let prefs = PluginPrefs.load(env)
        let drift = PluginDrift.compute(world, context: .current(prefs: prefs, history: history, cliVersion: version), cache: cache)
        let plans = PluginPlan.all(env)
        if json {
            out(envelope(drift, world: world, version: version, prefs: prefs, history: history, plans: plans).prettyString)
        } else {
            text(drift, world: world, version: version, prefs: prefs, history: history, plans: plans)
        }
        return history == nil ? 1 : 0
    }

    public static func headline(_ s: PairState) -> String {
        let installed = version(s.record).map { "Installed \($0)." } ?? "Installed (version unknown)."
        switch s.headline {
        case .ok:
            return installed
        case .missing:
            return "Not installed." + (s.installTarget.map { " Install puts \($0) there." } ?? "")
        case .needsSetup(let keys):
            return installed + " Needs setup: \(keys.joined(separator: ", "))."
        case .unresolved:
            return "Ornetic can't tell what an earlier run of \(s.plugin.name) did. Check it in Claude, then resume plugin sync."
        case .syncOff:
            return "Sync is off for this folder." + (s.record != nil ? " " + installed : "")
        case .blocked(let r):
            return (s.record != nil ? installed + " " : "") + r.message(for: s.plugin)
        }
    }

    public static func details(_ s: PairState) -> [String] {
        var l: [String] = []
        if let u = s.update { l.append(u.text(for: s.plugin)) }
        for label in s.labels { l.append(label.text + ".") }
        if !s.sameVersionDifferentCommit.isEmpty {
            l.append("Same version as \(s.sameVersionDifferentCommit.joined(separator: ", ")), but a different commit.")
        }
        return l
    }

    func notes(version: String?, prefs: PluginPrefs.Load, history: PluginHistory?) -> [String] {
        var n: [String] = []
        if history == nil { n.append(PluginJournal.damagedMessage) }
        if history?.isHalted == true { n.append(PluginJournal.haltedMessage) }
        if prefs.prefs == nil { n.append(PluginPrefs.unreadableMessage) }
        if !PluginCLI.isSupported(version) { n.append(PluginCLI.tooOldMessage) }
        return n
    }

    public func haltLine(_ h: PluginHistory.Halt, _ names: [String: String]) -> String {
        let what = h.plugin?.description ?? h.marketplace.map { "marketplace \($0)" } ?? "plugins"
        return "\(Self.name(h.memberKey, names)): \(what), \(Self.iso(h.at))"
    }

    func text(_ drift: PluginDriftReport, world: PluginWorld, version: String?, prefs: PluginPrefs.Load,
              history: PluginHistory?, plans: [PluginPlan]) {
        let names = Self.memberNames(world)
        out("Claude Code \(version ?? "(version unknown)")")
        for n in notes(version: version, prefs: prefs, history: history) { out(n) }
        for h in history?.halting ?? [] { out("  " + haltLine(h, names)) }
        if drift.groups.isEmpty { out("No Claude accounts found.") }
        for g in drift.groups {
            out("")
            out("Settings: \(Self.tilde(g.group.settingsPath, world))" + (g.settingsReadable ? "" : " (can't be read)"))
            for m in g.members {
                out("  \(m.member.name) (\(m.member.accounts.map(\.slug).joined(separator: ", ")))" + (m.syncOff ? ": sync off" : ""))
                if let b = m.actionBlock, let p = g.plugins.first { out("    " + b.message(for: p)) }
            }
            if g.plugins.isEmpty { out("  No plugins are turned on in these settings.") }
            for p in g.plugins {
                out("  \(p)")
                for m in g.members {
                    guard let s = m.pair(p) else { continue }
                    out("    \(m.member.name): \(Self.headline(s))")
                    for d in Self.details(s) { out("      \(d)") }
                }
            }
            for n in g.marketplaceNotes { out("  " + n.text) }
            for m in g.members where !m.extra.isEmpty {
                out("  \(m.member.name) also has, not turned on in these settings: \(m.extra.map(\.description).joined(separator: ", "))")
            }
        }
        if !drift.unreadableAccounts.isEmpty { out("") }
        for u in drift.unreadableAccounts { out("Can't read \(u.account.label): \(u.reason)") }
        if !plans.isEmpty {
            out("")
            out("Plugin plans:")
            for plan in plans {
                out("  \(plan.id)  \(history.map { $0.status(plan, now: now()).rawValue } ?? "unknown")  \(Self.summary(plan))")
            }
        }
    }

    public static func summary(_ plan: PluginPlan) -> String {
        let i = plan.steps.filter { $0.kind == .install }.count
        let u = plan.steps.count - i
        var parts: [String] = []
        if i > 0 { parts.append("\(i) install\(i == 1 ? "" : "s")") }
        if u > 0 { parts.append("\(u) update\(u == 1 ? "" : "s")") }
        return parts.isEmpty ? "no steps" : parts.joined(separator: ", ")
    }

    // MARK: JSON

    static func str(_ s: String?) -> JSONValue { s.map(JSONValue.string) ?? .null }

    func envelope(_ drift: PluginDriftReport, world: PluginWorld, version: String?, prefs: PluginPrefs.Load,
                  history: PluginHistory?, plans: [PluginPlan]) -> JSONValue {
        var o: [String: JSONValue] = [
            "v": .int(1),
            "cliVersion": Self.str(version),
            "cliSupported": .bool(PluginCLI.isSupported(version)),
            "historyDamaged": .bool(history == nil),
            "prefsReadable": .bool(prefs.prefs != nil),
            "halted": .bool(history?.isHalted ?? false),
        ]
        o["halts"] = .array((history?.halting ?? []).map { h in
            .object(["memberId": .string(PluginMember.id(forKey: h.memberKey)), "plugin": Self.str(h.plugin?.description),
                     "marketplace": Self.str(h.marketplace), "reason": Self.str(h.reason), "at": .string(Self.iso(h.at))])
        })
        o["groups"] = .array(drift.groups.map { g in
            .object([
                "id": .string(g.group.id),
                "settingsPath": .string(Self.tilde(g.group.settingsPath, world)),
                "settingsReadable": .bool(g.settingsReadable),
                "members": .array(g.members.map { m in
                    .object(["id": .string(m.member.id), "name": .string(m.member.name),
                             "accounts": .array(m.member.accounts.map { .string($0.slug) }),
                             "syncOff": .bool(m.syncOff), "block": Self.str(m.actionBlock?.code),
                             "extra": .array(m.extra.map { .string($0.description) })])
                }),
                "plugins": .array(g.plugins.map { p in
                    .object(["id": .string(p.description),
                             "members": .array(g.members.compactMap { m in m.pair(p).map { Self.pairJSON(m, $0) } })])
                }),
                "marketplaceNotes": .array(g.marketplaceNotes.map { .string($0.text) }),
            ])
        })
        o["plans"] = .array(plans.map { plan in
            .object([
                "id": .string(plan.id),
                "status": Self.str(history?.status(plan, now: now()).rawValue),
                "origin": .string(plan.origin.rawValue),
                "groupId": .string(plan.groupId),
                "createdAt": .string(Self.iso(plan.createdAt)),
                "steps": .array(plan.steps.map { s in
                    .object(["stepId": .string(s.stepId), "kind": .string(s.kind.rawValue), "plugin": .string(s.plugin.description),
                             "member": .string(PluginMember.id(forKey: s.memberKey)),
                             "target": .string(s.proof.rootNode.target.description),
                             "state": Self.str(history?.stepState(plan.id, s.stepId).rawValue)])
                }),
            ])
        })
        o["unreadableAccounts"] = .array(drift.unreadableAccounts.map { .object(["slug": .string($0.account.slug), "reason": .string($0.reason)]) })
        return .object(o)
    }

    static func pairJSON(_ m: MemberDrift, _ s: PairState) -> JSONValue {
        var o: [String: JSONValue] = [
            "member": .string(m.member.id),
            "headline": .string(s.headline.code),
            "message": .string(headline(s)),
            "version": str(s.record?.version),
            "commit": str(s.record?.gitCommitSha),
            "installTarget": str(s.installTarget?.description),
            "labels": .array(s.labels.map { .string($0.text) }),
            "sameVersionDifferentCommit": .array(s.sameVersionDifferentCommit.map(JSONValue.string)),
        ]
        if case .blocked(let r) = s.headline { o["reason"] = .string(r.code) }
        if case .needsSetup(let keys) = s.headline { o["needsSetup"] = .array(keys.map(JSONValue.string)) } else { o["needsSetup"] = .array([]) }
        if let u = s.update {
            var uo: [String: JSONValue] = ["code": .string(u.code), "text": .string(u.text(for: s.plugin))]
            if case .updateAvailable(let t, let proven) = u { uo["target"] = .string(t.description); uo["proven"] = .bool(proven) }
            o["update"] = .object(uo)
        } else {
            o["update"] = .null
        }
        return .object(o)
    }

    // MARK: plan plugins

    /// The lines that describe one step: what it does, new dependencies and list changes.
    public static func describe(_ s: PluginPlan.Step, member: String, unproven: Bool = false) -> [String] {
        let target = s.proof.rootNode.target
        var lines: [String]
        switch s.kind {
        case .install:
            lines = ["Install \(s.plugin) in \(member) → \(target)"]
        case .update:
            let from = version(s.proof.rootNode.state.installed) ?? "unknown"
            lines = ["Update \(s.plugin) in \(member): \(from) → \(target)" + (unproven ? ". Ornetic can't tell which is newer." : "")]
        }
        for d in s.proof.newDependencies {
            lines.append("    Also installs \(d) → \(s.proof.node(d).map { "\($0.target)" } ?? "unknown")")
        }
        if let c = PluginStepBuilder.consentText(s) { lines.append("    List change: \(c)") }
        return lines
    }

    func planPlugins(_ rest: [String]) throws -> Int32 {
        let p = try Self.parse(rest, bools: ["--update", "--save"], valued: ["--profile"])
        guard p.positionals.first == "plugins" else { throw UsageError("Usage: pdctl plan plugins [--profile slug]... [--update] [--save]") }
        guard p.positionals.count == 1 else { throw UsageError("Unexpected \(p.positionals[1]).") }
        let updates = p.flags.contains("--update"), save = p.flags.contains("--save")
        let world = readWorld(env)
        let selected = try select(world, p.profiles)
        guard claude != nil else { err(Self.cantFindClaude); return 1 }
        let version = cliVersion()
        guard let history = PluginHistory.load(env) else { err(PluginJournal.damagedMessage); return 1 }
        let prefs = PluginPrefs.load(env)
        guard prefs.prefs != nil else { err(PluginPrefs.unreadableMessage); return 1 }
        guard PluginCLI.isSupported(version) else { err(PluginCLI.tooOldMessage); return 1 }
        if history.isHalted { out(PluginJournal.haltedMessage) }

        let drift = PluginDrift.compute(world, context: .current(prefs: prefs, history: history, cliVersion: version), cache: cache)
        // Without --save nothing is written: an existing key, or a throwaway one for this preview.
        guard let key = PluginFingerprintKey.load(env, create: save) ?? (save ? nil : Self.randomKey()) else {
            err("Ornetic couldn't create its settings fingerprint key.")
            return 1
        }
        var plans: [PluginPlan] = []
        for d in PluginDrafts.build(drift, updates: updates, members: selected, key: key, cache: cache) {
            out("")
            out("Settings: \(Self.tilde(d.group.settingsPath, world))")
            for item in d.items {
                switch item {
                case .step(let s, let lines):
                    out("  \(s.stepId)  " + lines[0])
                    for l in lines.dropFirst() { out("      " + l) }
                case .skipped(let l):
                    out("  " + l)
                }
            }
            if let plan = d.plan(now: now()) { plans.append(plan) }
        }
        out("")
        guard !plans.isEmpty else {
            out(updates ? "Nothing to install or update." : "Nothing to install.")
            return 0
        }
        out(Self.noUndoText)
        if save {
            for plan in plans {
                try plan.save(env)
                out("Saved plan \(plan.id) (steps \(plan.steps.map(\.stepId).joined(separator: ", "))). Run: pdctl apply \(plan.id)")
            }
        } else {
            out("Nothing was saved. Run again with --save to save this plan.")
        }
        return 0
    }

    public static func randomKey() -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }

    // MARK: apply

    func apply(_ rest: [String]) throws -> Int32 {
        let p = try Self.parse(rest, bools: ["--yes"], valued: ["--profile"])
        guard p.positionals.count == 1, PluginPlan.isID(p.positionals[0]) else { throw UsageError("Usage: pdctl apply pp-… [--yes] [--profile slug]...") }
        let planId = p.positionals[0]
        let world = readWorld(env)
        let selected = try select(world, p.profiles)
        guard let plan = try? PluginPlan.load(env, planId) else { err("No plugin plan \(planId)."); return 1 }
        let chosen = plan.steps.filter { selected?.contains($0.memberKey) ?? true }
        if chosen.isEmpty { throw UsageError("Plan \(planId) has no steps for those profiles.") }
        guard let claude else { err(Self.cantFindClaude); return 1 }
        guard let history = PluginHistory.load(env) else { err(PluginJournal.damagedMessage); return 1 }
        let names = Self.memberNames(world)
        let chosenIds = Set(chosen.map(\.stepId))
        let runnable = chosen.filter { history.stepState(plan.id, $0.stepId).isRunnable }

        out("Plan \(plan.id) for \(Self.tilde(plan.settingsPath, world)):")
        for s in plan.steps {
            let d = Self.describe(s, member: Self.name(s.memberKey, names))
            let note: String
            if !chosenIds.contains(s.stepId) { note = "not run (not selected)" }
            else if runnable.contains(where: { $0.stepId == s.stepId }) { note = "to run" }
            else { note = history.stepState(plan.id, s.stepId).rawValue }
            out("  \(s.stepId)  \(d[0])  [\(note)]")
            for l in d.dropFirst() { out("      " + l) }
        }
        guard !runnable.isEmpty else {
            out("Nothing to run.")
            return chosen.allSatisfy { history.stepState(plan.id, $0.stepId) == .finished } ? 0 : 1
        }
        out(Self.noUndoText)
        if !p.flags.contains("--yes") {
            let n = runnable.count
            guard confirm("Run \(n) step\(n == 1 ? "" : "s")?") else { out("Cancelled."); return 1 }
        }
        let runner = PluginPlanRunner(env: env, claude: claude, cliVersion: cliVersion(), readWorld: readWorld, cache: cache,
                                      now: now, lockDeadline: lockDeadline)
        let report = runner.apply(planId: plan.id, stepIds: runnable.map(\.stepId), waiting: waitingNote) { [out] r in
            out("  \(r.stepId)  \(r.plugin) in \(Self.name(r.memberKey, names)): \(r.message)")
            if let d = r.liveDetail { out("      Claude said: \(d)") }
        }
        for n in report.recoveryNotes { out(n) }
        if let e = report.error { err(e) }
        if report.halted { err(PluginJournal.haltedMessage) }
        for s in plan.steps where !chosenIds.contains(s.stepId) { out("  \(s.stepId)  not run (not selected)") }
        guard let after = PluginHistory.load(env) else { err(PluginJournal.damagedMessage); return 1 }
        let ok = report.error == nil && chosen.allSatisfy { after.stepState(plan.id, $0.stepId) == .finished }
        return ok ? 0 : 1
    }

    // MARK: plugins check

    func check(profiles: [String]) throws -> Int32 {
        let world = readWorld(env)
        let selected = try select(world, profiles)
        guard let claude else { err(Self.cantFindClaude); return 1 }
        let version = cliVersion()
        guard let history = PluginHistory.load(env) else { err(PluginJournal.damagedMessage); return 1 }
        let prefsLoad = PluginPrefs.load(env)
        guard let prefs = prefsLoad.prefs else { err(PluginPrefs.unreadableMessage); return 1 }
        guard !history.isHalted else { err(PluginJournal.haltedMessage); return 1 }
        guard PluginCLI.isSupported(version) else { err(PluginCLI.tooOldMessage); return 1 }

        var ok = true
        var attempted = 0
        for e in PluginCheckTargets.list(world, prefs: prefs, members: selected) {
            switch e {
            case .skipped(let m, let mk, let reason):
                out(mk.map { "\(m.name), \($0): skipped, \(reason)" } ?? "\(m.name): skipped, \(reason)")
                if selected != nil { ok = false }
            case .check(let m, let mk):
                attempted += 1
                let r = PluginChecks.run(env, claude: claude, cliVersion: version, memberKey: m.key, marketplace: mk,
                                         readWorld: readWorld, now: now, deadline: lockDeadline, waiting: waitingNote,
                                         liveness: liveness)
                out("\(m.name), \(mk): " + Self.checkText(r))
                if r.status != .ok { ok = false }
                if r.status == .unexpected { return 1 }
            }
        }
        if attempted == 0 && ok { out("Nothing to check.") }
        return ok ? 0 : 1
    }

    public static func checkText(_ r: PluginChecks.Report) -> String {
        switch r.status {
        case .ok?:
            if let a = r.revisionAfter, a != r.revisionBefore { return "Checked. The marketplace has changes." }
            return "Checked. No changes."
        case .failed?: return "Couldn't check" + (r.code.map { " (\($0))." } ?? ".")
        case .unexpected?: return PluginChecks.unexpectedMessage
        case nil: return r.error ?? "Couldn't check."
        }
    }

    // MARK: plugins resume

    func resume(yes: Bool) -> Int32 {
        guard let history = PluginHistory.load(env) else { err(PluginJournal.damagedMessage); return 1 }
        guard history.isHalted else { out("Plugin sync isn't stopped."); return 0 }
        let names = Self.memberNames(readWorld(env))
        out(PluginJournal.haltedMessage)
        for h in history.halting { out("  " + haltLine(h, names)) }
        if !yes { guard confirm("Have you checked these in Claude? Resume plugin sync?") else { out("Cancelled."); return 1 } }
        if let e = PluginRecovery.clearHalt(env, now: now, deadline: lockDeadline, waiting: waitingNote) {
            err(e)
            return 1
        }
        out("Plugin sync resumed.")
        return 0
    }

    // MARK: show, undo

    func show(_ rest: [String]) throws -> Int32 {
        let p = try Self.parse(rest, bools: [])
        guard p.positionals.count == 1, PluginPlan.isID(p.positionals[0]) else { throw UsageError("Usage: pdctl show pp-…") }
        let planId = p.positionals[0]
        guard let plan = try? PluginPlan.load(env, planId) else { err("No plugin plan \(planId)."); return 1 }
        let history = PluginHistory.load(env)
        let world = readWorld(env)
        let names = Self.memberNames(world)
        out("\(plan.id)  \(history.map { $0.status(plan, now: now()).rawValue } ?? "unknown")  \(Self.summary(plan))")
        out("Settings: \(Self.tilde(plan.settingsPath, world))")
        out("Made \(Self.iso(plan.createdAt)) (\(plan.origin.rawValue))")
        for s in plan.steps {
            let d = Self.describe(s, member: Self.name(s.memberKey, names))
            out("  \(s.stepId)  \(d[0])  [\(history?.stepState(plan.id, s.stepId).rawValue ?? "unknown")]")
            for l in d.dropFirst() { out("      " + l) }
            if let r = history?.lastResult(plan.id, s.stepId) {
                out("      " + PluginStepText.text(r.status, reason: r.reason, kind: s.kind, plugin: s.plugin))
            }
        }
        guard history != nil else { err(PluginJournal.damagedMessage); return 1 }
        return 0
    }

    func undo(_ rest: [String]) throws -> Int32 {
        let p = try Self.parse(rest, bools: ["--apply", "--yes"])
        guard p.positionals.count == 1, PluginPlan.isID(p.positionals[0]) else { throw UsageError("Usage: pdctl undo pp-…") }
        err(Self.noUndoText)
        return 1
    }

    // MARK: Demo

    func demo(_ scenario: String, json: Bool) -> Int32 {
        guard Self.demoScenarios.contains(scenario) else {
            err("Unknown demo \(scenario). Try: \(Self.demoScenarios.joined(separator: ", ")).")
            return 2
        }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("ornetic-plugins-demo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            let fx = try Self.demoFixture(scenario, home: URL(fileURLWithPath: try FileOps.strictRealPath(tmp)))
            let ctl = PluginCtl(env: fx.env, claude: nil, cliVersion: { Self.demoCLIVersion }, readWorld: { _ in fx.world() },
                                now: now, cache: FileDigestCache(), liveness: liveness, out: out, err: err, stdinReader: stdinReader)
            return ctl.report(version: Self.demoCLIVersion, json: json)
        } catch {
            err("Couldn't build the demo: \(error.localizedDescription)")
            return 1
        }
    }

    /// Three accounts. "mixed": one shared settings file; review is everywhere, lint is current in Default, behind in 2
    /// and missing in 3. "split": the same, but 3 has its own settings file.
    static func demoFixture(_ scenario: String, home: URL) throws -> PluginFixture {
        let fx = try PluginFixture(home: home)
        let names: [String?] = [nil, "2", "3"]
        let acme = PluginFixture.github("acme/tools")
        let enabled: [String: JSONValue] = ["review@acme": .bool(true), "lint@acme": .bool(true)]
        let declared: [String: JSONValue] = ["acme": PluginFixture.declaration(acme)]
        try fx.addAccount(nil)
        try fx.addAccount("2")
        try fx.addAccount("3", settings: scenario == "split" ? .own : .shared)
        try fx.setSettings(enabled: enabled, declared: declared)
        if scenario == "split" { try fx.setSettings(enabled: enabled, declared: declared, at: fx.settingsFile("3")) }
        try fx.addMarketplace("acme", source: acme, plugins: [.init("review", version: "1.2.0"), .init("lint", version: "2.0.0")], to: names)
        for n in names { try fx.install("review@acme", in: n, version: "1.2.0") }
        try fx.install("lint@acme", in: nil, version: "2.0.0")
        try fx.install("lint@acme", in: "2", version: "1.4.0")
        return fx
    }
}

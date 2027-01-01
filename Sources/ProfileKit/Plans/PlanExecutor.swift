import Foundation

public struct OpResult: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable { case done, failed, skipped }
    public var opId: String
    public var identitySlug: String
    public var summary: String
    public var status: Status
    public var message: String?
    public var id: String { opId }
}

public struct ApplyReport: Sendable, Equatable {
    public var planId: String
    public var results: [OpResult]
    public var backups: [String: String]
    /// Set when the plan couldn't start (for example the server list couldn't be saved).
    public var error: String? = nil
    public var ok: Bool { error == nil && results.allSatisfy { $0.status == .done } }
    public var failures: [OpResult] { results.filter { $0.status == .failed } }
}

/// Runs plans one identity at a time, with a write-ahead journal, backups and read-back checks (§6.5).
public final class PlanExecutor: @unchecked Sendable {
    let env: PDEnvironment
    let runner: ClaudeRunning
    let journal: Journal
    let identities: [String: Identity]

    public init(env: PDEnvironment, runner: ClaudeRunning, identities: [Identity], journal: Journal? = nil) {
        self.env = env
        self.runner = runner
        self.identities = Dictionary(identities.map { ($0.slug, $0) }, uniquingKeysWith: { a, _ in a })
        self.journal = journal ?? Journal(url: env.journalFile)
        self.codexCheck = CodexCheck(env: env)
        self.grokCheck = GrokCheck(env: env)
    }

    /// Overrides the backend choice (tests: hooks and pretend owners on a Codex or Grok backend).
    var makeBackend: ((Identity) -> ConfigBackend)?

    /// How Codex's own builds check a server table before it's written. Tests use a recording fake.
    public var codexCheck: CodexChecking

    /// How Grok Build checks a server table before it's written. Tests use a recording fake.
    public var grokCheck: GrokChecking

    /// The backend that reads and writes this account's servers: `.claude.json` through Claude, Codex's or
    /// Grok Build's `config.toml`, or Antigravity's `mcp_config.json`.
    func backend(for identity: Identity) -> ConfigBackend {
        if let b = makeBackend?(identity) { return b }
        switch identity.tool {
        case .claude: return ClaudeBackend(env: env, runner: runner, identity: identity)
        case .codex: return CodexBackend(env: env, check: codexCheck, identity: identity)
        case .grok: return GrokBackend(env: env, check: grokCheck, identity: identity)
        case .antigravity: return AntigravityBackend(env: env, identity: identity)
        }
    }

    /// Old builds made plans with plugin steps. They never run now: plugins go through plugin plans.
    public static let pluginRefusal = "Plugin changes now use plugin plans."
    /// A step ran but its history line couldn't be written, so nothing else runs.
    public static let recordFailure = "Couldn't record the change"

    struct RecordFailure: LocalizedError {
        var errorDescription: String? { PlanExecutor.recordFailure }
    }

    /// Every included op marked failed with `message`, and the plan left as it was.
    static func refusal(_ plan: ChangePlan, _ message: String) -> ApplyReport {
        ApplyReport(planId: plan.id, results: plan.includedOps.map {
            OpResult(opId: $0.id, identitySlug: $0.identitySlug, summary: $0.summary, status: .failed, message: message)
        }, backups: [:], error: message)
    }

    /// Applies a plan. With `newCatalog`, the server list is saved first (its before/after copies go in the
    /// plan's backup folder) so one undo puts back both the list and the files.
    ///
    /// Waits up to 240 s for another change to finish (`progress` says so), then gives up without changing anything.
    @discardableResult
    public func apply(_ plan: inout ChangePlan, onlyIdentities: Set<String>? = nil, newCatalog: Catalog? = nil,
                      progress: (@Sendable (String) -> Void)? = nil) -> ApplyReport {
        // The whole plan is checked before anything happens, including the lock.
        if plan.ops.contains(where: { $0.kind.isPlugin }) { return Self.refusal(plan, Self.pluginRefusal) }
        try? env.ensureAppDirs()
        let acquired = AppLock.acquire(env, deadline: AppLock.userDeadline, waiting: { progress?(AppLock.waitingMessage) })
        guard let lock = acquired.lock else { return Self.refusal(plan, AppLock.message(acquired) ?? AppLock.busyMessage) }
        defer { lock.release() }
        return applyLocked(&plan, onlyIdentities: onlyIdentities, newCatalog: newCatalog, progress: progress)
    }

    /// `apply` with the lock already held by the caller.
    func applyLocked(_ plan: inout ChangePlan, onlyIdentities: Set<String>?, newCatalog: Catalog?,
                     progress: (@Sendable (String) -> Void)?) -> ApplyReport {
        // Another app or pdctl may have applied it while this one waited for the lock.
        if let saved = try? ChangePlan.load(env, id: plan.id), [.applied, .discarded, .replaced].contains(saved.status) {
            return Self.refusal(plan, "This change is already \(saved.status.rawValue).")
        }
        do { try journal.checkReadable() } catch { return Self.refusal(plan, error.localizedDescription) }
        var results: [OpResult] = []
        var backups: [String: String] = [:]
        do {
            if let from = plan.restoresCatalogOf { try restoreCatalog(of: from, plan: &plan) }
            if let newCatalog { try saveCatalog(newCatalog, plan: &plan) }
        } catch {
            results = plan.includedOps.map { OpResult(opId: $0.id, identitySlug: $0.identitySlug, summary: $0.summary, status: .failed, message: error.localizedDescription) }
            plan.status = .failed
            plan.appliedAt = Date()
            plan.appliedMillis = Clock.millis()
            try? plan.save(env)
            return ApplyReport(planId: plan.id, results: results, backups: [:], error: error.localizedDescription)
        }
        let ops = plan.includedOps.filter { onlyIdentities?.contains($0.identitySlug) ?? true }
        var order: [String] = []
        for op in ops where !order.contains(op.identitySlug) { order.append(op.identitySlug) }

        /// Set when a history line couldn't be written: every later op, in every account, is skipped.
        var halted: String?
        for slug in order {
            let idOps = ops.filter { $0.identitySlug == slug }
            if let why = halted {
                results += idOps.map { OpResult(opId: $0.id, identitySlug: slug, summary: $0.summary, status: .skipped, message: "Skipped after an earlier error: \(why)") }
                continue
            }
            guard let identity = identities[slug] else {
                results += idOps.map { OpResult(opId: $0.id, identitySlug: slug, summary: $0.summary, status: .failed, message: "Profile \(slug) not found") }
                continue
            }
            progress?("Applying to \(identity.displayName)…")
            let backend = backend(for: identity)
            // Preconditions + backup before any MCP change.
            if idOps.contains(where: { $0.kind.isMCP && $0.kind != .track && $0.kind != .untrack }) {
                do {
                    if let b = try backend.prepare(planId: plan.id) { backups[slug] = b.path }
                } catch {
                    results += idOps.map { OpResult(opId: $0.id, identitySlug: slug, summary: $0.summary, status: .failed, message: error.localizedDescription) }
                    continue
                }
            }
            var stopped: String?
            for op in idOps {
                if let why = stopped ?? halted {
                    results.append(OpResult(opId: op.id, identitySlug: slug, summary: op.summary, status: .skipped, message: "Skipped after an earlier error: \(why)"))
                    continue
                }
                do {
                    let note = try execute(op, backend: backend, planId: plan.id, backup: backups[slug].map { URL(fileURLWithPath: $0) })
                    results.append(OpResult(opId: op.id, identitySlug: slug, summary: op.summary, status: .done, message: note))
                } catch {
                    let msg = error.localizedDescription
                    results.append(OpResult(opId: op.id, identitySlug: slug, summary: op.summary, status: .failed, message: msg))
                    stopped = msg
                    if error is RecordFailure { halted = msg }
                }
            }
        }
        let done = results.filter { $0.status == .done }.count
        plan.status = done == results.count ? .applied : (done == 0 && plan.catalogChange == nil ? .failed : .partial)
        plan.appliedAt = Date()
        plan.appliedMillis = Clock.millis()
        var report = ApplyReport(planId: plan.id, results: results, backups: backups)
        do { try plan.save(env) } catch { report.error = Self.recordFailure }
        if let halted, report.error == nil { report.error = halted }
        return report
    }

    // MARK: One op

    /// Runs one op. Returns a note worth showing next to it, if the backend had one.
    @discardableResult
    func execute(_ op: PlanOp, backend: ConfigBackend, planId: String, backup: URL? = nil) throws -> String? {
        let identity = backend.identity
        try Self.checkAllowed(op, identity)
        let pre = op.kind.isMCP ? backend.read() : .missing
        var state = ManagedState.load(env, slug: identity.slug)
        let entryId = Catalog.newID()
        /// Set by steps that only know their exact undo once they've run (the skills links); the done line keeps it.
        var doneInverse: PlanOp?
        var note: String?

        /// History lines that can't be written stop the whole apply (`RecordFailure`), not just this op.
        func record(_ e: JournalEntry) throws {
            do { try journal.append(e) } catch { throw RecordFailure() }
        }
        func intent(_ inverse: PlanOp?, args: String) throws {
            try record(JournalEntry(id: entryId, ts: Date(), planId: planId, opId: op.id, identitySlug: identity.slug, kind: op.kind,
                                    name: op.name, argsMasked: args, inverse: inverse, status: .intent,
                                    preSha256: pre.fileHash, postSha256: nil, error: nil))
        }
        func finish(_ status: JournalEntry.Status, error: String? = nil) throws {
            let post = op.kind.isMCP ? Hashing.fileSHA256(backend.file) : nil
            let entry = op.kind.isMCP && status == .done ? backend.entryHash(op.name) : nil
            try record(JournalEntry(id: entryId, ts: Date(), planId: planId, opId: op.id, identitySlug: identity.slug, kind: op.kind,
                                    name: op.name, argsMasked: "", inverse: status == .done ? doneInverse : nil, status: status,
                                    preSha256: nil, postSha256: post, error: error, postEntryHash: entry))
            if status == .done, let orig = op.undoOfEntry {
                try record(JournalEntry(id: orig, ts: Date(), planId: "", opId: "", identitySlug: identity.slug, kind: op.kind,
                                        name: op.name, argsMasked: "", inverse: nil, status: .undone,
                                        preSha256: nil, postSha256: nil, error: nil))
            }
        }
        func setState(_ name: String, catalogId: String?, readBack: JSONValue?) throws {
            if let catalogId, let rb = readBack {
                state.entries[name] = ManagedState.Entry(catalogId: catalogId, writtenHash: op.priorWrittenHash ?? Normalizer.hash(rb), journalId: entryId)
            } else {
                state.entries[name] = nil
            }
            try state.save(env, slug: identity.slug)
        }
        func readBack(_ name: String) -> JSONValue? { backend.readBack(name) }
        /// Undo data keeps only a masked definition plus the path of a backup copy,
        /// so inline tokens never land in the journal. The exact definition comes back from the backup.
        func undoRef(_ old: JSONValue) throws -> UndoReference {
            try backend.undoReference(name: op.name, old: old, planId: planId, accountBackup: backup)
        }

        do {
            switch op.kind {
            case .mcpAdd:
                guard let def = try backend.definition(for: op) else { throw PDError.invalidDefinition("no definition") }
                if let existing = pre.mcpServers[op.name] {
                    guard backend.same(existing, def) else {
                        throw PDError.precondition("\(op.name) already exists here with a different definition")
                    }
                    let prior = state.entries[op.name]
                    try intent(prior.map { PlanOp(kind: .track, identitySlug: identity.slug, name: op.name, catalogId: $0.catalogId) }
                               ?? PlanOp(kind: .untrack, identitySlug: identity.slug, name: op.name), args: "already present")
                    try setState(op.name, catalogId: op.catalogId, readBack: existing)
                    try finish(.done)
                    return nil
                }
                try intent(backend.addInverse(op.name, def, op: op), args: Masking.mask(def).canonicalString)
                try backend.add(op.name, def, op: op)
                let rb = readBack(op.name)
                try setState(op.name, catalogId: op.catalogId, readBack: rb)
                guard let rb, backend.same(rb, def) else { throw PDError.verifyMismatch("\(op.name) doesn't match after adding") }

            case .mcpRemove:
                guard let old = pre.mcpServers[op.name] else {
                    try intent(nil, args: "already absent")
                    try setState(op.name, catalogId: nil, readBack: nil)
                    try finish(.done)
                    return nil
                }
                let prior = state.entries[op.name]?.catalogId
                let u = try undoRef(old)
                guard u.backupPath != nil || Masking.mask(old) == old else { throw PDError.precondition("No backup to undo from") }
                var back = PlanOp(kind: .mcpAdd, identitySlug: identity.slug, name: op.name, catalogId: prior, newDef: u.masked, backupPath: u.backupPath)
                back.priorWrittenHash = state.entries[op.name]?.writtenHash
                back.anchor = u.anchor
                back.spanHashBefore = u.spanHashBefore
                try intent(back, args: "")
                try backend.remove(op.name, op: op)
                try setState(op.name, catalogId: nil, readBack: nil)
                guard readBack(op.name) == nil else { throw PDError.verifyMismatch("\(op.name) still present after removing") }

            case .mcpReplace:
                guard let def = try backend.definition(for: op) else { throw PDError.invalidDefinition("no definition") }
                guard let old = pre.mcpServers[op.name] else {
                    // Nothing to replace: behave as add.
                    var asAdd = op; asAdd.kind = .mcpAdd
                    return try execute(asAdd, backend: backend, planId: planId, backup: backup)
                }
                let priorEntry = state.entries[op.name]
                let prior = priorEntry?.catalogId
                let u = try undoRef(old)
                guard u.backupPath != nil || Masking.mask(old) == old else { throw PDError.precondition("No backup to undo from") }
                var back = PlanOp(kind: .mcpReplace, identitySlug: identity.slug, name: op.name, catalogId: prior, newDef: u.masked, backupPath: u.backupPath)
                back.priorWrittenHash = priorEntry?.writtenHash
                back.anchor = u.anchor
                back.spanHashBefore = u.spanHashBefore
                try intent(back, args: Masking.mask(def).canonicalString)
                do {
                    try backend.replace(op.name, def, old: old, op: op)
                } catch {
                    // The backend put the old one back if it could; remember it as it was.
                    if let rb = readBack(op.name), backend.same(rb, old) {
                        state.entries[op.name] = priorEntry
                        try? state.save(env, slug: identity.slug)
                    } else {
                        try? setState(op.name, catalogId: prior, readBack: readBack(op.name))
                    }
                    throw error
                }
                let rb = readBack(op.name)
                try setState(op.name, catalogId: op.catalogId, readBack: rb)
                guard let rb, backend.same(rb, def) else { throw PDError.verifyMismatch("\(op.name) doesn't match after updating") }

            case .track:
                guard let actual = pre.mcpServers[op.name] else { throw PDError.precondition("\(op.name) isn't present to track") }
                let prior = state.entries[op.name]
                try intent(prior.map { PlanOp(kind: .track, identitySlug: identity.slug, name: op.name, catalogId: $0.catalogId) }
                           ?? PlanOp(kind: .untrack, identitySlug: identity.slug, name: op.name), args: "")
                try setState(op.name, catalogId: op.catalogId, readBack: actual)

            case .untrack:
                let prior = state.entries[op.name]
                try intent(prior.map { PlanOp(kind: .track, identitySlug: identity.slug, name: op.name, catalogId: $0.catalogId) }, args: "")
                try setState(op.name, catalogId: nil, readBack: nil)

            case .link:
                guard let src = op.sourcePath else { throw PDError.precondition("no source") }
                let p = identity.dir.appendingPathComponent(op.name)
                let backupDir = env.backupsDir.appendingPathComponent(planId).appendingPathComponent("links").appendingPathComponent(identity.slug)
                let marker: String? = FileOps.isSymlink(p) ? "symlink:" + (FileOps.readLink(p) ?? "")
                    : (FileOps.entryExists(p) ? backupDir.appendingPathComponent(op.name).path : nil)
                var back = PlanOp(kind: .restoreLink, identitySlug: identity.slug, name: op.name, sourcePath: src, backupPath: marker)
                back.linkSourceName = op.linkSourceName
                try intent(back, args: src)
                _ = try LinkExecutor.link(item: op.name, folder: identity.dir, source: URL(fileURLWithPath: src), backupDir: backupDir,
                                          sourceName: op.linkSourceName)

            case .restoreLink:
                let p = identity.dir.appendingPathComponent(op.name)
                let src = op.sourcePath ?? URL(fileURLWithPath: FileOps.realPath(p)).deletingLastPathComponent().path
                var back = PlanOp(kind: .link, identitySlug: identity.slug, name: op.name, sourcePath: src)
                back.linkSourceName = op.linkSourceName
                try intent(back, args: op.backupPath ?? "")
                try LinkExecutor.restore(item: op.name, folder: identity.dir, marker: op.backupPath)

            case .unlink:
                let p = identity.dir.appendingPathComponent(op.name)
                var back = PlanOp(kind: .link, identitySlug: identity.slug, name: op.name)
                if identity.isCodex || identity.isGrok {
                    // Codex's and Grok Build's AGENTS.md points at a file with another name: undo links it back there.
                    guard let t = FileOps.readLink(p) else { throw PDError.precondition("\(op.name) isn't a link") }
                    let target = URL(fileURLWithPath: t, relativeTo: identity.dir).standardizedFileURL
                    back.sourcePath = target.deletingLastPathComponent().path
                    back.linkSourceName = target.lastPathComponent == op.name ? nil : target.lastPathComponent
                } else {
                    back.sourcePath = URL(fileURLWithPath: FileOps.realPath(p)).deletingLastPathComponent().path
                }
                try intent(back, args: "")
                _ = try LinkExecutor.makeOwnCopy(item: op.name, folder: identity.dir)

            case .linkList, .unlinkList:
                let items = op.linkItems ?? []
                let on = op.argument == "on"
                let target = LinkListTarget(tool: identity.tool, name: op.name)
                let prior = target.record(env, slug: identity.slug, tool: identity.tool).on ? "on" : "off"
                var planned = PlanOp(kind: op.kind == .linkList ? .unlinkList : .linkList, identitySlug: identity.slug, name: op.name, argument: prior)
                planned.linkItems = items
                try intent(planned, args: op.argument ?? "")
                let out = target.run(op.kind, items: items, on: on, env: env, slug: identity.slug, home: identity.dir, entry: entryId, tool: identity.tool)
                var back = planned
                back.linkItems = out.changed
                doneInverse = back
                note = op.kind == .linkList ? target.addedNote(added: out.changed.count, leftAlone: out.leftAlone, tool: identity.tool)
                    : target.removedNote(removed: out.changed.count, leftAlone: out.leftAlone)
                if let why = out.stopped { note = [note, "Stopped part way: \(why)"].compactMap { $0 }.joined(separator: " ") }

            case .pluginInstall, .pluginUninstall, .pluginEnable, .pluginDisable, .marketplaceAdd, .marketplaceRemove:
                // `apply` refuses these before anything runs; this keeps any other way in closed too.
                throw PDError.refused(Self.pluginRefusal)
            }
            try finish(.done)
            if op.kind == .linkList || op.kind == .unlinkList {
                LinkListTarget(tool: identity.tool, name: op.name).clearSteps(env, slug: identity.slug, entry: entryId, tool: identity.tool)
            }
            if op.kind.isMCP { return backend.takeNote() }
            return note.flatMap { $0.isEmpty ? nil : $0 }
        } catch let e as RecordFailure {
            throw e
        } catch {
            try finish(.failed, error: error.localizedDescription)
            throw error
        }
    }

    private enum LinkListTarget {
        case skills, agents
        init(tool: Identity.Tool, name: String) {
            self = (tool == .grok && name == "agents") ? .agents : .skills
        }
        func record(_ env: PDEnvironment, slug: String, tool: Identity.Tool) -> CodexSkills.Record {
            switch self {
            case .skills: CodexSkills.record(env, slug: slug, tool: tool)
            case .agents: GrokAgents.record(env, slug: slug)
            }
        }
        func run(_ kind: OpKind, items: [LinkListItem], on: Bool, env: PDEnvironment, slug: String, home: URL, entry: String, tool: Identity.Tool) -> CodexSkills.Outcome {
            switch self {
            case .skills: CodexSkills.run(kind, items: items, on: on, env: env, slug: slug, codexHome: home, entry: entry, tool: tool)
            case .agents: GrokAgents.run(kind, items: items, on: on, env: env, slug: slug, grokHome: home, entry: entry)
            }
        }
        func recover(_ kind: OpKind, items: [LinkListItem], on: Bool, env: PDEnvironment, slug: String, home: URL, entry: String, tool: Identity.Tool) -> [LinkListItem] {
            switch self {
            case .skills: CodexSkills.recover(kind, items: items, on: on, env: env, slug: slug, codexHome: home, entry: entry, tool: tool)
            case .agents: GrokAgents.recover(kind, items: items, on: on, env: env, slug: slug, grokHome: home, entry: entry)
            }
        }
        func clearSteps(_ env: PDEnvironment, slug: String, entry: String, tool: Identity.Tool) {
            switch self {
            case .skills: CodexSkills.clearSteps(env, slug: slug, entry: entry, tool: tool)
            case .agents: GrokAgents.clearSteps(env, slug: slug, entry: entry)
            }
        }
        func addedNote(added: Int, leftAlone: Int, tool: Identity.Tool) -> String {
            switch self {
            case .skills: CodexSkills.addedNote(added: added, leftAlone: leftAlone, tool: tool)
            case .agents: GrokAgents.addedNote(added: added, leftAlone: leftAlone)
            }
        }
        func removedNote(removed: Int, leftAlone: Int) -> String {
            switch self {
            case .skills: CodexSkills.removedNote(removed: removed, leftAlone: leftAlone)
            case .agents: GrokAgents.removedNote(removed: removed, leftAlone: leftAlone)
            }
        }
    }

    /// Codex accounts take server changes, their `AGENTS.md` link to the shared `CLAUDE.md`, and shared skills.
    /// Grok Build accounts take server changes, `AGENTS.md` → `CLAUDE.md`, shared skills, and shared agents.
    /// Antigravity accounts take server changes and shared skills.
    static func checkAllowed(_ op: PlanOp, _ identity: Identity) throws {
        if identity.isCodex {
            let refused = PDError.refused("Codex accounts take only server changes, the shared instructions and shared skills.")
            switch op.kind {
            case .mcpAdd, .mcpRemove, .mcpReplace, .track, .untrack: return
            case .linkList, .unlinkList:
                guard op.name == "skills" else { throw refused }
            case .link:
                guard op.name == CodexSkills.instructions, op.linkSourceName == CodexSkills.sharedInstructions else { throw refused }
            case .restoreLink, .unlink:
                guard op.name == CodexSkills.instructions else { throw refused }
            default: throw refused
            }
        } else if identity.isGrok {
            let refused = PDError.refused("Grok Build accounts take only server changes, shared instructions, shared skills and shared agents.")
            switch op.kind {
            case .mcpAdd, .mcpRemove, .mcpReplace, .track, .untrack: return
            case .linkList, .unlinkList:
                guard op.name == "skills" || op.name == "agents" else { throw refused }
            case .link:
                guard op.name == CodexSkills.instructions, op.linkSourceName == CodexSkills.sharedInstructions else { throw refused }
            case .restoreLink, .unlink:
                guard op.name == CodexSkills.instructions else { throw refused }
            default: throw refused
            }
        } else if identity.isAntigravity {
            let refused = PDError.refused("Antigravity accounts take only server changes and shared skills.")
            switch op.kind {
            case .mcpAdd, .mcpRemove, .mcpReplace, .track, .untrack: return
            case .linkList, .unlinkList:
                guard op.name == "skills" else { throw refused }
            default: throw refused
            }
        } else if op.kind == .linkList || op.kind == .unlinkList {
            throw PDError.refused("Only Codex, Grok Build and Antigravity accounts take shared links one by one.")
        }
    }

    // MARK: Crash recovery

    /// Settles journal intents left by a crash: re-reads reality, fixes managed state, marks them failed.
    /// Waits up to 240 s for another change to finish, then does nothing and says why.
    @discardableResult
    public func reconcile() -> [String] {
        let acquired = AppLock.acquire(env, deadline: AppLock.userDeadline)
        guard let lock = acquired.lock else { return [AppLock.message(acquired) ?? AppLock.busyMessage] }
        defer { lock.release() }
        return reconcileLocked()
    }

    /// `reconcile` with the lock already held by the caller.
    func reconcileLocked() -> [String] {
        do { try journal.checkReadable() } catch { return [error.localizedDescription] }
        var notes: [String] = []
        for e in journal.unfinished() {
            guard let identity = identities[e.identitySlug] else { continue }
            if (e.kind == .linkList || e.kind == .unlinkList) && (identity.isCodex || identity.isGrok || identity.isAntigravity) {
                // Work out what it did from its steps and the folder, so Undo takes back exactly that.
                let planned = e.inverse
                let target = LinkListTarget(tool: identity.tool, name: e.name)
                let on = e.argsMasked.isEmpty ? (e.kind == .linkList) : (e.argsMasked == "on")
                let changed = target.recover(e.kind, items: planned?.linkItems ?? [], on: on, env: env,
                                             slug: identity.slug, home: identity.dir, entry: e.id, tool: identity.tool)
                var back = planned ?? PlanOp(kind: e.kind == .linkList ? .unlinkList : .linkList, identitySlug: identity.slug, name: e.name)
                back.linkItems = changed
                try? journal.append(JournalEntry(id: e.id, ts: Date(), planId: e.planId, opId: e.opId, identitySlug: e.identitySlug, kind: e.kind,
                                                 name: e.name, argsMasked: "", inverse: back, status: .done, preSha256: nil, postSha256: nil,
                                                 error: nil))
                target.clearSteps(env, slug: identity.slug, entry: e.id, tool: identity.tool)
                notes.append("\(e.kind.verb(for: e.name)) \(identity.displayName) was interrupted. What it changed was worked out again and can be undone.")
                continue
            }
            var state = ManagedState.load(env, slug: identity.slug)
            if e.kind.isMCP {
                let actual = backend(for: identity).read().mcpServers[e.name]
                if actual == nil {
                    state.entries[e.name] = nil
                } else if let entry = state.entries[e.name], let a = actual, entry.writtenHash != Normalizer.hash(a) {
                    // Leave as-is: drift will show "Edited outside the app" and the user decides.
                }
                try? state.save(env, slug: identity.slug)
            }
            try? journal.append(JournalEntry(id: e.id, ts: Date(), planId: e.planId, opId: e.opId, identitySlug: e.identitySlug, kind: e.kind,
                                             name: e.name, argsMasked: "", inverse: nil, status: .failed, preSha256: nil, postSha256: nil,
                                             error: "Interrupted; re-read the profile afterwards"))
            notes.append("\(e.kind.verb) \(e.name) in \(identity.displayName) was interrupted. The profile was re-read; check the Drift view.")
        }
        return notes
    }

    // MARK: Undo

    /// Builds a plan that reverses a finished plan, op by op, newest first.
    public func undoPlan(for plan: ChangePlan) -> ChangePlan? {
        let entries = journal.entries(forPlan: plan.id).filter { $0.status == .done && $0.inverse != nil }
        guard !entries.isEmpty || plan.catalogChange != nil else { return nil }
        let ops: [PlanOp] = entries.reversed().compactMap { e in
            guard var inv = e.inverse else { return nil }
            inv.id = Catalog.newID()
            inv.undoOfEntry = e.id
            inv.included = true
            return inv
        }
        var u = ChangePlan(title: "Undo: \(plan.title)", ops: ops, warnings: [], undoes: plan.id)
        if plan.catalogChange != nil { u.restoresCatalogOf = plan.id }
        return u
    }

    /// Why undoing `plan` now would be unsafe, or nil if it's fine: the server list or a server this change
    /// touched was changed since, or the backup it needs has expired. Other edits to `.claude.json` (Claude
    /// rewrites it all the time) don't block.
    public func undoBlocker(for plan: ChangePlan) -> String? { undoBlock(for: plan)?.reason }

    /// `undoBlocker` plus whether it can ever clear: `final` means this change can never be undone, so there's
    /// no point offering Undo for it again.
    public func undoBlock(for plan: ChangePlan) -> (reason: String, final: Bool)? {
        if let cc = plan.catalogChange {
            if CatalogChange.hash(Catalog.load(env)) != cc.afterHash { return ("The server list changed since.", false) }
            if cc.beforeHash != nil && !FileOps.exists(CatalogChange.beforeFile(env, planId: plan.id)) { return ("Its backup has expired.", true) }
        }
        let entries = journal.entries(forPlan: plan.id)
        guard !entries.isEmpty || plan.catalogChange != nil else { return ("There's nothing to undo.", true) }
        if entries.contains(where: { $0.status == .undone }) { return ("It was already undone.", true) }
        // The last finished step per account and server decides what must still be there.
        var order: [String] = []
        var last: [String: JournalEntry] = [:]
        for l in journal.lines() where l.planId == plan.id && l.status == .done && l.kind.isMCP {
            let k = l.identitySlug + "\u{0}" + l.name
            if last[k] == nil { order.append(k) }
            last[k] = l
        }
        var hashes: [String: [String: String]] = [:]
        for k in order {
            guard let l = last[k], let i = identities[l.identitySlug] else { continue }
            let backend = backend(for: i)
            if let want = l.postEntryHash {
                let all = hashes[l.identitySlug] ?? backend.entryHashes()
                hashes[l.identitySlug] = all
                let now = all[l.name] ?? JournalEntry.absent
                if now != want { return ("\(l.name) on \(i.displayName) changed since.", false) }
            } else if let h = l.postSha256, Hashing.fileSHA256(backend.file) != h {
                // Older history lines only have the whole file's fingerprint.
                return ("\(i.displayName) changed since.", false)
            }
        }
        return nil
    }

    // MARK: Server list

    func saveCatalog(_ c: Catalog, plan: inout ChangePlan) throws {
        let current = Catalog.load(env)
        let dir = env.backupsDir.appendingPathComponent(plan.id)
        try FileOps.ensureDirectory(dir)
        if let current { try FileOps.atomicWrite(try CatalogChange.encode(current), to: CatalogChange.beforeFile(env, planId: plan.id)) }
        try FileOps.atomicWrite(try CatalogChange.encode(c), to: CatalogChange.afterFile(env, planId: plan.id))
        try c.save(env)
        plan.catalogChange = CatalogChange(beforeHash: CatalogChange.hash(current), afterHash: CatalogChange.hash(c) ?? "")
        try? plan.save(env)
    }

    func restoreCatalog(of original: String, plan: inout ChangePlan) throws {
        let orig = try ChangePlan.load(env, id: original)
        guard let cc = orig.catalogChange else { return }
        guard CatalogChange.hash(Catalog.load(env)) == cc.afterHash else {
            throw PDError.precondition("The server list changed after that change, so it can't be undone safely.")
        }
        if cc.beforeHash == nil {
            let current = Catalog.load(env)
            let dir = env.backupsDir.appendingPathComponent(plan.id)
            try FileOps.ensureDirectory(dir)
            if let current { try FileOps.atomicWrite(try CatalogChange.encode(current), to: CatalogChange.beforeFile(env, planId: plan.id)) }
            try? FileManager.default.removeItem(at: env.catalogFile)
            plan.catalogChange = CatalogChange(beforeHash: CatalogChange.hash(current), afterHash: "")
            try? plan.save(env)
            return
        }
        let before = try FileOps.readJSON(Catalog.self, from: CatalogChange.beforeFile(env, planId: original))
        try saveCatalog(before, plan: &plan)
    }
}

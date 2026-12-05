import Foundation

/// Liveness of an earlier attempt's process group. Tests inject it.
public struct PluginLiveness: Sendable {
    public var groupAlive: @Sendable (Int32) -> Bool
    public var startTime: @Sendable (Int32) -> UInt64?
    public init(groupAlive: @escaping @Sendable (Int32) -> Bool, startTime: @escaping @Sendable (Int32) -> UInt64?) {
        self.groupAlive = groupAlive; self.startTime = startTime
    }
    public static let system = PluginLiveness(groupAlive: { Subprocess.groupAlive($0) }, startTime: { Subprocess.startTime($0) })

    /// The pid to wait for, or nil when that group is gone (or the pid now belongs to someone else).
    func waitingPid(_ s: PJStarted) -> Int32? {
        guard groupAlive(s.pid) else { return nil }
        if s.startTime != 0, let t = startTime(s.pid), t != s.startTime { return nil }
        return s.pid
    }
}

/// Settles attempts an earlier run left open, and the other journal writes made under the lock (plan §2.7.5, §2.7.6).
public enum PluginRecovery {
    public enum Outcome: Hashable, Sendable {
        /// Every open attempt has a result now. Notes are fixed sentences for each recovered `done`.
        case done([String])
        /// An earlier command's process group is still alive. Nothing was written.
        case waiting(Int32)
        case damaged
        /// A journal write failed. What was written stays; the rest is retried next time.
        case failed(String)
    }

    public static func waitingMessage(_ pid: Int32) -> String { "A plugin command from an earlier run is still going (pid \(pid))." }

    /// Callers hold the app lock. Never re-runs a command and never signals anything; running it twice writes nothing
    /// the second time.
    public static func recoverLocked(_ env: PDEnvironment, readWorld: (PDEnvironment) -> PluginWorld, now: () -> Date,
                                     liveness: PluginLiveness = .system) -> Outcome {
        guard let h = PluginHistory.load(env) else { return .damaged }
        let intents = h.runningIntents, checks = h.runningChecks
        guard !intents.isEmpty || !checks.isEmpty else { return .done([]) }
        for id in intents.map(\.attemptId) + checks.map(\.attemptId) {
            if let s = h.started(id), let pid = liveness.waitingPid(s) { return .waiting(pid) }
        }

        let world = readWorld(env)
        let key = PluginFingerprintKey.load(env, create: false)
        var notes: [String] = []
        for i in intents {
            let r = settle(i, world: world, key: key)
            do { try PluginJournal.append(env, .result(r), at: now()) } catch {
                return .failed("\(PluginJournal.recordFailedMessage): \(error.localizedDescription)")
            }
            if let n = r.note { notes.append("\(i.plugin.name): \(n)") }
        }
        for c in checks {
            let r = settle(c, world: world, key: key)
            do { try PluginJournal.append(env, .check(r), at: now()) } catch {
                return .failed("\(PluginJournal.recordFailedMessage): \(error.localizedDescription)")
            }
        }
        return .done(notes)
    }

    static func settle(_ i: PJIntent, world: PluginWorld, key: Data?) -> PJResult {
        var r = PJResult(attemptId: i.attemptId, planId: i.planId, stepId: i.stepId, origin: i.origin, kind: i.kind,
                         memberKey: i.memberKey, plugin: i.plugin, status: .unresolved)
        guard let key else {
            r.reason = PJReason.keyMissing
            return r
        }
        switch PluginPostcondition.judge(i, world: world, key: key) {
        case .met(let effects, let view):
            r.status = .done
            r.effects = effects
            r.settingsAfter = view
            r.note = i.kind == .install ? PluginStepText.finishedElsewhereInstall : PluginStepText.finishedElsewhereUpdate
        case .unchanged:
            r.status = .failed
            r.reason = PJReason.noEffect
        case .unexpected(let reason, let effects, _):
            r.reason = reason == PJReason.folderChanged || reason == PJReason.unreadable ? reason : PJReason.postcondition
            r.effects = effects
        }
        return r
    }

    static func settle(_ c: PJCheckIntent, world: PluginWorld, key: Data?) -> PJCheck {
        let g = world.group(containing: c.memberKey)
        let m = g?.member(c.memberKey)
        let after: CloneRevision? = {
            guard let g, let m, case .success(let clone) = g.marketplaceClone(c.marketplace, in: m) else { return nil }
            return CloneRevision.read(clone: clone)
        }()
        var same = false
        if let g, let key, let view = try? SettingsView.read(g.settingsPath, key: key) {
            same = view == c.settingsView && PluginPostcondition.records(g) == c.records
        }
        return PJCheck(attemptId: c.attemptId, memberKey: c.memberKey, marketplace: c.marketplace, sourceDigest: c.sourceDigest,
                       status: same ? .failed : .unexpected, code: same ? "interrupted" : nil,
                       revisionBefore: c.revisionBefore, revisionAfter: after)
    }

    // MARK: Halt and cancel

    /// "I've checked — resume plugin sync": one `haltCleared` with every halting attempt. Returns an error message.
    public static func clearHalt(_ env: PDEnvironment, now: () -> Date = Date.init, deadline: TimeInterval = AppLock.userDeadline,
                                 waiting: (() -> Void)? = nil) -> String? {
        let a = AppLock.acquire(env, deadline: deadline, waiting: waiting)
        guard let lock = a.lock else { return AppLock.message(a) }
        defer { lock.release() }
        do { try clearHaltLocked(env, now: now()) } catch { return error.localizedDescription }
        return nil
    }

    public static func clearHaltLocked(_ env: PDEnvironment, now: Date) throws {
        guard let h = PluginHistory.load(env) else { throw PDError.io(PluginJournal.damagedMessage) }
        let ids = h.halting.map(\.attemptId)
        guard !ids.isEmpty else { return }
        do { try PluginJournal.append(env, .haltCleared(PJHaltCleared(attemptIds: ids)), at: now) } catch {
            throw PDError.io("\(PluginJournal.recordFailedMessage): \(error.localizedDescription)")
        }
    }

    /// Cancels a plan's unfinished steps. Refused while one of them is running. Returns an error message.
    public static func cancel(_ env: PDEnvironment, planId: String, readWorld: (PDEnvironment) -> PluginWorld = { PluginWorld.read($0) },
                              now: () -> Date = Date.init, deadline: TimeInterval = AppLock.userDeadline,
                              waiting: (() -> Void)? = nil, liveness: PluginLiveness = .system) -> String? {
        guard PluginPlan.isID(planId), let plan = try? PluginPlan.load(env, planId) else { return "No plugin plan \(planId)." }
        let a = AppLock.acquire(env, deadline: deadline, waiting: waiting)
        guard let lock = a.lock else { return AppLock.message(a) }
        defer { lock.release() }
        switch recoverLocked(env, readWorld: readWorld, now: now, liveness: liveness) {
        case .waiting(let pid): return waitingMessage(pid)
        case .damaged: return PluginJournal.damagedMessage
        case .failed(let m): return m
        case .done: break
        }
        guard let h = PluginHistory.load(env) else { return PluginJournal.damagedMessage }
        if plan.steps.contains(where: { h.stepState(plan.id, $0.stepId) == .running }) { return "A step of this plan is still running." }
        if h.isCancelled(plan.id) { return nil }
        do { try PluginJournal.append(env, .cancel(PJCancel(planId: plan.id)), at: now()) } catch {
            return "\(PluginJournal.recordFailedMessage): \(error.localizedDescription)"
        }
        return nil
    }

    // MARK: Setup checks

    /// Runs `plugin configure <id> --json` for each queued pair (plan §2.6), without the lock, then records the results
    /// under it. A pair that can't be checked now stays queued. Output is decoded in memory and then dropped.
    @discardableResult
    public static func runSetupChecks(_ env: PDEnvironment, claude: any ClaudeRunning, cliVersion: String?,
                                      readWorld: (PDEnvironment) -> PluginWorld, now: () -> Date,
                                      only: Set<PairKey>? = nil, lockDeadline: TimeInterval = 30) -> [PJSetupCheck] {
        guard let prefs = PluginPrefs.load(env).prefs, let h = PluginHistory.load(env), !h.isHalted,
              PluginCLI.isSupported(cliVersion) else { return [] }
        var pairs = h.pendingSetup
        if let only { pairs = Array(only).sorted { ($0.member, $0.plugin.description) < ($1.member, $1.plugin.description) } }
        guard !pairs.isEmpty else { return [] }
        let world = readWorld(env)
        var out: [PJSetupCheck] = []
        for p in pairs {
            guard prefs.isSyncOn(p.member), let m = world.group(containing: p.member)?.member(p.member), m.isSetUp,
                  let rep = m.representative else { continue }
            let run: ProcessResult
            do {
                run = try claude.runPlugin(PluginCommand.configure(p.plugin), target: rep.target, timeout: PluginCommand.configureTimeout,
                                           lockFD: nil, onSpawn: nil)
            } catch { continue }
            if run.timedOut {
                out.append(PJSetupCheck(plugin: p.plugin, memberKey: p.member, keys: nil, unavailable: true))
                continue
            }
            switch PluginWire.parseConfigure(stdout: Data(run.stdout.utf8), expected: p.plugin) {
            case .required(let keys): out.append(PJSetupCheck(plugin: p.plugin, memberKey: p.member, keys: keys, unavailable: false))
            case .unavailable: out.append(PJSetupCheck(plugin: p.plugin, memberKey: p.member, keys: nil, unavailable: true))
            }
        }
        guard !out.isEmpty else { return [] }
        guard let lock = AppLock.acquire(env, deadline: lockDeadline).lock else { return [] }
        defer { lock.release() }
        guard let h2 = PluginHistory.load(env), !h2.isHalted else { return [] }
        var written: [PJSetupCheck] = []
        for s in out {
            do { try PluginJournal.append(env, .setupCheck(s), at: now()) } catch { break }
            written.append(s)
        }
        return written
    }
}

// MARK: - Marketplace checks

/// `plugin marketplace update <m> --json` for one folder (plan §2.4), with before/after read-backs.
public enum PluginChecks {
    public struct Report: Hashable, Sendable {
        /// Nil when the check was refused before anything was written; `error` says why.
        public var status: PJCheck.Status?
        public var code: String?
        public var revisionBefore: CloneRevision?
        public var revisionAfter: CloneRevision?
        public var error: String?
    }

    public static let unexpectedMessage = "Plugin files changed while Ornetic checked for updates. A Claude session may have changed them at the same moment. Check them in Claude, then resume plugin sync."

    /// Acquires the lock, recovers, then checks.
    public static func run(_ env: PDEnvironment, claude: any ClaudeRunning, cliVersion: String?, memberKey: String, marketplace: String,
                           readWorld: (PDEnvironment) -> PluginWorld = { PluginWorld.read($0) }, now: @escaping () -> Date = Date.init,
                           deadline: TimeInterval = AppLock.userDeadline, waiting: (() -> Void)? = nil,
                           liveness: PluginLiveness = .system) -> Report {
        let a = AppLock.acquire(env, deadline: deadline, waiting: waiting)
        guard let lock = a.lock else { return Report(error: AppLock.message(a)) }
        defer { lock.release() }
        switch PluginRecovery.recoverLocked(env, readWorld: readWorld, now: now, liveness: liveness) {
        case .waiting(let pid): return Report(error: PluginRecovery.waitingMessage(pid))
        case .damaged: return Report(error: PluginJournal.damagedMessage)
        case .failed(let m): return Report(error: m)
        case .done: break
        }
        return runLocked(env, claude: claude, cliVersion: cliVersion, lock: lock, memberKey: memberKey, marketplace: marketplace,
                         readWorld: readWorld, now: now)
    }

    public static func runLocked(_ env: PDEnvironment, claude: any ClaudeRunning, cliVersion: String?, lock: AppLock,
                                 memberKey: String, marketplace m: String, readWorld: (PDEnvironment) -> PluginWorld,
                                 now: @escaping () -> Date) -> Report {
        func refuse(_ s: String) -> Report { Report(error: s) }
        guard let prefs = PluginPrefs.load(env).prefs else { return refuse(PluginPrefs.unreadableMessage) }
        guard prefs.isSyncOn(memberKey) else { return refuse("Plugin sync is off for this folder.") }
        guard let h = PluginHistory.load(env) else { return refuse(PluginJournal.damagedMessage) }
        guard !h.isHalted else { return refuse(PluginJournal.haltedMessage) }
        guard PluginCLI.isSupported(cliVersion) else { return refuse(PluginCLI.tooOldMessage) }
        guard PluginID.isSafeName(m) else { return refuse("That isn't a marketplace name Ornetic can check.") }
        let world = readWorld(env)
        guard let g = world.group(containing: memberKey), let member = g.member(memberKey) else {
            return refuse("Ornetic can't find that folder now.")
        }
        guard let rep = member.representative else { return refuse("Show an account that uses this folder in Ornetic to check it.") }
        guard member.isSetUp else { return refuse("Start Claude in this account once before checking for plugin updates.") }
        if case .builtIn = g.resolveMarketplace(m) { return refuse("Claude checks its built-in directory itself.") }
        let clone: String
        switch g.marketplaceClone(m, in: member) {
        case .success(let c): clone = c
        case .failure: return refuse("Ornetic can't find a copy of \(m) it can check in this folder.")
        }
        for other in g.members where other.key != memberKey && !prefs.isSyncOn(other.key) {
            if case .success(let c) = g.marketplaceClone(m, in: other), c == clone {
                return refuse("This copy of \(m) is shared with a folder whose plugin sync is off.")
            }
        }
        guard let key = PluginFingerprintKey.load(env, create: true) else { return refuse("Ornetic's settings fingerprint key can't be read.") }
        guard let view = try? SettingsView.read(g.settingsPath, key: key) else {
            return refuse("The shared settings file can't be read.")
        }

        let intent = PJCheckIntent(attemptId: "pc-" + UUID().uuidString.lowercased(), memberKey: memberKey, marketplace: m,
                                   sourceDigest: g.resolveMarketplace(m).source?.digest, revisionBefore: CloneRevision.read(clone: clone),
                                   settingsView: view, records: PluginPostcondition.records(g))
        do { try PluginJournal.append(env, .checkIntent(intent), at: now()) } catch {
            return refuse("\(PluginJournal.recordFailedMessage): \(error.localizedDescription)")
        }
        var status: PJCheck.Status = .ok
        var code: String?
        do {
            let r = try claude.runPlugin(PluginCommand.check(m), target: rep.target, timeout: PluginCommand.checkTimeout,
                                         lockFD: lock.fd, onSpawn: { pid in
                let s = PJStarted(attemptId: intent.attemptId, pid: pid, startTime: Subprocess.startTime(pid) ?? 0)
                try? PluginJournal.append(env, .started(s), at: now())
            })
            if r.timedOut { status = .failed; code = "timeout" } else if r.status != 0 { status = .failed; code = "exit \(r.status)" }
        } catch {
            status = .failed
            code = "notRun"
        }

        let after = readWorld(env)
        var same = false
        var revisionAfter: CloneRevision?
        if let g2 = after.group(containing: memberKey), let m2 = g2.member(memberKey) {
            if let v2 = try? SettingsView.read(g2.settingsPath, key: key) {
                same = g2.settingsPath == g.settingsPath && v2 == view && PluginPostcondition.records(g2) == intent.records
            }
            if case .success(let c) = g2.marketplaceClone(m, in: m2) { revisionAfter = CloneRevision.read(clone: c) }
        }
        if !same { status = .unexpected; code = nil }
        let check = PJCheck(attemptId: intent.attemptId, memberKey: memberKey, marketplace: m, sourceDigest: intent.sourceDigest,
                            status: status, code: code, revisionBefore: intent.revisionBefore, revisionAfter: revisionAfter)
        do { try PluginJournal.append(env, .check(check), at: now()) } catch {
            return refuse("\(PluginJournal.recordFailedMessage): \(error.localizedDescription)")
        }
        return Report(status: status, code: code, revisionBefore: intent.revisionBefore, revisionAfter: revisionAfter,
                      error: status == .unexpected ? unexpectedMessage : nil)
    }
}

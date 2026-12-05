import Foundation

// MARK: - Postcondition

/// The read-back judgement of one attempt (plan §2.8). The runner and recovery both use it.
public enum PluginPostcondition {
    public enum Judgement: Hashable, Sendable {
        /// What the step was meant to do happened, and nothing else.
        case met(PJEffects, SettingsView)
        /// Records and settings are exactly as they were before the run.
        case unchanged(SettingsView)
        /// Anything else. The reason is `folderChanged`, `unreadable` or `postcondition`.
        case unexpected(String, PJEffects?, SettingsView?)
    }

    public static func judge(_ intent: PJIntent, world: PluginWorld, key: Data) -> Judgement {
        guard let g = world.group(containing: intent.memberKey), let m = g.member(intent.memberKey),
              g.settingsPath == intent.settingsPath, m.folderID == intent.folderID,
              intent.pluginsID == nil || m.pluginsID == intent.pluginsID else {
            return .unexpected(PJReason.folderChanged, nil, nil)
        }
        guard m.store.registry.isKnown else { return .unexpected(PJReason.unreadable, nil, nil) }
        guard let view = try? SettingsView.read(g.settingsPath, key: key) else { return .unexpected(PJReason.unreadable, nil, nil) }

        let pre = intent.preRecords
        let post = records(m)
        let effects = PJEffects(
            added: post.keys.filter { pre[$0] == nil }.sorted().compactMap(PluginID.init),
            changed: post.keys.filter { pre[$0] != nil && pre[$0] != post[$0] }.sorted().compactMap(PluginID.init),
            listChanged: view.listChanges(from: intent.settingsView))
        let removed = pre.keys.contains { post[$0] == nil }

        if post == pre && view == intent.settingsView { return .unchanged(view) }

        let root = intent.plugin.description
        let duplicated = m.store.duplicateUser.contains(intent.plugin)
        guard !duplicated, !removed, let rootRecord = post[root], intent.root.isAtTarget(rootRecord) else {
            return .unexpected(PJReason.postcondition, effects, view)
        }
        var allowedToChange: Set<String> = [root]
        let expectedView: SettingsView
        switch intent.kind {
        case .install:
            for node in intent.closure where node.id != intent.plugin && pre[node.id.description] == nil {
                guard let r = post[node.id.description], node.isAtTarget(r) else { return .unexpected(PJReason.postcondition, effects, view) }
                allowedToChange.insert(node.id.description)
            }
            expectedView = intent.settingsView.applying(intent.allowedDelta)
        case .update:
            expectedView = intent.settingsView
        }
        let othersUnchanged = Set(post.keys).union(pre.keys).subtracting(allowedToChange).allSatisfy { pre[$0] == post[$0] }
        guard othersUnchanged, view == expectedView else { return .unexpected(PJReason.postcondition, effects, view) }
        return .met(effects, view)
    }

    /// A member's user-scope records as the journal keeps them.
    public static func records(_ m: PluginMember) -> [String: PJRecord] {
        Dictionary(uniqueKeysWithValues: m.store.user.map { ($0.key.description, PJRecord($0.value)) })
    }

    /// Every member's records in a group: member key → plugin ID → record.
    public static func records(_ g: PluginGroup) -> [String: [String: PJRecord]] {
        Dictionary(uniqueKeysWithValues: g.members.map { ($0.key, records($0)) })
    }
}

// MARK: - Fixed text

/// Every sentence shown for a plugin step. Each one is fixed: none holds CLI output.
public enum PluginStepText {
    public static func text(_ status: PJStatus, reason: String?, kind: PluginPlan.Kind, plugin: PluginID) -> String {
        switch status {
        case .done: return kind == .install ? "Installed." : "Updated."
        case .noChange: return kind == .install ? "Claude installed it already." : "Already up to date."
        case .stale:
            switch reason {
            case PJReason.folderChanged: return BlockReason.folderChanged.message(for: plugin)
            case PJReason.keyMissing: return "Ornetic's settings fingerprint key is missing, so the preview can't be checked. Review again."
            case PJReason.settingsUnreadable: return BlockReason.settingsUnreadable.message(for: plugin)
            case PJReason.proofChanged: return "What this plugin would install changed since the preview. Review again."
            default: return "Changed since the preview. Review again."
            }
        case .failed:
            switch reason {
            case PJReason.folderNotSetUp: return BlockReason.folderNotSetUp.message(for: plugin)
            case PJReason.notRun: return "Ornetic couldn't run Claude. Nothing changed."
            case PJReason.timeout: return "Claude didn't finish in time. Nothing changed."
            case PJReason.cliFailed: return "Claude couldn't do it. Nothing changed."
            case PJReason.noResult: return "Claude didn't report a result, and nothing changed."
            case PJReason.didNotUpdate: return "Claude said it's up to date, but the version didn't change."
            default: return "Nothing changed."
            }
        case .unexpected:
            if reason == PJReason.otherId { return BlockReason.otherIdConflict.message(for: plugin) }
            return "Plugin files changed in a way Ornetic didn't expect. A Claude session may have changed them at the same moment. Check \(plugin.name) in Claude, then resume plugin sync."
        case .unresolved:
            if reason == PJReason.journalWrite {
                return "Ornetic couldn't record that Claude started. Check \(plugin.name) in Claude, then resume plugin sync."
            }
            if reason == PJReason.keyMissing {
                return "Ornetic's settings fingerprint key is missing, so it can't tell what an earlier run changed. Check \(plugin.name) in Claude, then resume plugin sync."
            }
            return "Ornetic can't tell what an earlier run of \(plugin.name) did. Check it in Claude, then resume plugin sync."
        }
    }

    public static let finishedElsewhereInstall = "Installed. Ornetic or a Claude session finished it."
    public static let finishedElsewhereUpdate = "Updated. Ornetic or a Claude session finished it."
    public static let reportedProblem = "Claude reported a problem, but the change is in place."
    public static let batchStopped = "Not run: an earlier step stopped the run."
}

// MARK: - Runner

/// Runs the steps of one plugin plan (plan §2.7.4).
public struct PluginPlanRunner {
    public struct StepReport: Hashable, Sendable {
        public enum Outcome: Hashable, Sendable {
            /// Refused before anything was written. The step stays as it was.
            case transient
            case result(PJStatus, reason: String?)
            /// An earlier step stopped the batch.
            case notRun
        }

        public var stepId: String
        public var plugin: PluginID
        public var memberKey: String
        public var outcome: Outcome
        public var message: String
        /// Claude's own failure text, shown live only. Never stored.
        public var liveDetail: String?
    }

    public struct ApplyReport: Hashable, Sendable {
        public var planId: String
        public var steps: [StepReport] = []
        /// A refusal for the whole run (lock, recovery, damaged history, unknown plan).
        public var error: String?
        public var halted = false
        public var recoveryNotes: [String] = []

        public var ok: Bool {
            error == nil && !halted && steps.allSatisfy {
                if case .result(let s, _) = $0.outcome { return s == .done || s == .noChange }
                return false
            }
        }
    }

    public var env: PDEnvironment
    public var claude: any ClaudeRunning
    public var cliVersion: String?
    /// Machine-wide Claude policy is in place (automatic steps only).
    public var managed: Bool
    public var readWorld: (PDEnvironment) -> PluginWorld
    public var cache: FileDigestCache
    public var now: () -> Date
    public var lockDeadline: TimeInterval

    public init(env: PDEnvironment, claude: any ClaudeRunning, cliVersion: String?, managed: Bool = false,
                readWorld: @escaping (PDEnvironment) -> PluginWorld = { PluginWorld.read($0) },
                cache: FileDigestCache = .shared, now: @escaping () -> Date = Date.init,
                lockDeadline: TimeInterval = AppLock.userDeadline) {
        self.env = env; self.claude = claude; self.cliVersion = cliVersion; self.managed = managed
        self.readWorld = readWorld; self.cache = cache; self.now = now; self.lockDeadline = lockDeadline
    }

    /// Acquires the lock, recovers, runs the selected steps (all when `stepIds` is nil) in plan order, releases the
    /// lock, then runs any queued setup checks.
    public func apply(planId: String, stepIds: [String]? = nil, waiting: (() -> Void)? = nil,
                      progress: ((StepReport) -> Void)? = nil) -> ApplyReport {
        var report = ApplyReport(planId: planId)
        guard PluginPlan.isID(planId), let plan = try? PluginPlan.load(env, planId) else {
            report.error = "No plugin plan \(planId)."
            return report
        }
        if let ids = stepIds, let bad = ids.first(where: { plan.step($0) == nil }) {
            report.error = "Plan \(planId) has no step \(bad)."
            return report
        }
        let selected = plan.steps.filter { stepIds?.contains($0.stepId) ?? true }

        let acquired = AppLock.acquire(env, deadline: lockDeadline, waiting: waiting)
        guard let lock = acquired.lock else {
            report.error = AppLock.message(acquired)
            return report
        }
        switch PluginRecovery.recoverLocked(env, readWorld: readWorld, now: now) {
        case .waiting(let pid):
            lock.release()
            report.error = PluginRecovery.waitingMessage(pid)
            return report
        case .damaged:
            lock.release()
            report.error = PluginJournal.damagedMessage
            return report
        case .failed(let message):
            lock.release()
            report.error = message
            return report
        case .done(let notes):
            report.recoveryNotes = notes
        }

        var stopped = false
        for step in selected {
            if stopped {
                let r = StepReport(stepId: step.stepId, plugin: step.plugin, memberKey: step.memberKey, outcome: .notRun,
                                   message: PluginStepText.batchStopped)
                report.steps.append(r)
                progress?(r)
                continue
            }
            let (r, stop) = runStepLocked(plan, step, lock: lock)
            report.steps.append(r)
            progress?(r)
            if case .result(let s, _) = r.outcome, s.isHalting { report.halted = true }
            stopped = stop
        }
        lock.release()

        _ = PluginRecovery.runSetupChecks(env, claude: claude, cliVersion: cliVersion, readWorld: readWorld, now: now)
        return report
    }

    // MARK: One step

    /// Runs one step under the lock. Returns the report and whether the batch must stop.
    func runStepLocked(_ plan: PluginPlan, _ step: PluginPlan.Step, lock: AppLock) -> (StepReport, Bool) {
        func transient(_ message: String, stop: Bool = false) -> (StepReport, Bool) {
            (StepReport(stepId: step.stepId, plugin: step.plugin, memberKey: step.memberKey, outcome: .transient, message: message), stop)
        }

        // 1. Reload.
        guard let history = PluginHistory.load(env) else { return transient(PluginJournal.damagedMessage, stop: true) }
        let prefsLoad = PluginPrefs.load(env)
        let world = readWorld(env)
        let at = now()

        // 2. Transient gate: nothing is written.
        if history.isCancelled(plan.id) { return transient("This plan was cancelled.") }
        if plan.isExpired(now: at) { return transient("This preview is more than a day old. Review again.") }
        let state = history.stepState(plan.id, step.stepId)
        guard state.isRunnable else { return transient(Self.notRunnableText(state)) }
        guard let prefs = prefsLoad.prefs else { return transient(PluginPrefs.unreadableMessage, stop: true) }
        guard prefs.isSyncOn(step.memberKey) else { return transient("Plugin sync is off for this folder.") }
        if plan.origin == .auto {
            let on = step.kind == .install ? prefs.autoInstall : prefs.autoUpdate
            guard on else { return transient(step.kind == .install ? "Automatic plugin installs are off." : "Automatic plugin updates are off.") }
        }
        if history.isHalted { return transient(PluginJournal.haltedMessage, stop: true) }
        if plan.origin == .auto, managed { return transient(PluginPolicy.managedMessage, stop: true) }
        guard PluginCLI.isSupported(cliVersion) else { return transient(PluginCLI.tooOldMessage, stop: true) }
        let group = world.group(containing: step.memberKey)
        let member = group?.member(step.memberKey)
        if let m = member {
            if m.hiddenOnly { return transient(BlockReason.hiddenOnly.message(for: step.plugin)) }
            if !m.isSetUp { return transient(BlockReason.folderNotSetUp.message(for: step.plugin)) }
            if !m.store.registry.isKnown { return transient(BlockReason.registryUnreadable.message(for: step.plugin)) }
        }

        // From here on, every outcome is written as a result.
        func finish(_ result: PJResult, liveDetail: String? = nil) -> (StepReport, Bool) {
            let message = result.note ?? PluginStepText.text(result.status, reason: result.reason, kind: step.kind, plugin: step.plugin)
            do {
                try PluginJournal.append(env, .result(result), at: now())
            } catch {
                return transient("\(PluginJournal.recordFailedMessage): \(error.localizedDescription)", stop: true)
            }
            let r = StepReport(stepId: step.stepId, plugin: step.plugin, memberKey: step.memberKey,
                               outcome: .result(result.status, reason: result.reason), message: message, liveDetail: liveDetail)
            return (r, result.status.isHalting)
        }
        func early(_ status: PJStatus, _ reason: String?, settingsAfter: SettingsView? = nil, note: String? = nil) -> (StepReport, Bool) {
            finish(PJResult(attemptId: Self.newAttemptID(), planId: plan.id, stepId: step.stepId, origin: plan.origin, kind: step.kind,
                            memberKey: step.memberKey, plugin: step.plugin, status: status, reason: reason,
                            settingsAfter: settingsAfter, note: note))
        }

        // 3. Identity.
        guard let g = group, let m = member, g.settingsPath == plan.settingsPath, m.folderID == step.folderID,
              step.pluginsID == nil || m.pluginsID == step.pluginsID,
              let rep = m.representative else {
            return early(.stale, PJReason.folderChanged)
        }

        // 4. Settings against the checkpoint.
        guard let key = PluginFingerprintKey.load(env, create: false) else { return early(.stale, PJReason.keyMissing) }
        guard let view = try? SettingsView.read(g.settingsPath, key: key) else { return early(.stale, PJReason.settingsUnreadable) }
        let checkpoint = history.checkpoint(plan.id) ?? step.settingsView
        guard view == checkpoint else { return early(.stale, PJReason.settingsChanged) }

        // 5. Already there: nothing runs.
        let rootNode = step.proof.rootNode
        if let rec = m.store.user[step.plugin], !m.store.duplicateUser.contains(step.plugin), rootNode.isAtTarget(rec) {
            return early(.noChange, nil, settingsAfter: view,
                         note: step.kind == .install ? "Claude installed it already." : "Already up to date.")
        }

        // 6. The proof still holds.
        let prior = history.priorEffects(plan.id, memberKey: step.memberKey)
        guard case .proven(let current) = PluginProof.resolve(step.plugin, member: m, group: g, cache: cache),
              PluginProof.recheck(reviewed: step.proof, current: current, prior: prior) else {
            return early(.stale, PJReason.proofChanged)
        }

        // 7. Intent, then spawn with the lock on fd 3.
        let intent = PJIntent(
            attemptId: Self.newAttemptID(), planId: plan.id, stepId: step.stepId, origin: plan.origin, kind: step.kind,
            memberKey: step.memberKey, folderID: m.folderID, pluginsID: m.pluginsID, settingsPath: g.settingsPath,
            plugin: step.plugin, preRecords: PluginPostcondition.records(m), settingsView: view, target: rootNode.target,
            rootKind: rootNode.kind, closure: step.proof.nodes.map(PJNode.init),
            allowedDelta: plan.origin == .manual ? checkpoint.remaining(step.allowedDelta) : [],
            consentIds: plan.origin == .manual ? step.allowedDelta : [],
            consentReaders: plan.origin == .manual ? step.consentReaders : [])
        do {
            try PluginJournal.append(env, .intent(intent), at: now())
        } catch {
            return transient("\(PluginJournal.recordFailedMessage): \(error.localizedDescription)", stop: true)
        }

        let startedFailed = Flag()
        let args = step.kind == .install ? PluginCommand.install(step.plugin) : PluginCommand.update(step.plugin)
        let timeout = step.kind == .install ? PluginCommand.installTimeout : PluginCommand.updateTimeout
        var run: ProcessResult?
        var thrown: Error?
        do {
            run = try claude.runPlugin(args, target: rep.target, timeout: timeout, lockFD: lock.fd, onSpawn: { pid in
                let started = PJStarted(attemptId: intent.attemptId, pid: pid, startTime: Subprocess.startTime(pid) ?? 0)
                do { try PluginJournal.append(env, .started(started), at: now()) } catch { startedFailed.value = true }
            })
        } catch {
            thrown = error
        }

        // 8–9. Read back and judge.
        let parsed: PluginWire.Parsed = run.map {
            PluginWire.parseInstallResult(stdout: Data($0.stdout.utf8), expected: step.plugin, update: step.kind == .update)
        } ?? .noResult
        let cli: PluginWire.InstallResult? = if case .result(let x) = parsed { x } else { nil }
        let judgement = PluginPostcondition.judge(intent, world: readWorld(env), key: key)

        var result = PJResult(attemptId: intent.attemptId, planId: plan.id, stepId: step.stepId, origin: plan.origin, kind: step.kind,
                              memberKey: step.memberKey, plugin: step.plugin, status: .failed,
                              exit: run.map { $0.timedOut ? nil : $0.status } ?? nil,
                              failureCode: cli?.failureCode, cliOutcome: cli?.outcome.rawValue,
                              updateOutcome: cli?.updateOutcome?.rawValue, oldVersion: cli?.oldVersion, newVersion: cli?.newVersion)
        var liveDetail: String?
        if cli?.outcome == .failed, let msg = cli?.message { liveDetail = Masking.maskText(msg) }
        if let e = thrown { liveDetail = e.localizedDescription }

        if startedFailed.value {
            result.status = .unresolved
            result.reason = PJReason.journalWrite
            switch judgement {
            case .met(let e, _), .unexpected(_, let e?, _): result.effects = e
            default: break
            }
            return finish(result, liveDetail: liveDetail)
        }
        if case .otherId = parsed {
            result.status = .unexpected
            result.reason = PJReason.otherId
            switch judgement {
            case .met(let e, _), .unexpected(_, let e?, _): result.effects = e
            default: break
            }
            return finish(result, liveDetail: liveDetail)
        }
        switch judgement {
        case .met(let effects, let after):
            result.status = .done
            result.effects = effects
            result.settingsAfter = after
            if run?.ok != true || cli == nil || cli?.outcome == .failed { result.note = PluginStepText.reportedProblem }
        case .unchanged:
            result.status = .failed
            result.reason = Self.failureReason(thrown: thrown, run: run, parsed: parsed, kind: step.kind)
            if result.reason == PJReason.folderNotSetUp { liveDetail = nil }
        case .unexpected(let reason, let effects, _):
            result.status = .unexpected
            result.reason = reason
            result.effects = effects
        }
        return finish(result, liveDetail: liveDetail)
    }

    /// Why a run that changed nothing failed: the first that applies.
    static func failureReason(thrown: Error?, run: ProcessResult?, parsed: PluginWire.Parsed, kind: PluginPlan.Kind) -> String {
        if let e = thrown {
            if case PDError.precondition? = e as? PDError { return PJReason.folderNotSetUp }
            return PJReason.notRun
        }
        if run?.timedOut == true { return PJReason.timeout }
        switch parsed {
        case .result(let r) where r.outcome == .failed: return PJReason.cliFailed
        case .noResult, .otherId: return PJReason.noResult
        case .result(let r) where kind == .update && r.updateOutcome == .upToDate: return PJReason.didNotUpdate
        case .result: return PJReason.noEffect
        }
    }

    static func notRunnableText(_ s: PluginHistory.StepState) -> String {
        switch s {
        case .running: "A step of this plan is still running."
        case .finished: "This step is already done."
        case .stale: "Changed since the preview. Review again."
        case .halted, .acknowledged: "This step stopped after an unexpected result. Review again."
        case .pending, .failed: ""
        }
    }

    static func newAttemptID() -> String { "pa-" + UUID().uuidString.lowercased() }
}

/// A flag the spawn callback can set.
final class Flag: @unchecked Sendable {
    var value = false
}

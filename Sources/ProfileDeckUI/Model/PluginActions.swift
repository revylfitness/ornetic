import Foundation
import ProfileKit
import DeckPresenter

/// What the plugin review sheet shows while and after its plan runs.
public struct PluginRunState: Equatable, Sendable {
    /// The plan this is about.
    public var planId: String?
    /// "Skipped: …" lines from the review that made the plan.
    public var notes: [String] = []
    /// Step id → what the run said about it.
    public var progress: [String: String] = [:]
    /// A run is going on.
    public var running = false
    /// Another plugin change holds the lock, and the run waits for it.
    public var waiting = false
    /// The run finished (with or without errors).
    public var ran = false
}

/// Plugin sync's manual actions (plan §2.12). None of them goes through `run`: plugin installs and updates have no
/// Undo, so they never register with the Undo manager, never clear another change's menu Undo, and never show up in
/// `lastUndoable`.
extension AppModel {
    var pluginSnapshot: PluginSyncSnapshot { input?.plugins ?? .empty }

    /// Runs `work` off the main thread with the window marked busy, then rescans. Returns what `work` returned.
    private func pluginWork<T: Sendable>(_ work: @escaping @Sendable (Deps) -> T) async -> T {
        busy = true
        let d = deps
        let r = await Task.detached { work(d) }.value
        await refresh()
        busy = false
        return r
    }

    // MARK: Review and install

    /// "Install 3 plugins on Account 3": builds the plan for one settings file, saves it and opens the review sheet.
    public func reviewPlugins(groupId: String) async {
        guard !busy else { return }
        clearError()
        let version = pluginSnapshot.cliVersion
        let out = await pluginWork { d -> (planId: String?, notes: [String], error: String?) in
            guard let history = PluginHistory.load(d.env) else { return (nil, [], PluginJournal.damagedMessage) }
            if history.isHalted { return (nil, [], PluginJournal.haltedMessage) }
            let prefs = PluginPrefs.load(d.env)
            guard prefs.prefs != nil else { return (nil, [], PluginPrefs.unreadableMessage) }
            guard PluginCLI.isSupported(version) else { return (nil, [], PluginCLI.tooOldMessage) }
            let drift = PluginDrift.compute(PluginWorld.read(d.env), context: .current(prefs: prefs, history: history, cliVersion: version))
            guard let key = PluginFingerprintKey.load(d.env, create: true) else {
                return (nil, [], "Ornetic couldn't create its settings fingerprint key.")
            }
            guard let draft = PluginDrafts.build(drift, updates: true, key: key).first(where: { $0.group.id == groupId }) else {
                return (nil, [], "Nothing to install or update right now.")
            }
            guard let plan = draft.plan(now: Date()) else {
                return (nil, draft.skipped, "Nothing Ornetic can install or update here right now.")
            }
            do { try plan.save(d.env) } catch { return (nil, [], Copy.scrub(error.localizedDescription)) }
            return (plan.id, draft.skipped, nil)
        }
        if let id = out.planId {
            pluginRun = PluginRunState(planId: id, notes: out.notes)
            sheet = .plugins(id)
        } else {
            show(message: ([out.error ?? ""] + out.notes).filter { !$0.isEmpty }.joined(separator: "\n"))
        }
    }

    /// The review sheet's Install: runs the plan's steps that can still run, through the same path as `pdctl apply`
    /// (it waits up to 240 seconds for another plugin change to finish). The sheet stays open with what each step said.
    public func installPlugins(_ planId: String) async {
        guard !busy, let row = pluginSnapshot.plan(planId) else { return }
        clearError()
        let steps = row.steps.filter { $0.state.isRunnable }.map(\.step.stepId)
        guard !steps.isEmpty else { return }
        let version = pluginSnapshot.cliVersion
        pluginRun.planId = planId
        pluginRun.progress = [:]
        pluginRun.running = true
        pluginRun.ran = false
        let report = await pluginWork { [weak self] d -> PluginPlanRunner.ApplyReport in
            let runner = PluginPlanRunner(env: d.env, claude: d.runner, cliVersion: version)
            return runner.apply(planId: planId, stepIds: steps, waiting: {
                Task { @MainActor in self?.pluginRun.waiting = true }
            }, progress: { r in
                Task { @MainActor in
                    self?.pluginRun.waiting = false
                    self?.pluginRun.progress[r.stepId] = r.message
                }
            })
        }
        pluginRun.running = false
        pluginRun.waiting = false
        pluginRun.ran = true
        let after = pluginSnapshot.plan(planId)
        let done = after?.steps.filter { steps.contains($0.step.stepId) && $0.state == .finished }.count ?? 0
        var problems: [String] = []
        if let e = report.error { problems.append(Copy.scrub(e)) }
        if report.halted { problems.append(PluginJournal.haltedMessage) }
        problems += report.recoveryNotes.map(Copy.scrub)
        if problems.isEmpty, done == steps.count {
            announce(done == 1 ? "Done: 1 step." : "Done: \(done) steps.")
            if sheet == .plugins(planId) { sheet = nil }
        } else {
            let left = steps.count - done
            if problems.isEmpty { problems.append(left == 1 ? "1 step didn't finish." : "\(left) steps didn't finish.") }
            show(message: problems.joined(separator: "\n"))
        }
    }

    /// The review sheet's Cancel: steps that haven't run never will.
    public func cancelPlugins(_ planId: String) async {
        guard !busy else { return }
        clearError()
        let ran = pluginRun.ran && pluginRun.planId == planId
        let error = ran ? nil : await pluginWork { d in PluginRecovery.cancel(d.env, planId: planId) }
        if let error { show(message: Copy.scrub(error)); return }
        if sheet == .plugins(planId) { sheet = nil }
        pluginRun = PluginRunState()
    }

    /// A step went stale: cancel this plan and review the same settings file again.
    public func reviewPluginsAgain(_ planId: String) async {
        guard !busy, let row = pluginSnapshot.plan(planId) else { return }
        clearError()
        if let error = await pluginWork({ d in PluginRecovery.cancel(d.env, planId: planId) }) {
            show(message: Copy.scrub(error))
            return
        }
        sheet = nil
        await reviewPlugins(groupId: row.plan.groupId)
    }

    // MARK: Checks

    /// Asks Claude to check each marketplace on the list, folder by folder. Stops if plugin files change underneath.
    public func checkPluginUpdates() async {
        guard !busy else { return }
        clearError()
        let version = pluginSnapshot.cliVersion
        let lines = await pluginWork { d -> [String] in
            guard let prefs = PluginPrefs.load(d.env).prefs else { return [PluginPrefs.unreadableMessage] }
            var problems: [String] = []
            for e in PluginCheckTargets.list(PluginWorld.read(d.env), prefs: prefs) {
                guard case .check(let m, let mk) = e else { continue }
                let r = PluginChecks.run(d.env, claude: d.runner, cliVersion: version, memberKey: m.key, marketplace: mk)
                if r.status != .ok { problems.append("\(m.name), \(mk): " + Copy.scrub(PluginCtl.checkText(r))) }
                if r.status == .unexpected || (r.status == nil && r.error != nil) { break }
            }
            return problems
        }
        if lines.isEmpty { announce("Checked for plugin updates.") } else { show(message: lines.joined(separator: "\n")) }
    }

    /// "Check Again" on a plugin that needs options entered.
    public func checkPluginSetup(_ pair: PairKey) async {
        guard !busy else { return }
        clearError()
        let version = pluginSnapshot.cliVersion
        let checked = await pluginWork { d in
            PluginRecovery.runSetupChecks(d.env, claude: d.runner, cliVersion: version, readWorld: { PluginWorld.read($0) },
                                          now: Date.init, only: [pair])
        }
        if checked.isEmpty { show(message: "Ornetic couldn't check the options for \(pair.plugin.name) now. Try again later.") }
    }

    // MARK: Preferences

    public func setPluginAuto(install: Bool? = nil, update: Bool? = nil) {
        updatePluginPrefs {
            if let install { $0.autoInstall = install }
            if let update { $0.autoUpdate = update }
        }
    }

    /// "Keep plugins in sync" for one folder.
    public func setPluginSync(_ memberKey: String, on: Bool) {
        updatePluginPrefs { if on { $0.syncOff.remove(memberKey) } else { $0.syncOff.insert(memberKey) } }
    }

    private func updatePluginPrefs(_ change: (inout PluginPrefs) -> Void) {
        clearError()
        ownChangeAt = now()
        do { try PluginPrefs.update(env, change) } catch { show(error) }
        Task { await refresh() }
    }

    public func askResetPluginPrefs() {
        ask = Ask(confirmation: PluginSyncSnapshot.resetConfirmation) { [weak self] in
            guard let self else { return }
            do { try PluginPrefs.reset(self.env) } catch { self.show(error) }
            await self.refresh()
        }
    }

    // MARK: Stopped sync

    /// The Halted banner's button: the user has checked the plugins it names.
    public func askResumePluginSync() {
        ask = Ask(confirmation: pluginSnapshot.resumeConfirmation) { [weak self] in
            guard let self else { return }
            if let e = await self.pluginWork({ d in PluginRecovery.clearHalt(d.env) }) { self.show(message: Copy.scrub(e)) }
            else { self.announce("Plugin sync resumed.") }
        }
    }

    /// The History damaged banner's button: keeps the old file next to a new, empty one.
    public func askStartNewPluginHistory() {
        ask = Ask(confirmation: PluginSyncSnapshot.newHistoryConfirmation) { [weak self] in
            guard let self else { return }
            let error = await self.pluginWork { d -> String? in
                let a = AppLock.acquire(d.env, deadline: AppLock.userDeadline)
                guard let lock = a.lock else { return AppLock.message(a) }
                defer { lock.release() }
                do { try PluginJournal.startNewLocked(d.env, now: Date()) } catch { return error.localizedDescription }
                return nil
            }
            if let error { self.show(message: Copy.scrub(error)) } else { self.announce("Started a new plugin history file.") }
        }
    }

    /// Ornetic's plugin working folder, which must be empty.
    public func revealPluginCwd() {
        let cwd = env.pluginCwd
        reveal(FileOps.entryExists(cwd) ? cwd : cwd.deletingLastPathComponent())
    }

    /// The new account's notice: open the Plugins page.
    public func openPluginsFromNotice() {
        pluginNoticeSlug = nil
        go(.item(.page(.plugins)))
    }

    public func dismissPluginNotice() { pluginNoticeSlug = nil }
}

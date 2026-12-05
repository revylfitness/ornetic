import Foundation
import Testing
@testable import ProfileKit

/// Crash recovery, cancel, halts, setup checks and update checks (plan §2.4, §2.6, §2.7.5, §2.7.6, §2.13).
@Suite struct PluginRecoveryTests {
    typealias CP = PluginFixture.CatalogPlugin

    static let a = PluginID.of("a@m")
    static let b = PluginID.of("b@m")

    // MARK: Simulated crashes

    enum CrashPoint { case beforeSpawn, afterEffect }

    final class Snapshot: @unchecked Sendable { var data: Data? }

    /// Runs `plan`, then puts the journal back the way it was when the install or update reached `point`: as if Ornetic
    /// stopped there and left the child's work (or lack of it) behind.
    static func crash(_ r: PluginRun, _ plan: PluginPlan, at point: CrashPoint) throws {
        let snap = Snapshot()
        let hook: ([String], ConfigTarget) -> Void = { [r] args, _ in
            if (args[1] == "install" || args[1] == "update"), snap.data == nil { snap.data = r.journalData }
        }
        switch point {
        case .beforeSpawn: r.fake.beforeSpawn = hook
        case .afterEffect: r.fake.afterEffect = hook
        }
        r.apply(plan)
        r.fake.beforeSpawn = nil
        r.fake.afterEffect = nil
        try #require(snap.data).write(to: r.env.pluginJournalFile)
    }

    /// Recovers, then recovers again and checks the second pass wrote nothing.
    static func recoverTwice(_ r: PluginRun, sourceLocation: SourceLocation = #_sourceLocation) -> PluginRecovery.Outcome {
        let first = r.recover()
        let after = r.journalData
        #expect(r.recover() == .done([]), sourceLocation: sourceLocation)
        #expect(r.journalData == after, sourceLocation: sourceLocation)
        return first
    }

    static func installs(_ r: PluginRun) -> Int { r.fake.pluginCalls.filter { $0.args[1] == "install" }.count }

    @Test func nothingOpenMeansNothingWritten() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        #expect(r.recover() == .done([]))
        #expect(r.journalData.isEmpty)
        #expect(r.apply(plan).ok)
    }

    @Test func stoppedBeforeTheChildRanSettlesAsNoEffect() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        r.fake.applyEffect = false
        try Self.crash(r, plan, at: .beforeSpawn)
        #expect(r.types == ["intent"])

        #expect(Self.recoverTwice(r) == .done([]))
        let res = try #require(r.results.first)
        #expect(res.status == .failed)
        #expect(res.reason == PJReason.noEffect)
        #expect(res.note == nil)
        #expect(r.history.stepState(plan.id, "s1") == .failed)
        #expect(!r.history.isHalted)
        // Recovery never runs a command; a retry does.
        #expect(Self.installs(r) == 1)
        r.fake.applyEffect = nil
        #expect(r.apply(plan).ok)
        #expect(Self.installs(r) == 2)
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
    }

    @Test func stoppedAfterTheChangeSettlesAsDone() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Self.crash(r, plan, at: .afterEffect)
        #expect(r.types == ["intent", "started"])

        #expect(Self.recoverTwice(r) == .done(["a: \(PluginStepText.finishedElsewhereInstall)"]))
        let res = try #require(r.results.first)
        #expect(res.status == .done)
        #expect(res.note == PluginStepText.finishedElsewhereInstall)
        #expect(res.effects?.added == [Self.a])
        #expect(res.settingsAfter == (try r.settingsView()))
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
        // A recovered install still gets its setup check.
        #expect(r.history.pendingSetup == [PairKey(member: r.memberKey(), plugin: Self.a)])
        #expect(Self.installs(r) == 1)
    }

    @Test func stoppedAfterAChildThatChangedNothingSettlesAsNoEffect() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        r.fake.applyEffect = false
        try Self.crash(r, plan, at: .afterEffect)
        #expect(Self.recoverTwice(r) == .done([]))
        #expect(r.results.map(\.status) == [.failed])
        #expect(r.results.first?.reason == PJReason.noEffect)
    }

    @Test func recoveredUpdateSaysUpdated() throws {
        let r = try PluginRun(plugins: [CP("a", version: "1.1.0")])
        try r.fx.install("a@m", in: nil, version: "1.0.0", manifest: ["name": "a", "version": "1.0.0"])
        let plan = try r.installPlan(kind: .update)
        try Self.crash(r, plan, at: .afterEffect)
        #expect(Self.recoverTwice(r) == .done(["a: \(PluginStepText.finishedElsewhereUpdate)"]))
        #expect(r.results.first?.status == .done)
    }

    @Test func applyRecoversFirstAndReportsIt() throws {
        let r = try PluginRun(plugins: [CP("a"), CP("b")], enabled: ["a@m": true, "b@m": true])
        let first = try r.installPlan()
        try Self.crash(r, first, at: .afterEffect)
        let second = try r.plan([r.step("s1", "b@m")])
        let rep = r.apply(second)
        #expect(rep.ok, "\(rep)")
        #expect(rep.recoveryNotes == ["a: \(PluginStepText.finishedElsewhereInstall)"])
        #expect(r.history.status(first, now: r.clock.now) == .applied)
        #expect(r.history.status(second, now: r.clock.now) == .applied)
    }

    @Test func betweenStepsNothingIsOpen() throws {
        let r = try PluginRun(plugins: [CP("a"), CP("b")], enabled: ["a@m": true, "b@m": true])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "b@m")])
        #expect(r.apply(plan, ["s1"]).ok)
        let before = r.journalData
        #expect(r.recover() == .done([]))
        #expect(r.journalData == before)
        #expect(r.apply(plan, ["s2"]).ok)
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
    }

    @Test func missingKeyLeavesItUnresolved() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Self.crash(r, plan, at: .afterEffect)
        try FileManager.default.removeItem(at: r.env.pluginFingerprintKey)
        #expect(Self.recoverTwice(r) == .done([]))
        let res = try #require(r.results.first)
        #expect(res.status == .unresolved)
        #expect(res.reason == PJReason.keyMissing)
        #expect(r.history.isHalted)
        #expect(r.history.stepState(plan.id, "s1") == .halted)
        // Recovery never makes a new key.
        #expect(!FileManager.default.fileExists(atPath: r.env.pluginFingerprintKey.path))
    }

    @Test func replacedFolderLeavesItUnresolved() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Self.crash(r, plan, at: .afterEffect)
        let dir = r.fx.pluginsDir(nil)
        let old = dir.deletingLastPathComponent().appendingPathComponent("plugins-old")
        try FileManager.default.moveItem(at: dir, to: old)
        try FileManager.default.copyItem(at: old, to: dir)
        #expect(Self.recoverTwice(r) == .done([]))
        #expect(r.results.first?.status == .unresolved)
        #expect(r.results.first?.reason == PJReason.folderChanged)
        #expect(r.history.isHalted)
    }

    // MARK: Still running

    @Test func liveChildMeansWaitAndWriteNothing() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Self.crash(r, plan, at: .afterEffect)
        let before = r.journalData
        let pid = r.fake.spawnPid

        #expect(r.recover(.alive()) == .waiting(pid))
        #expect(PluginRecovery.cancel(r.env, planId: plan.id, readWorld: r.readWorld, now: r.nowFn, deadline: 1,
                                      liveness: .alive()) == PluginRecovery.waitingMessage(pid))
        let check = PluginChecks.run(r.env, claude: r.fake, cliVersion: r.cliVersion, memberKey: r.memberKey(), marketplace: "m",
                                     readWorld: r.readWorld, now: r.nowFn, deadline: 1, liveness: .alive())
        #expect(check.error == PluginRecovery.waitingMessage(pid))
        #expect(check.status == nil)
        #expect(r.journalData == before)
        #expect(!r.fake.pluginCalls.contains { $0.args[1] == "marketplace" })
    }

    @Test func reusedPidDoesNotBlock() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        // A pid that's alive, so a real start time is recorded.
        r.fake.spawnPid = getpid()
        try Self.crash(r, plan, at: .afterEffect)
        let started = try #require(r.entries.compactMap { if case .started(let s) = $0 { s } else { nil } }.first)
        #expect(started.startTime != 0)

        // Same start time, or one that can't be read: still that child.
        #expect(r.recover(.alive(startTime: started.startTime)) == .waiting(getpid()))
        #expect(r.recover(.alive(startTime: nil)) == .waiting(getpid()))
        #expect(r.results.isEmpty)
        // Another start time: the pid belongs to something else now.
        #expect(r.recover(.alive(startTime: 1)) == .done(["a: \(PluginStepText.finishedElsewhereInstall)"]))
        #expect(r.results.map(\.status) == [.done])
    }

    @Test func unknownStartTimeAlwaysWaitsWhileAlive() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Self.crash(r, plan, at: .afterEffect)
        // The fake's pid has no start time, so 0 is recorded and any live group with that pid counts.
        #expect(r.recover(.alive(startTime: 1)) == .waiting(r.fake.spawnPid))
    }

    // MARK: Cancel

    @Test func cancelRecoversFirst() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Self.crash(r, plan, at: .afterEffect)
        #expect(PluginRecovery.cancel(r.env, planId: plan.id, readWorld: r.readWorld, now: r.nowFn, deadline: 1, liveness: .dead) == nil)
        #expect(r.types == ["intent", "started", "result", "cancel"])
        // The step finished before the cancel landed, so the plan counts as applied.
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
        let before = r.journalData
        #expect(PluginRecovery.cancel(r.env, planId: plan.id, readWorld: r.readWorld, now: r.nowFn, deadline: 1, liveness: .dead) == nil)
        #expect(r.journalData == before)
    }

    @Test func cancelUnknownPlan() throws {
        let r = try PluginRun()
        #expect(PluginRecovery.cancel(r.env, planId: "pp-nope", readWorld: r.readWorld, now: r.nowFn, deadline: 1, liveness: .dead)
                == "No plugin plan pp-nope.")
        #expect(r.journalData.isEmpty)
    }

    // MARK: Halts

    @Test func clearingAHaltAcknowledgesTheStep() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        r.fake.reply = .otherId("b@m")
        let rep = r.apply(plan)
        #expect(rep.halted)
        #expect(r.history.stepState(plan.id, "s1") == .halted)
        #expect(r.history.status(plan, now: r.clock.now) == .failed)

        #expect(PluginRecovery.clearHalt(r.env, now: r.nowFn, deadline: 1) == nil)
        #expect(r.types.last == "haltCleared")
        #expect(!r.history.isHalted)
        #expect(r.history.stepState(plan.id, "s1") == .acknowledged)
        #expect(r.history.status(plan, now: r.clock.now) == .partial)
        // An acknowledged step isn't run again.
        #expect(!r.history.stepState(plan.id, "s1").isRunnable)

        let before = r.journalData
        #expect(PluginRecovery.clearHalt(r.env, now: r.nowFn, deadline: 1) == nil)
        #expect(r.journalData == before)
    }

    @Test func clearingOnlyCoversHaltsThatExistedThen() throws {
        let r = try PluginRun()
        r.fake.reply = .otherId("b@m")
        r.apply(try r.installPlan())
        #expect(PluginRecovery.clearHalt(r.env, now: r.nowFn, deadline: 1) == nil)
        // A new halt after the clear halts again.
        let halt = PJResult(attemptId: "pa-new", planId: "pp-other", stepId: "s1", origin: .manual, kind: .install,
                            memberKey: r.memberKey(), plugin: Self.a, status: .unresolved, reason: PJReason.postcondition)
        try PluginJournal.append(r.env, .result(halt), at: r.clock.now)
        #expect(r.history.isHalted)
        #expect(r.history.halting.map(\.attemptId) == ["pa-new"])
    }

    // MARK: Setup checks

    func runSetupChecks(_ r: PluginRun, only: Set<PairKey>? = nil) -> [PJSetupCheck] {
        PluginRecovery.runSetupChecks(r.env, claude: r.fake, cliVersion: r.cliVersion, readWorld: r.readWorld, now: r.nowFn,
                                      only: only, lockDeadline: 1)
    }

    /// Installs with `configure` failing to start, so the setup check stays queued.
    func installLeavingSetupQueued(_ r: PluginRun) throws -> PluginPlan {
        let plan = try r.installPlan()
        r.fake.afterEffect = { [r] args, _ in
            if args[1] == "install" { r.fake.pluginThrows = PDError.io("claude went away") }
        }
        #expect(r.apply(plan).ok)
        r.fake.afterEffect = nil
        r.fake.pluginThrows = nil
        return plan
    }

    @Test func setupCheckThatCannotRunStaysQueued() throws {
        let r = try PluginRun()
        _ = try installLeavingSetupQueued(r)
        #expect(r.setupChecks.isEmpty)
        let pair = PairKey(member: r.memberKey(), plugin: Self.a)
        #expect(r.history.pendingSetup == [pair])

        let written = runSetupChecks(r)
        #expect(written.map(\.plugin) == [Self.a])
        #expect(r.setupChecks.first?.keys == ["region"])
        #expect(r.history.pendingSetup.isEmpty)
        #expect(runSetupChecks(r).isEmpty)
    }

    @Test func setupCheckTimeoutCountsAsUnavailable() throws {
        let r = try PluginRun()
        r.fake.configureTimedOut = true
        #expect(r.apply(try r.installPlan()).ok)
        let s = try #require(r.setupChecks.first)
        #expect(s.unavailable)
        #expect(s.keys == nil)
        #expect(r.history.pendingSetup.isEmpty)
    }

    @Test func unreadableConfigureOutputKeepsNothing() throws {
        let r = try PluginRun()
        r.fake.configureStdout = "Configure: token=\(FakeClaude.secretValue)\n"
        #expect(r.apply(try r.installPlan()).ok)
        #expect(r.setupChecks.map(\.unavailable) == [true])
        #expect(!r.journalText.contains("SECRET"))
    }

    @Test func setupChecksWaitWhileHaltedOrSyncOff() throws {
        let r = try PluginRun()
        _ = try installLeavingSetupQueued(r)
        let calls = r.fake.pluginCalls.count

        let halt = PJResult(attemptId: "pa-x", planId: "pp-other", stepId: "s1", origin: .manual, kind: .install,
                            memberKey: r.memberKey(), plugin: Self.b, status: .unexpected, reason: PJReason.postcondition)
        try PluginJournal.append(r.env, .result(halt), at: r.clock.now)
        let before = r.journalData
        #expect(runSetupChecks(r).isEmpty)
        #expect(r.journalData == before)
        #expect(r.fake.pluginCalls.count == calls)

        #expect(PluginRecovery.clearHalt(r.env, now: r.nowFn, deadline: 1) == nil)
        try r.setPrefs { $0.syncOff = [r.memberKey()] }
        #expect(runSetupChecks(r).isEmpty)
        #expect(r.fake.pluginCalls.count == calls)
        #expect(r.history.pendingSetup.count == 1)

        try r.setPrefs { $0.syncOff = [] }
        #expect(runSetupChecks(r).count == 1)
    }

    @Test func setupChecksNeedASupportedCLI() throws {
        let r = try PluginRun()
        _ = try installLeavingSetupQueued(r)
        r.cliVersion = "2.1.0"
        #expect(runSetupChecks(r).isEmpty)
        #expect(r.history.pendingSetup.count == 1)
    }

    @Test func onlyChecksTheNamedPairs() throws {
        let r = try PluginRun(plugins: [CP("a", dependencies: ["b"]), CP("b")], enabled: ["a@m": true])
        _ = try installLeavingSetupQueued(r)
        let pa = PairKey(member: r.memberKey(), plugin: Self.a), pb = PairKey(member: r.memberKey(), plugin: Self.b)
        #expect(r.history.pendingSetup == [pa, pb])
        #expect(runSetupChecks(r, only: [pb]).map(\.plugin) == [Self.b])
        #expect(r.history.pendingSetup == [pa])
    }

    // MARK: Update checks

    func check(_ r: PluginRun, _ m: String = "m", in name: String? = nil, liveness: PluginLiveness = .dead) -> PluginChecks.Report {
        PluginChecks.run(r.env, claude: r.fake, cliVersion: r.cliVersion, memberKey: r.memberKey(name), marketplace: m,
                         readWorld: r.readWorld, now: r.nowFn, deadline: 1, liveness: liveness)
    }

    @Test func checkThatChangesNothing() throws {
        let r = try PluginRun()
        let rep = check(r)
        #expect(rep.error == nil)
        #expect(rep.status == .ok)
        #expect(rep.code == nil)
        #expect(rep.revisionBefore?.value == PluginFixture.commitA)
        #expect(rep.revisionAfter == rep.revisionBefore)

        let call = try #require(r.fake.pluginCalls.first)
        #expect(call.args == ["plugin", "marketplace", "update", "m", "--json"])
        #expect(call.target == .defaultProfile)
        #expect(call.lockFD != nil)
        #expect(r.types == ["checkIntent", "started", "check"])
        #expect(r.history.check(member: r.memberKey(), marketplace: "m")?.check.status == .ok)
        #expect(!r.history.isHalted)
    }

    @Test func checkSeesANewRevision() throws {
        let r = try PluginRun()
        r.fake.checkEffect = { [r] in
            try? r.fx.setRevision(.looseRef(PluginFixture.commitB), clone: r.fx.clonePath("m", in: nil))
        }
        let rep = check(r)
        #expect(rep.status == .ok)
        #expect(rep.revisionBefore?.value == PluginFixture.commitA)
        #expect(rep.revisionAfter?.value == PluginFixture.commitB)
        #expect(r.checks.first?.revisionAfter?.value == PluginFixture.commitB)
    }

    @Test func checkFailuresDoNotHalt() throws {
        let exit = try PluginRun()
        exit.fake.checkStatus = 3
        let failed = check(exit)
        #expect(failed.status == .failed)
        #expect(failed.code == "exit 3")
        #expect(failed.error == nil)
        #expect(!exit.history.isHalted)

        let timeout = try PluginRun()
        timeout.fake.checkTimedOut = true
        #expect(check(timeout).code == "timeout")
        #expect(timeout.types == ["checkIntent", "started", "check"])

        let notRun = try PluginRun()
        notRun.fake.pluginThrows = PDError.io("no claude")
        let rep = check(notRun)
        #expect(rep.status == .failed)
        #expect(rep.code == "notRun")
        #expect(notRun.types == ["checkIntent", "check"])
        #expect(!notRun.history.isHalted)
    }

    @Test func checkThatChangesSettingsHalts() throws {
        let r = try PluginRun()
        r.fake.checkEffect = { [r] in
            var s = r.settings()
            s["enabledPlugins"] = ["a@m": true, "b@m": true]
            try? r.writeSettings(s)
        }
        let rep = check(r)
        #expect(rep.status == .unexpected)
        #expect(rep.code == nil)
        #expect(rep.error == PluginChecks.unexpectedMessage)
        #expect(r.history.isHalted)
        #expect(r.history.halting.first?.marketplace == "m")
        #expect(r.history.halting.first?.reason == "check")

        r.fake.checkEffect = nil
        #expect(check(r).error == PluginJournal.haltedMessage)
        #expect(PluginRecovery.clearHalt(r.env, now: r.nowFn, deadline: 1) == nil)
        #expect(check(r).status == .ok)
    }

    @Test func checkThatChangesRecordsHalts() throws {
        let r = try PluginRun()
        r.fake.checkEffect = { [r] in try? r.fx.install("a@m", in: nil, version: "1.0.0") }
        #expect(check(r).status == .unexpected)
        #expect(r.history.isHalted)
    }

    @Test func checkRefusalsWriteNothing() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.syncOff = [r.memberKey()] }
        #expect(check(r).error == "Plugin sync is off for this folder.")
        try r.setPrefs { $0.syncOff = [] }
        #expect(check(r, builtInDirectoryMarketplace).error == "Claude checks its built-in directory itself.")
        #expect(check(r, "../m").error == "That isn't a marketplace name Ornetic can check.")
        #expect(check(r, "zz").error == "Ornetic can't find a copy of zz it can check in this folder.")
        r.cliVersion = nil
        #expect(check(r).error == PluginCLI.tooOldMessage)
        r.cliVersion = "2.1.400"
        try FileManager.default.removeItem(at: r.fx.configFile(nil))
        #expect(check(r).error?.contains("Start Claude") == true)

        #expect(r.journalData.isEmpty)
        #expect(r.fake.pluginCalls.isEmpty)
    }

    @Test func checkRefusesACloneSharedWithAFolderThatIsOff() throws {
        let r = try PluginRun(names: [nil, "w"])
        try r.fx.know("m", in: "w", source: PluginScene.mSource, installLocation: r.fx.clonePath("m", in: nil).path)
        #expect(r.memberKey("w") != r.memberKey())
        try r.setPrefs { $0.syncOff = [r.memberKey("w")] }
        #expect(check(r).error == "This copy of m is shared with a folder whose plugin sync is off.")
        #expect(r.journalData.isEmpty)
        try r.setPrefs { $0.syncOff = [] }
        #expect(check(r).status == .ok)
    }

    // MARK: Interrupted checks

    /// Runs a check but keeps the journal as it was while the command ran.
    func interruptedCheck(_ r: PluginRun) throws {
        let snap = Snapshot()
        r.fake.checkEffect = { [r] in snap.data = r.journalData }
        _ = check(r)
        r.fake.checkEffect = nil
        try #require(snap.data).write(to: r.env.pluginJournalFile)
        #expect(r.types == ["checkIntent", "started"])
    }

    @Test func interruptedCheckSettlesAsFailed() throws {
        let r = try PluginRun()
        try interruptedCheck(r)
        #expect(Self.recoverTwice(r) == .done([]))
        let c = try #require(r.checks.first)
        #expect(c.status == .failed)
        #expect(c.code == "interrupted")
        #expect(c.revisionAfter?.value == PluginFixture.commitA)
        #expect(!r.history.isHalted)
    }

    @Test func interruptedCheckWithChangedSettingsHalts() throws {
        let r = try PluginRun()
        try interruptedCheck(r)
        var s = r.settings()
        s["enabledPlugins"] = [:]
        try r.writeSettings(s)
        #expect(Self.recoverTwice(r) == .done([]))
        #expect(r.checks.first?.status == .unexpected)
        #expect(r.history.isHalted)
    }

    @Test func interruptedCheckWithoutTheKeyHalts() throws {
        let r = try PluginRun()
        try interruptedCheck(r)
        try FileManager.default.removeItem(at: r.env.pluginFingerprintKey)
        #expect(Self.recoverTwice(r) == .done([]))
        #expect(r.checks.first?.status == .unexpected)
        #expect(r.history.isHalted)
    }

    @Test func liveCheckMeansWait() throws {
        let r = try PluginRun()
        try interruptedCheck(r)
        let before = r.journalData
        #expect(r.recover(.alive()) == .waiting(r.fake.spawnPid))
        #expect(r.journalData == before)
    }
}

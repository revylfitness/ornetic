import Foundation
import Testing
@testable import ProfileKit

/// The plugin plan runner against the fake CLI (plan §2.7.4, §2.8, §2.13).
@Suite struct PluginRunnerTests {
    typealias CP = PluginFixture.CatalogPlugin
    typealias Outcome = PluginPlanRunner.StepReport.Outcome

    static let a = PluginID.of("a@m")
    static let b = PluginID.of("b@m")

    /// a needs b; only a is turned on.
    static func withDependency(names: [String?] = [nil]) throws -> PluginRun {
        try PluginRun(names: names, plugins: [CP("a", dependencies: ["b"]), CP("b")], enabled: ["a@m": true])
    }

    // MARK: Done

    @Test func installWithConsentedDependency() throws {
        let r = try Self.withDependency()
        let plan = try r.installPlan()
        #expect(plan.steps[0].allowedDelta == [Self.b])
        let rep = r.apply(plan)
        #expect(rep.ok, "\(rep)")
        #expect(rep.steps.map(\.outcome) == [.result(.done, reason: nil)])
        #expect(rep.steps[0].message == "Installed.")

        let res = try #require(r.results.first)
        #expect(res.status == .done)
        #expect(res.effects?.added == [Self.a, Self.b])
        #expect(res.effects?.listChanged == ["b@m"])
        #expect(res.settingsAfter == (try r.settingsView()))
        #expect(r.settings()["enabledPlugins"] == ["a@m": true, "b@m": true])
        #expect(r.record("a@m")?.version == "1.0.0")
        #expect(r.record("b@m")?.version == "1.0.0")

        // The install ran once, as the default account, holding the lock on fd 3.
        let install = r.fake.pluginCalls.filter { $0.args[1] == "install" }
        #expect(install.count == 1)
        #expect(install[0].args == ["plugin", "install", "a@m", "-s", "user", "--json"])
        #expect(install[0].target == .defaultProfile)
        #expect(install[0].lockFD != nil)

        // Intent, started (unknown pid start time = 0), result, then one setup check per installed plugin.
        #expect(r.types == ["intent", "started", "result", "setupCheck", "setupCheck"])
        let intent = try #require(r.intents.first)
        #expect(intent.allowedDelta == [Self.b])
        #expect(intent.consentIds == [Self.b])
        let started = r.entries.compactMap { if case .started(let s) = $0 { s } else { nil } }
        #expect(started.first?.pid == r.fake.spawnPid)
        #expect(started.first?.startTime == 0)
        #expect(Set(r.setupChecks.map(\.plugin)) == [Self.a, Self.b])
        #expect(r.setupChecks.allSatisfy { $0.keys == ["region"] && !$0.unavailable })
        let configure = r.fake.pluginCalls.filter { $0.args[1] == "configure" }
        #expect(configure.count == 2)
        #expect(configure.allSatisfy { $0.lockFD == nil })
        #expect(r.history.pendingSetup.isEmpty)
        #expect(!r.journalText.contains("SECRET"))
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
    }

    @Test func prefixedOutputStillCounts() throws {
        let r = try PluginRun()
        r.fake.reply = .prefixed
        let rep = r.apply(try r.installPlan())
        #expect(rep.steps.map(\.outcome) == [.result(.done, reason: nil)])
        #expect(r.results.first?.note == nil)
    }

    @Test func automaticStepThatTurnsOnADependencyHalts() throws {
        let r = try Self.withDependency()
        try r.setPrefs { $0.autoInstall = true }
        let plan = try r.installPlan(origin: .auto)
        #expect(plan.steps[0].allowedDelta.isEmpty)
        let rep = r.apply(plan)
        #expect(rep.steps.map(\.outcome) == [.result(.unexpected, reason: PJReason.postcondition)])
        #expect(rep.halted)
        #expect(r.history.isHalted)
        #expect(r.intents.first?.allowedDelta == [])
        // Halted: no setup checks run.
        #expect(r.setupChecks.isEmpty)
    }

    @Test func update() throws {
        let r = try PluginRun(plugins: [CP("a", version: "1.1.0")])
        try r.fx.install("a@m", in: nil, version: "1.0.0", manifest: ["name": "a", "version": "1.0.0"])
        let plan = try r.installPlan(kind: .update)
        let rep = r.apply(plan)
        #expect(rep.steps.map(\.outcome) == [.result(.done, reason: nil)])
        #expect(rep.steps[0].message == "Updated.")
        let res = try #require(r.results.first)
        #expect(res.effects?.changed == [Self.a])
        #expect(res.effects?.listChanged == [])
        #expect(res.updateOutcome == "updated")
        #expect(res.oldVersion == "1.0.0")
        #expect(res.newVersion == "1.1.0")
        #expect(r.record("a@m")?.version == "1.1.0")
        #expect(r.fake.pluginCalls.first?.args == ["plugin", "update", "a@m", "-s", "user", "--json"])
    }

    @Test func alreadyThereIsNoChange() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        let rep = r.apply(plan)
        #expect(rep.ok)
        #expect(rep.steps.map(\.outcome) == [.result(.noChange, reason: nil)])
        #expect(rep.steps[0].message == "Claude installed it already.")
        #expect(r.types == ["result"])
        #expect(r.results[0].settingsAfter == (try r.settingsView()))
        #expect(r.fake.pluginCalls.isEmpty)
    }

    @Test func unrelatedSettingsKeyStillRuns() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        var s = r.settings()
        s["theme"] = "dark"
        try r.writeSettings(s)
        #expect(r.apply(plan).steps.map(\.outcome) == [.result(.done, reason: nil)])
    }

    // MARK: Transient refusals write nothing

    func expectTransient(_ r: PluginRun, _ plan: PluginPlan, _ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let before = r.journalData
        let rep = r.apply(plan)
        #expect(rep.steps.map(\.outcome) == [.transient], sourceLocation: sourceLocation)
        #expect(rep.steps.first?.message.contains(text) == true, "\(rep.steps.first?.message ?? "-")", sourceLocation: sourceLocation)
        #expect(r.journalData == before, sourceLocation: sourceLocation)
        #expect(r.fake.pluginCalls.isEmpty, sourceLocation: sourceLocation)
        #expect(!rep.ok, sourceLocation: sourceLocation)
    }

    @Test func refusesCancelled() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        #expect(PluginRecovery.cancel(r.env, planId: plan.id, readWorld: r.readWorld, now: r.nowFn, deadline: 1, liveness: .dead) == nil)
        #expect(r.types == ["cancel"])
        expectTransient(r, plan, "cancelled")
        #expect(r.history.status(plan, now: r.clock.now) == .cancelled)
    }

    @Test func refusesExpired() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        r.clock.now += PluginPlan.ttl + 3600
        expectTransient(r, plan, "more than a day old")
        #expect(r.history.status(plan, now: r.clock.now) == .expired)
    }

    @Test func automaticPlansDoNotExpire() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        let plan = try r.installPlan(origin: .auto)
        r.clock.now += PluginPlan.ttl + 3600
        #expect(r.apply(plan).steps.map(\.outcome) == [.result(.done, reason: nil)])
    }

    @Test func refusesSyncOff() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try r.setPrefs { $0.syncOff = [r.memberKey()] }
        expectTransient(r, plan, "sync is off")
    }

    @Test func refusesAutomaticWithSwitchOff() throws {
        let r = try PluginRun()
        let plan = try r.installPlan(origin: .auto)
        expectTransient(r, plan, "Automatic plugin installs are off")
        let u = try PluginRun(plugins: [CP("a", version: "1.1.0")])
        try u.fx.install("a@m", in: nil, version: "1.0.0")
        try u.setPrefs { $0.autoInstall = true }
        expectTransient(u, try u.installPlan(kind: .update, origin: .auto), "Automatic plugin updates are off")
    }

    @Test func refusesWhileHalted() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let halt = PJResult(attemptId: "pa-x", planId: "pp-other", stepId: "s1", origin: .manual, kind: .install,
                            memberKey: r.memberKey(), plugin: Self.a, status: .unexpected, reason: PJReason.postcondition)
        try PluginJournal.append(r.env, .result(halt), at: r.clock.now)
        expectTransient(r, plan, PluginJournal.haltedMessage)
        // Clearing the halt lets it run.
        #expect(PluginRecovery.clearHalt(r.env, now: r.nowFn, deadline: 1) == nil)
        #expect(!r.history.isHalted)
        #expect(r.apply(plan).ok)
    }

    @Test func refusesAutomaticWhenManaged() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        r.managed = true
        expectTransient(r, try r.installPlan(origin: .auto), PluginPolicy.managedMessage)
        // Manual steps aren't affected.
        #expect(r.apply(try r.installPlan()).ok)
    }

    @Test func refusesOldOrUnknownCLI() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        r.cliVersion = "2.1.0"
        expectTransient(r, plan, PluginCLI.minimumVersion)
        r.cliVersion = nil
        expectTransient(r, plan, PluginCLI.minimumVersion)
    }

    @Test func refusesUnreadablePrefs() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Data("{\"autoInstall\": \"yes\"}".utf8).write(to: r.env.pluginPrefsFile)
        expectTransient(r, plan, PluginPrefs.unreadableMessage)
    }

    @Test func refusesFolderNotSetUp() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try FileManager.default.removeItem(at: r.fx.configFile(nil))
        expectTransient(r, plan, "Start Claude")
    }

    @Test func refusesHiddenOnly() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        r.fx.hidden = ["default"]
        expectTransient(r, plan, BlockReason.hiddenOnly.message(for: Self.a))
    }

    @Test func refusesUnreadableRegistry() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Data("not json".utf8).write(to: r.fx.pluginsDir(nil).appendingPathComponent("installed_plugins.json"))
        expectTransient(r, plan, BlockReason.registryUnreadable.message(for: Self.a))
    }

    @Test func refusesUnknownPlanOrStep() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        #expect(r.runner.apply(planId: "pp-nope").error != nil)
        #expect(r.runner.apply(planId: "../x").error != nil)
        #expect(r.apply(plan, ["s9"]).error?.contains("s9") == true)
        #expect(r.journalData.isEmpty)
    }

    @Test func refusesFinishedStep() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        #expect(r.apply(plan).ok)
        let before = r.journalData
        let again = r.apply(plan)
        #expect(again.steps.map(\.outcome) == [.transient])
        #expect(again.steps[0].message == "This step is already done.")
        #expect(r.journalData == before)
    }

    // MARK: Stale

    func expectStale(_ r: PluginRun, _ plan: PluginPlan, _ reason: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let rep = r.apply(plan)
        #expect(rep.steps.map(\.outcome) == [.result(.stale, reason: reason)], sourceLocation: sourceLocation)
        #expect(r.types == ["result"], sourceLocation: sourceLocation)
        #expect(r.fake.pluginCalls.isEmpty, sourceLocation: sourceLocation)
        #expect(!r.history.isHalted, sourceLocation: sourceLocation)
        #expect(r.history.stepState(plan.id, "s1") == .stale, sourceLocation: sourceLocation)
    }

    @Test func staleWhenPluginsFolderReplaced() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let dir = r.fx.pluginsDir(nil)
        let old = dir.deletingLastPathComponent().appendingPathComponent("plugins-old")
        try FileManager.default.moveItem(at: dir, to: old)
        try FileManager.default.copyItem(at: old, to: dir)
        expectStale(r, plan, PJReason.folderChanged)
    }

    @Test func staleWhenKeyMissing() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try FileManager.default.removeItem(at: r.env.pluginFingerprintKey)
        expectStale(r, plan, PJReason.keyMissing)
    }

    @Test func staleWhenSettingsChanged() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        // Only a value inside the marketplace declaration changes: the hash sees it.
        var s = r.settings()
        s["extraKnownMarketplaces"] = ["m": PluginFixture.declaration(PluginScene.mSource, autoUpdate: true)]
        try r.writeSettings(s)
        expectStale(r, plan, PJReason.settingsChanged)
    }

    @Test func staleWhenSettingsUnreadable() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try Data("{".utf8).write(to: r.fx.sharedSettings)
        expectStale(r, plan, PJReason.settingsUnreadable)
    }

    @Test func staleWhenPluginContentChanged() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        try r.fx.writeText("# changed\n", to: r.scene.pluginDir("a").appendingPathComponent("skills/a/SKILL.md"))
        expectStale(r, plan, PJReason.proofChanged)
    }

    // MARK: Failed

    func expectFailed(_ r: PluginRun, _ plan: PluginPlan, _ reason: String, sourceLocation: SourceLocation = #_sourceLocation) -> PluginPlanRunner.ApplyReport {
        let rep = r.apply(plan)
        #expect(rep.steps.map(\.outcome) == [.result(.failed, reason: reason)], sourceLocation: sourceLocation)
        #expect(r.types.prefix(1) == ["intent"], sourceLocation: sourceLocation)
        #expect(r.types.last == "result", sourceLocation: sourceLocation)
        #expect(!r.history.isHalted, sourceLocation: sourceLocation)
        #expect(r.history.stepState(plan.id, "s1") == .failed, sourceLocation: sourceLocation)
        #expect(r.record("a@m") == nil || plan.steps[0].kind == .update, sourceLocation: sourceLocation)
        #expect(r.setupChecks.isEmpty, sourceLocation: sourceLocation)
        return rep
    }

    @Test func failedWhenClaudeCannotRun() throws {
        let r = try PluginRun()
        r.fake.pluginThrows = PDError.io("spawn failed")
        let rep = expectFailed(r, try r.installPlan(), PJReason.notRun)
        #expect(rep.steps[0].liveDetail != nil)
        #expect(!r.types.contains("started"))
    }

    @Test func failedWhenFolderNotSetUpAtSpawn() throws {
        let r = try PluginRun()
        r.fake.pluginThrows = PDError.precondition("no config")
        let rep = expectFailed(r, try r.installPlan(), PJReason.folderNotSetUp)
        #expect(rep.steps[0].liveDetail == nil)
        #expect(rep.steps[0].message == BlockReason.folderNotSetUp.message(for: Self.a))
    }

    @Test func failedOnTimeout() throws {
        let r = try PluginRun()
        r.fake.reply = .timeout
        _ = expectFailed(r, try r.installPlan(), PJReason.timeout)
        #expect(r.results[0].exit == nil)
    }

    @Test func failedWhenClaudeReportsFailureKeepsItsTextOutOfTheJournal() throws {
        let r = try PluginRun()
        r.fake.reply = .failed(code: "not_found", message: FakeClaude.secretMessage)
        let rep = expectFailed(r, try r.installPlan(), PJReason.cliFailed)
        #expect(r.results[0].exit == 1)
        #expect(r.results[0].cliOutcome == "failed")
        #expect(rep.steps[0].liveDetail != nil)
        #expect(rep.steps[0].message == "Claude couldn't do it. Nothing changed.")
        #expect(!r.journalText.contains("SECRET"))
    }

    @Test func failedWithNoResult() throws {
        let r = try PluginRun()
        r.fake.reply = .none
        r.fake.applyEffect = false
        _ = expectFailed(r, try r.installPlan(), PJReason.noResult)
    }

    @Test func failedWhenUpdateDidNotUpdate() throws {
        let r = try PluginRun(plugins: [CP("a", version: "1.1.0")])
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        r.fake.updateNoop = true
        _ = expectFailed(r, try r.installPlan(kind: .update), PJReason.didNotUpdate)
        #expect(r.record("a@m")?.version == "1.0.0")
    }

    @Test func failedWithNoEffectThenRetrySucceeds() throws {
        let r = try PluginRun()
        r.fake.applyEffect = false
        let plan = try r.installPlan()
        _ = expectFailed(r, plan, PJReason.noEffect)
        #expect(r.history.status(plan, now: r.clock.now) == .failed)
        r.fake.applyEffect = nil
        let again = r.apply(plan)
        #expect(again.steps.map(\.outcome) == [.result(.done, reason: nil)])
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
    }

    // MARK: Unexpected

    func expectUnexpected(_ r: PluginRun, _ plan: PluginPlan, _ reason: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let rep = r.apply(plan)
        #expect(rep.steps.map(\.outcome) == [.result(.unexpected, reason: reason)], sourceLocation: sourceLocation)
        #expect(rep.halted, sourceLocation: sourceLocation)
        #expect(r.history.isHalted, sourceLocation: sourceLocation)
        #expect(r.history.stepState(plan.id, "s1") == .halted, sourceLocation: sourceLocation)
        #expect(r.setupChecks.isEmpty, sourceLocation: sourceLocation)
    }

    @Test func unexpectedWhenResultNamesAnotherPlugin() throws {
        let r = try PluginRun()
        r.fake.reply = .otherId("z@m")
        let plan = try r.installPlan()
        expectUnexpected(r, plan, PJReason.otherId)
        #expect(r.results[0].effects?.added == [Self.a])
        var ctx = DriftContext()
        r.history.apply(to: &ctx)
        #expect(ctx.otherIdConflict == [PairKey(member: r.memberKey(), plugin: Self.a)])
    }

    @Test func unexpectedWhenAnotherPluginAppears() throws {
        let r = try PluginRun()
        let fx = r.fx
        r.fake.afterEffect = { _, _ in _ = try? fx.install("c@m", in: nil, version: "1.0.0") }
        expectUnexpected(r, try r.installPlan(), PJReason.postcondition)
        #expect(r.results[0].effects?.added == [Self.a, .of("c@m")])
    }

    @Test func unexpectedWhenSettingsChangeDuringTheRun() throws {
        let r = try PluginRun()
        let fx = r.fx
        r.fake.afterEffect = { _, _ in
            var o = (try? JSONValue.parse(Data(contentsOf: fx.sharedSettings)))?.objectValue ?? [:]
            o["enabledPlugins"] = ["a@m": true, "x@m": false]
            try? fx.write(.object(o), to: fx.sharedSettings)
        }
        expectUnexpected(r, try r.installPlan(), PJReason.postcondition)
        #expect(r.results[0].effects?.listChanged == ["x@m"])
    }

    @Test func unexpectedWhenWrongVersionInstalled() throws {
        let r = try PluginRun()
        r.fake.installVersion = "0.9.0"
        expectUnexpected(r, try r.installPlan(), PJReason.postcondition)
    }

    @Test func doneWithReportedProblem() throws {
        let r = try PluginRun()
        r.fake.reply = .failed(code: "other", message: FakeClaude.secretMessage)
        r.fake.applyEffect = true
        let rep = r.apply(try r.installPlan())
        #expect(rep.steps.map(\.outcome) == [.result(.done, reason: nil)])
        #expect(rep.steps[0].message == PluginStepText.reportedProblem)
        #expect(r.results[0].note == PluginStepText.reportedProblem)
        #expect(!r.journalText.contains("SECRET"))
    }

    // MARK: Batches

    @Test func haltStopsTheRestOfTheBatch() throws {
        let r = try PluginRun(plugins: [CP("a"), CP("b")], enabled: ["a@m": true, "b@m": true])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "b@m")])
        r.fake.reply = .otherId("z@m")
        let rep = r.apply(plan)
        #expect(rep.steps.map(\.outcome) == [.result(.unexpected, reason: PJReason.otherId), .notRun])
        #expect(rep.steps[1].message == PluginStepText.batchStopped)
        #expect(r.history.stepState(plan.id, "s2") == .pending)
        #expect(r.fake.pluginCalls.count == 1)
    }

    @Test func twoStepsOnOneMember() throws {
        let r = try PluginRun(plugins: [CP("a"), CP("b")], enabled: ["a@m": true, "b@m": true])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "b@m")])
        let rep = r.apply(plan)
        #expect(rep.ok, "\(rep)")
        #expect(r.intents[1].preRecords.keys.sorted() == ["a@m"])
        #expect(r.results.map(\.effects?.added) == [[Self.a], [Self.b]])
    }

    @Test func filteredRunLeavesOtherStepsPending() throws {
        let r = try PluginRun(plugins: [CP("a"), CP("b")], enabled: ["a@m": true, "b@m": true])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "b@m")])
        let rep = r.apply(plan, ["s2"])
        #expect(rep.steps.map(\.stepId) == ["s2"])
        #expect(r.history.stepState(plan.id, "s1") == .pending)
        #expect(r.history.status(plan, now: r.clock.now) == .partial)
        #expect(r.apply(plan, ["s1"]).ok)
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
    }

    @Test func checkpointCarriesConsentAcrossMembers() throws {
        let r = try Self.withDependency(names: [nil, "2"])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "a@m", in: "2")])
        #expect(plan.steps[1].allowedDelta == [Self.b])
        let rep = r.apply(plan)
        #expect(rep.ok, "\(rep)")
        // The first step turned b on for the shared file; the second one may not turn on anything more.
        #expect(r.intents[1].allowedDelta == [])
        #expect(r.intents[1].consentIds == [Self.b])
        #expect(r.results[1].effects?.listChanged == [])
        #expect(r.record("b@m", in: "2") != nil)
        let real = { (u: URL) in u.resolvingSymlinksInPath().path }
        let targets = r.fake.pluginCalls.filter { $0.args[1] == "install" }.map { real(r.fake.folder($0.target)) }
        #expect(targets == [real(r.fx.folder(nil)), real(r.fx.folder("2"))])
    }

    @Test func secondStepGoesStaleWhenSettingsMoveAfterTheFirst() throws {
        let r = try PluginRun(names: [nil, "2"], plugins: [CP("a"), CP("b")], enabled: ["a@m": true, "b@m": true])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "b@m", in: "2")])
        let fx = r.fx
        r.fake.afterEffect = nil
        #expect(r.apply(plan, ["s1"]).ok)
        // Someone edits the file between steps: the checkpoint no longer matches.
        var s = r.settings()
        s["enabledPlugins"] = ["a@m": true, "b@m": true, "q@m": false]
        try fx.write(.object(s), to: fx.sharedSettings)
        let rep = r.apply(plan, ["s2"])
        #expect(rep.steps.map(\.outcome) == [.result(.stale, reason: PJReason.settingsChanged)])
    }

    // MARK: Text

    @Test func everyStepTextIsFixed() {
        let p = Self.a
        for status in [PJStatus.done, .noChange, .stale, .failed, .unexpected, .unresolved] {
            for reason in [nil, PJReason.folderChanged, PJReason.keyMissing, PJReason.cliFailed, PJReason.otherId, PJReason.journalWrite] {
                for kind in [PluginPlan.Kind.install, .update] {
                    let t = PluginStepText.text(status, reason: reason, kind: kind, plugin: p)
                    #expect(!t.isEmpty)
                }
            }
        }
        #expect(PluginStepText.text(.unexpected, reason: PJReason.postcondition, kind: .install, plugin: p).contains("resume plugin sync"))
    }

    @Test func failureReasonOrder() {
        typealias R = PluginPlanRunner
        let ok = ProcessResult(status: 0, stdout: "", stderr: "")
        let timedOut = ProcessResult(status: -1, stdout: "", stderr: "", timedOut: true)
        let failed = PluginWire.Parsed.result(PluginWire.InstallResult(outcome: .failed))
        let upToDate = PluginWire.Parsed.result(PluginWire.InstallResult(outcome: .ok, updateOutcome: .upToDate))
        let fine = PluginWire.Parsed.result(PluginWire.InstallResult(outcome: .ok))
        #expect(R.failureReason(thrown: PDError.precondition("x"), run: nil, parsed: .noResult, kind: .install) == PJReason.folderNotSetUp)
        #expect(R.failureReason(thrown: PDError.io("x"), run: nil, parsed: .noResult, kind: .install) == PJReason.notRun)
        #expect(R.failureReason(thrown: nil, run: timedOut, parsed: failed, kind: .install) == PJReason.timeout)
        #expect(R.failureReason(thrown: nil, run: ok, parsed: failed, kind: .install) == PJReason.cliFailed)
        #expect(R.failureReason(thrown: nil, run: ok, parsed: .noResult, kind: .install) == PJReason.noResult)
        #expect(R.failureReason(thrown: nil, run: ok, parsed: .otherId(.of("z@m")), kind: .install) == PJReason.noResult)
        #expect(R.failureReason(thrown: nil, run: ok, parsed: upToDate, kind: .update) == PJReason.didNotUpdate)
        #expect(R.failureReason(thrown: nil, run: ok, parsed: upToDate, kind: .install) == PJReason.noEffect)
        #expect(R.failureReason(thrown: nil, run: ok, parsed: fine, kind: .update) == PJReason.noEffect)
    }
}

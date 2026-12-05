import Foundation
import Testing
@testable import ProfileKit

@Suite struct PluginAutoPolicyTests {
    typealias CP = PluginFixture.CatalogPlugin

    static func decide(_ r: PluginRun, busy: Bool = false, last: Date? = nil, cli: String? = "2.1.400", managed: Bool = false,
                       recovered: Bool = true, skipping: [AutoAction: Date] = [:]) -> AutoDecision {
        PluginAutoPolicy.decide(world: r.fx.world(), prefs: PluginPrefs.load(r.env), journal: PluginHistory.load(r.env),
                                plans: PluginPlan.all(r.env), now: r.clock.now, busy: busy, lastAutoRelease: last, cli: cli,
                                managed: managed, recovered: recovered, skipping: skipping, cache: FileDigestCache())
    }

    static func install(_ r: PluginRun, _ id: String = "a@m", in name: String? = nil) -> AutoAction {
        .install(member: r.memberKey(name), plugin: .of(id))
    }

    static func update(_ r: PluginRun, _ id: String = "a@m", in name: String? = nil) -> AutoAction {
        .update(member: r.memberKey(name), plugin: .of(id))
    }

    static func check(_ r: PluginRun, in name: String? = nil) -> AutoAction {
        .check(member: r.memberKey(name), marketplace: PluginScene.m)
    }

    static let nothing = AutoDecision(action: nil, gate: nil, wakeAt: nil)

    /// Records a check of `m` for `name`'s folder at the current time, with the group's current source unless told otherwise.
    static func recordCheck(_ r: PluginRun, _ status: PJCheck.Status = .ok, in name: String? = nil, digest: String? = nil) throws {
        let d = digest ?? r.scene.group.resolveMarketplace(PluginScene.m).source?.digest
        let c = PJCheck(attemptId: "pc-" + UUID().uuidString.lowercased(), memberKey: r.memberKey(name), marketplace: PluginScene.m,
                        sourceDigest: d, status: status, code: nil, revisionBefore: nil, revisionAfter: nil)
        try PluginJournal.append(r.env, .check(c), at: r.clock.now)
    }

    /// `a` installed at 1.0.0 in the default account while the clone offers 1.1.0, with automatic updates on.
    static func updateRun() throws -> PluginRun {
        let r = try PluginRun(plugins: [CP("a", version: "1.1.0")])
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        try r.setPrefs { $0.autoUpdate = true }
        return r
    }

    // MARK: Common gate

    @Test func switchesAreOffByDefault() throws {
        let r = try PluginRun()
        #expect(Self.decide(r) == AutoDecision(action: nil, gate: .switchesOff, wakeAt: nil))
    }

    @Test func installsAMissingProvenPair() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        #expect(Self.decide(r) == AutoDecision(action: Self.install(r), gate: nil, wakeAt: nil))
        #expect(PluginAutoPolicy.next(world: r.fx.world(), prefs: PluginPrefs.load(r.env), journal: PluginHistory.load(r.env),
                                      now: r.clock.now, busy: false, lastAutoRelease: nil, cli: "2.1.400") == Self.install(r))
    }

    @Test func unreadablePrefsStopEverything() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        try Data("{".utf8).write(to: r.env.pluginPrefsFile)
        #expect(Self.decide(r).gate == .prefsUnreadable)
    }

    @Test func damagedHistoryStopsEverything() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        try PluginJournal.append(r.env, .cancel(PJCancel(planId: "pp-1")), at: r.clock.now)
        let good = r.journalData
        try (good + Data("{not json\n".utf8) + good).write(to: r.env.pluginJournalFile)
        #expect(Self.decide(r).gate == .historyDamaged)
    }

    @Test func haltStopsEverything() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        try Self.recordCheck(r, .unexpected)
        #expect(Self.decide(r).gate == .halted)
    }

    @Test func waitsForRecovery() throws {
        let r = try PluginRun(names: [nil, "2"])
        try r.setPrefs { $0.autoInstall = true }
        #expect(Self.decide(r, recovered: false).gate == .recovering)
        // A step with an intent and no result: a command may still be going.
        try PluginRecoveryTests.crash(r, try r.plan([r.step("s1", "a@m")]), at: .afterEffect)
        #expect(!r.history.runningIntents.isEmpty)
        #expect(Self.decide(r).gate == .recovering)
        #expect(AutoGate.recovering.isPassing)
    }

    @Test func needsASupportedCLI() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        #expect(Self.decide(r, cli: "2.1.331").gate == .cliTooOld)
        #expect(Self.decide(r, cli: nil).gate == .cliTooOld)
        #expect(Self.decide(r, cli: "2.1.332").action == Self.install(r))
    }

    @Test func managedPolicyTurnsAutomaticWorkOff() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        #expect(Self.decide(r, managed: true) == AutoDecision(action: nil, gate: .managed, wakeAt: nil))
        #expect(!AutoGate.managed.isPassing)
    }

    @Test func waitsWhileTheAppIsBusy() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        #expect(Self.decide(r, busy: true) == AutoDecision(action: nil, gate: .busy, wakeAt: nil))
        #expect(AutoGate.busy.isPassing)
    }

    @Test func spacesActionsSixtySecondsApart() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        let last = r.clock.now.addingTimeInterval(-30)
        #expect(Self.decide(r, last: last) == AutoDecision(action: nil, gate: .spacing, wakeAt: last.addingTimeInterval(60)))
        #expect(Self.decide(r, last: r.clock.now.addingTimeInterval(-60)).action == Self.install(r))
    }

    // MARK: Members

    @Test func leavesFoldersWithSyncOffAlone() throws {
        let r = try PluginRun(names: [nil, "2"])
        let one = r.memberKey(), two = r.memberKey("2")
        try r.setPrefs { $0.autoInstall = true; $0.syncOff = [one] }
        #expect(Self.decide(r).action == Self.install(r, in: "2"))
        try r.setPrefs { $0.syncOff = [one, two] }
        #expect(Self.decide(r) == Self.nothing)
    }

    @Test func leavesFoldersNotSetUpAlone() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        try r.fx.addAccount("2", setUp: false)
        try r.fx.addMarketplace(PluginScene.m, source: PluginScene.mSource, plugins: [CP("a")], to: ["2"])
        #expect(Self.decide(r) == Self.nothing)
    }

    @Test func leavesHiddenOnlyFoldersAlone() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        r.fx.hidden = ["2"]
        try r.fx.addAccount("2")
        try r.fx.addMarketplace(PluginScene.m, source: PluginScene.mSource, plugins: [CP("a")], to: ["2"])
        #expect(Self.decide(r) == Self.nothing)
        r.fx.hidden = []
        #expect(Self.decide(r).action == Self.install(r, in: "2"))
    }

    // MARK: Installs

    @Test func needsEveryClosureNodeListed() throws {
        let r = try PluginRun(plugins: [CP("a", dependencies: ["b"]), CP("b")], enabled: ["a@m": true])
        try r.setPrefs { $0.autoInstall = true }
        // `b` isn't on the list: only a manual install, with consent, may turn it on.
        #expect(Self.decide(r) == Self.nothing)
        var s = r.settings()
        s["enabledPlugins"] = ["a@m": true, "b@m": false]
        try r.writeSettings(s)
        #expect(Self.decide(r) == Self.nothing)
        s["enabledPlugins"] = ["a@m": true, "b@m": true]
        try r.writeSettings(s)
        #expect(Self.decide(r).action == Self.install(r))
    }

    @Test func neverInstallsOlderThanASiblingsCopy() throws {
        let r = try PluginRun(names: [nil, "2"])
        try r.setPrefs { $0.autoInstall = true }
        try r.fx.install("a@m", in: "2", version: "2.0.0")
        #expect(Self.decide(r) == Self.nothing)
        try r.fx.uninstall("a@m", in: "2")
        try r.fx.install("a@m", in: "2", version: "0.9.0")
        #expect(Self.decide(r).action == Self.install(r))
    }

    @Test func neverRemovesAnything() throws {
        let r = try PluginRun(plugins: [CP("a"), CP("b")], enabled: ["a@m": false, "b@m": true])
        try r.setPrefs { $0.autoInstall = true; $0.autoUpdate = true }
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        try r.fx.install("b@m", in: nil, version: "1.0.0")
        // `a` is installed but listed off: no action other than the routine check.
        let d = Self.decide(r)
        #expect(d.action == Self.check(r))
        try Self.recordCheck(r)
        #expect(Self.decide(r).action == nil)
    }

    @Test func updateSwitchDoesntInstall() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoUpdate = true }
        #expect(Self.decide(r).action == Self.check(r))
        try Self.recordCheck(r)
        #expect(Self.decide(r).action == nil)
    }

    @Test func leavesPairsInManualPlansAlone() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        let plan = try r.installPlan()
        #expect(Self.decide(r) == Self.nothing)
        // An expired manual plan doesn't count.
        r.clock.now += PluginPlan.ttl
        #expect(Self.decide(r).action == Self.install(r))
        r.clock.now -= PluginPlan.ttl
        // Nor does a cancelled one.
        try PluginJournal.append(r.env, .cancel(PJCancel(planId: plan.id)), at: r.clock.now)
        #expect(Self.decide(r).action == Self.install(r))
    }

    @Test func manualPlansClaimTheirWholeClosure() throws {
        let r = try PluginRun(plugins: [CP("a", dependencies: ["b"]), CP("b")], enabled: ["a@m": true, "b@m": true])
        try r.setPrefs { $0.autoInstall = true }
        try r.installPlan()
        // `b` is installed by the manual plan's step for `a`.
        #expect(Self.decide(r) == Self.nothing)
    }

    @Test func automaticPlansDontClaim() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        try r.installPlan(origin: .auto)
        #expect(Self.decide(r).action == Self.install(r))
    }

    @Test func backsOffAfterAFailedAutomaticInstall() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        r.fake.reply = .failed(code: "network", message: "offline")
        r.apply(try r.installPlan(origin: .auto))
        #expect(r.results.map(\.status) == [.failed])
        let until = try #require(r.history.backoffUntil(member: r.memberKey(), plugin: .of("a@m"), kind: .install))
        #expect(until == r.clock.now.addingTimeInterval(PluginHistory.backoffBase))
        #expect(Self.decide(r) == AutoDecision(action: nil, gate: nil, wakeAt: until))
        r.clock.now = until
        #expect(Self.decide(r).action == Self.install(r))
    }

    @Test func backsOffAfterAStaleAutomaticInstall() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        let plan = try r.installPlan(origin: .auto)
        try r.fx.writeText("# changed\n", to: r.scene.pluginDir("a").appendingPathComponent("skills/a/SKILL.md"))
        r.apply(plan)
        #expect(r.results.map(\.status) == [.stale])
        let until = try #require(r.history.backoffUntil(member: r.memberKey(), plugin: .of("a@m"), kind: .install))
        #expect(Self.decide(r) == AutoDecision(action: nil, gate: nil, wakeAt: until))
    }

    @Test func manualFailuresDontBackOff() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        r.fake.reply = .failed(code: "network", message: "offline")
        r.apply(try r.installPlan())
        #expect(r.results.map(\.status) == [.failed])
        // The manual plan is still outstanding, though: cancel it.
        let plan = try #require(PluginPlan.all(r.env).first)
        try PluginJournal.append(r.env, .cancel(PJCancel(planId: plan.id)), at: r.clock.now)
        #expect(Self.decide(r).action == Self.install(r))
    }

    @Test func skipsActionsTheCoordinatorSetAside() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        let until = r.clock.now.addingTimeInterval(600)
        #expect(Self.decide(r, skipping: [Self.install(r): until]) == AutoDecision(action: nil, gate: nil, wakeAt: until))
        #expect(Self.decide(r, skipping: [Self.install(r): r.clock.now]).action == Self.install(r))
    }

    // MARK: Updates and checks

    @Test func checksBeforeUpdating() throws {
        let r = try Self.updateRun()
        #expect(Self.decide(r).action == Self.check(r))
        try Self.recordCheck(r)
        #expect(Self.decide(r).action == Self.update(r))
        // A day later the check is old: check again first.
        r.clock.now += PluginAutoPolicy.checkFresh
        #expect(Self.decide(r).action == Self.check(r))
    }

    @Test func aCheckOfAnotherSourceDoesntCount() throws {
        let r = try Self.updateRun()
        try Self.recordCheck(r, digest: "sha256:other")
        #expect(Self.decide(r).action == Self.check(r))
    }

    @Test func aFailedCheckDoesntAllowUpdates() throws {
        let r = try Self.updateRun()
        try Self.recordCheck(r, .failed)
        let d = Self.decide(r)
        #expect(d == AutoDecision(action: nil, gate: nil, wakeAt: r.clock.now.addingTimeInterval(PluginAutoPolicy.checkRetry)))
    }

    @Test func checkDueTimes() throws {
        let r = try PluginRun()
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        try r.setPrefs { $0.autoUpdate = true }
        #expect(Self.decide(r).action == Self.check(r))
        try Self.recordCheck(r)
        #expect(Self.decide(r) == AutoDecision(action: nil, gate: nil, wakeAt: r.clock.now.addingTimeInterval(PluginAutoPolicy.checkFresh)))
        try Self.recordCheck(r, .failed)
        let retry = r.clock.now.addingTimeInterval(PluginAutoPolicy.checkRetry)
        #expect(Self.decide(r) == AutoDecision(action: nil, gate: nil, wakeAt: retry))
        r.clock.now = retry
        #expect(Self.decide(r).action == Self.check(r))
    }

    @Test func updateSwitchOnlyUpdates() throws {
        let r = try Self.updateRun()
        try r.setPrefs { $0.autoUpdate = false; $0.autoInstall = true }
        try Self.recordCheck(r)
        #expect(Self.decide(r) == Self.nothing)
    }

    @Test func leavesSelfUpdatingMarketplacesAlone() throws {
        let r = try Self.updateRun()
        var s = r.settings()
        s["extraKnownMarketplaces"] = ["m": PluginFixture.declaration(PluginScene.mSource, autoUpdate: true)]
        try r.writeSettings(s)
        try Self.recordCheck(r)
        // Neither an update nor a check: Claude keeps it current itself.
        #expect(Self.decide(r) == Self.nothing)
        #expect(PluginAutoPolicy.updatesItself(PluginScene.m, in: r.scene.group))
    }

    @Test func leavesUpdatesInManualPlansAlone() throws {
        let r = try Self.updateRun()
        try Self.recordCheck(r)
        try r.installPlan(kind: .update)
        #expect(Self.decide(r) == AutoDecision(action: nil, gate: nil,
                                               wakeAt: r.clock.now.addingTimeInterval(PluginAutoPolicy.checkFresh)))
    }

    @Test func backsOffAfterAFailedAutomaticUpdate() throws {
        let r = try Self.updateRun()
        try Self.recordCheck(r)
        try r.setPrefs { $0.autoInstall = true }
        r.fake.reply = .failed(code: "network", message: "offline")
        r.apply(try r.installPlan(kind: .update, origin: .auto))
        #expect(r.results.map(\.status) == [.failed])
        let until = try #require(r.history.backoffUntil(member: r.memberKey(), plugin: .of("a@m"), kind: .update))
        #expect(Self.decide(r) == AutoDecision(action: nil, gate: nil, wakeAt: until))
    }
}

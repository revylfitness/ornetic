import Foundation
import Testing
@testable import ProfileKit

/// Records what the coordinator asked for instead of running it. Tests call `tick()` themselves.
final class ManualScheduler: AutoScheduler, @unchecked Sendable {
    private let mu = NSLock()
    private var all: [TimeInterval] = []
    var delays: [TimeInterval] { mu.lock(); defer { mu.unlock() }; return all }
    var last: TimeInterval? { delays.last }
    func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) { mu.lock(); all.append(delay); mu.unlock() }
}

/// Lets a test hand non-Sendable test objects to `@Sendable` closures. The tests drive everything from one thread.
final class UncheckedBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

@Suite struct PluginAutoCoordinatorTests {
    typealias CP = PluginFixture.CatalogPlugin

    /// A coordinator on `r`'s scene, with the fake CLI, `r`'s clock and a manual scheduler. Notices and changes are counted.
    final class Rig {
        let r: PluginRun
        let scheduler = ManualScheduler()
        let c: PluginAutoCoordinator
        let notices = UncheckedBox<[[PluginAutoCoordinator.Done]]>([])
        let changes = UncheckedBox(0)

        init(_ r: PluginRun) {
            self.r = r
            let fx = UncheckedBox(r.fx), clock = r.clock
            c = PluginAutoCoordinator(env: r.env, claude: r.fake, cliVersion: { "2.1.400" }, isManaged: { $0 },
                                      readWorld: { _ in fx.value.world() }, cache: FileDigestCache(), now: { clock.now },
                                      liveness: .dead, scheduler: scheduler)
            c.onNotice = { [notices] b in notices.value.append(b) }
            c.onChange = { [changes] in changes.value += 1 }
        }

        func launched() -> Rig { c.launch(); return self }
        var installs: Int { r.fake.pluginCalls.filter { $0.args[1] == "install" }.count }
    }

    // MARK: Starting

    @Test func doesNothingBeforeLaunch() throws {
        let rig = Rig(try PluginRun())
        try rig.r.setPrefs { $0.autoInstall = true }
        #expect(rig.c.tick() == .notStarted)
        #expect(rig.scheduler.delays.isEmpty)
        rig.c.launch()
        #expect(rig.scheduler.delays == [0])
        #expect(rig.c.tick() == .ran(.install(member: rig.r.memberKey(), plugin: .of("a@m")), ok: true))
    }

    @Test func launchWaitsForTheLock() throws {
        let rig = Rig(try PluginRun()).launched()
        let held = try #require(AppLock.acquire(rig.r.env, deadline: 1).lock)
        #expect(rig.c.tick() == .notStarted)
        #expect(!rig.c.isRecovered)
        #expect(rig.scheduler.last == PluginAutoCoordinator.lockRetry)
        held.release()
        #expect(rig.c.tick() == .gated(.switchesOff, wakeAt: nil))
        #expect(rig.c.isRecovered)
    }

    @Test func launchRecoversWhatAnEarlierRunLeftOpen() throws {
        let r = try PluginRun()
        try PluginRecoveryTests.crash(r, try r.installPlan(), at: .afterEffect)
        #expect(!r.history.runningIntents.isEmpty)
        let rig = Rig(r).launched()
        _ = rig.c.tick()
        #expect(rig.c.isRecovered)
        #expect(r.history.runningIntents.isEmpty)
    }

    @Test func waitsWhenTheLockIsBusyMidPass() throws {
        let rig = Rig(try PluginRun()).launched()
        #expect(rig.c.tick() == .gated(.switchesOff, wakeAt: nil))
        try rig.r.setPrefs { $0.autoInstall = true }
        let held = try #require(AppLock.acquire(rig.r.env, deadline: 1).lock)
        #expect(rig.c.tick() == .lockBusy)
        #expect(rig.scheduler.last == PluginAutoCoordinator.lockRetry)
        #expect(rig.installs == 0)
        held.release()
        #expect(rig.c.tick() == .ran(.install(member: rig.r.memberKey(), plugin: .of("a@m")), ok: true))
    }

    // MARK: Passes

    @Test func oneActionPerPassSixtySecondsApart() throws {
        let r = try PluginRun(names: [nil, "2"])
        try r.setPrefs { $0.autoInstall = true }
        let rig = Rig(r).launched()
        let one = AutoAction.install(member: r.memberKey(), plugin: .of("a@m"))
        let two = AutoAction.install(member: r.memberKey("2"), plugin: .of("a@m"))

        #expect(rig.c.tick() == .ran(one, ok: true))
        #expect(rig.installs == 1)
        #expect(rig.scheduler.last == PluginAutoPolicy.spacing)
        #expect(rig.changes.value == 1)
        #expect(rig.c.lastAutoRelease == r.clock.now)

        // Too soon: the batch waits.
        r.clock.now += 30
        #expect(rig.c.tick() == .gated(.spacing, wakeAt: r.clock.now.addingTimeInterval(30)))
        let wait = try #require(rig.scheduler.last)
        #expect(wait > 0 && wait <= 30)
        #expect(rig.notices.value.isEmpty)
        #expect(rig.installs == 1)

        r.clock.now += 30
        #expect(rig.c.tick() == .ran(two, ok: true))
        #expect(rig.notices.value.isEmpty)
        #expect(rig.c.pendingDone.count == 2)

        // Nothing left: one notice for both.
        r.clock.now += 60
        #expect(rig.c.tick() == .idle(wakeAt: nil))
        #expect(rig.scheduler.last == PluginAutoCoordinator.heartbeat)
        let batch = try #require(rig.notices.value.only)
        #expect(batch.map(\.memberKey) == [r.memberKey(), r.memberKey("2")])
        #expect(batch.allSatisfy { $0.kind == .install && $0.plugin == .of("a@m") })
        #expect(rig.c.pendingDone.isEmpty)
        #expect(r.record("a@m") != nil && r.record("a@m", in: "2") != nil)

        // Each ran as its own automatic plan.
        let plans = PluginPlan.all(r.env)
        #expect(plans.count == 2 && plans.allSatisfy { $0.origin == .auto && $0.steps.count == 1 })
        #expect(r.results.map(\.status) == [.done, .done])
    }

    @Test func turningTheSwitchOffDeliversTheBatch() throws {
        let r = try PluginRun(names: [nil, "2"])
        try r.setPrefs { $0.autoInstall = true }
        let rig = Rig(r).launched()
        #expect(rig.c.tick() == .ran(.install(member: r.memberKey(), plugin: .of("a@m")), ok: true))
        try r.setPrefs { $0.autoInstall = false }
        r.clock.now += 60
        #expect(rig.c.tick() == .gated(.switchesOff, wakeAt: nil))
        #expect(rig.notices.value.map(\.count) == [1])
        #expect(rig.installs == 1)
    }

    @Test func busyHoldsTheBatchAndIdleTriggersAPass() throws {
        let r = try PluginRun(names: [nil, "2"])
        try r.setPrefs { $0.autoInstall = true }
        let rig = Rig(r).launched()
        #expect(rig.c.tick() == .ran(.install(member: r.memberKey(), plugin: .of("a@m")), ok: true))
        rig.c.setBusy(true)
        let asked = rig.scheduler.delays.count
        r.clock.now += 60
        #expect(rig.c.tick() == .gated(.busy, wakeAt: nil))
        #expect(rig.notices.value.isEmpty)
        // Busy asks for nothing: going idle does.
        #expect(rig.scheduler.delays.count == asked)
        rig.c.setBusy(true)
        #expect(rig.scheduler.delays.count == asked)
        rig.c.setBusy(false)
        #expect(rig.scheduler.delays.count == asked + 1 && rig.scheduler.last == 0)
        rig.c.setBusy(false)
        #expect(rig.scheduler.delays.count == asked + 1)
        #expect(rig.c.tick() == .ran(.install(member: r.memberKey("2"), plugin: .of("a@m")), ok: true))
    }

    @Test func triggersAskForAPassNow() throws {
        let rig = Rig(try PluginRun())
        for t in [PluginAutoCoordinator.Trigger.refresh, .wake, .switchChanged] {
            rig.c.trigger(t)
            #expect(rig.scheduler.last == 0)
        }
        #expect(rig.scheduler.delays.count == 3)
    }

    @Test func managedTurnsItOff() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        let rig = Rig(r).launched()
        rig.c.setOrgManaged(true)
        #expect(rig.c.tick() == .gated(.managed, wakeAt: nil))
        #expect(rig.scheduler.last == PluginAutoCoordinator.heartbeat)
        rig.c.setOrgManaged(false)
        #expect(rig.c.tick() == .ran(.install(member: r.memberKey(), plugin: .of("a@m")), ok: true))
    }

    @Test func neverTouchesAPairInAManualPlan() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        try r.installPlan()
        let rig = Rig(r).launched()
        #expect(rig.c.tick() == .idle(wakeAt: nil))
        #expect(rig.installs == 0)
    }

    @Test func aFailedInstallBacksOffWithoutANotice() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.autoInstall = true }
        r.fake.reply = .failed(code: "network", message: "offline")
        let rig = Rig(r).launched()
        let a = AutoAction.install(member: r.memberKey(), plugin: .of("a@m"))
        #expect(rig.c.tick() == .ran(a, ok: false))
        r.clock.now += 60
        let until = try #require(r.history.backoffUntil(member: r.memberKey(), plugin: .of("a@m"), kind: .install))
        #expect(rig.c.tick() == .idle(wakeAt: until))
        #expect(rig.notices.value.isEmpty)
        #expect(rig.scheduler.last == PluginAutoCoordinator.heartbeat)
        r.clock.now = until
        r.fake.reply = .json
        #expect(rig.c.tick() == .ran(a, ok: true))
    }

    @Test func checksThenUpdates() throws {
        let r = try PluginRun(plugins: [CP("a", version: "1.1.0")])
        try r.fx.install("a@m", in: nil, version: "1.0.0")
        try r.setPrefs { $0.autoUpdate = true }
        let rig = Rig(r).launched()
        #expect(rig.c.tick() == .ran(.check(member: r.memberKey(), marketplace: PluginScene.m), ok: true))
        #expect(r.checks.map(\.status) == [.ok])
        r.clock.now += 60
        #expect(rig.c.tick() == .ran(.update(member: r.memberKey(), plugin: .of("a@m")), ok: true))
        #expect(r.record("a@m")?.version == "1.1.0")
        r.clock.now += 60
        let checked = try #require(r.history.check(member: r.memberKey(), marketplace: PluginScene.m)).at
        #expect(rig.c.tick() == .idle(wakeAt: checked.addingTimeInterval(PluginAutoPolicy.checkFresh)))
        let batch = try #require(rig.notices.value.only)
        #expect(batch.map(\.kind) == [.update])
    }

    // MARK: The lock

    @Test func aUserApplyWaitsThroughOneAutomaticAction() throws {
        let r = try PluginRun(names: [nil, "2"])
        try r.setPrefs { $0.autoInstall = true }
        // The user's own plan claims account 2, so the coordinator takes the default account.
        let user = try r.plan([r.step("s1", "a@m", in: "2")])
        let rig = Rig(r).launched()

        let started = UncheckedBox(false), finished = DispatchSemaphore(value: 0)
        let report = UncheckedBox<PluginPlanRunner.ApplyReport?>(nil)
        let finishedWhileHeld = UncheckedBox(false)
        let runner = PluginPlanRunner(env: r.env, claude: r.fake, cliVersion: r.cliVersion, managed: false, readWorld: r.readWorld,
                                      cache: FileDigestCache(), now: r.nowFn, lockDeadline: 10)
        r.fake.beforeSpawn = { args, _ in
            guard args[1] == "install", !started.value else { return }
            started.value = true
            Thread {
                report.value = runner.apply(planId: user.id, stepIds: nil)
                finished.signal()
            }.start()
            // The coordinator still holds the lock: the user's apply can't have got anywhere.
            finishedWhileHeld.value = finished.wait(timeout: .now() + 0.5) == .success
        }
        #expect(rig.c.tick() == .ran(.install(member: r.memberKey(), plugin: .of("a@m")), ok: true))
        #expect(started.value)
        #expect(!finishedWhileHeld.value)
        #expect(finished.wait(timeout: .now() + 15) == .success)
        r.fake.beforeSpawn = nil
        #expect(report.value?.ok == true && report.value?.steps.count == 1)

        // The coordinator's result comes before the user's intent.
        let lines = r.entries.compactMap { e -> String? in
            switch e {
            case .intent(let i): "intent \(i.planId)"
            case .result(let x): "result \(x.planId)"
            default: nil
            }
        }
        let autoPlan = try #require(PluginPlan.all(r.env).first { $0.origin == .auto })
        #expect(lines == ["intent \(autoPlan.id)", "result \(autoPlan.id)", "intent \(user.id)", "result \(user.id)"])
    }

    // MARK: Housekeeping

    @Test func launchRemovesOldAutomaticPlans() throws {
        let r = try PluginRun()
        let now = r.clock.now
        r.clock.now = now.addingTimeInterval(-31 * 24 * 3600)
        let oldAuto = try r.installPlan(origin: .auto)
        let oldManual = try r.installPlan()
        r.clock.now = now.addingTimeInterval(-24 * 3600)
        let youngAuto = try r.installPlan(origin: .auto)
        r.clock.now = now
        let rig = Rig(r).launched()
        _ = rig.c.tick()
        let left = Set(PluginPlan.all(r.env).map(\.id))
        #expect(!left.contains(oldAuto.id))
        #expect(left.contains(oldManual.id) && left.contains(youngAuto.id))
    }

    // MARK: Notice

    static func done(_ kind: PluginPlan.Kind, _ member: String, _ plugin: String) -> PluginAutoCoordinator.Done {
        .init(kind: kind, memberKey: member.lowercased(), memberName: member, plugin: .of(plugin + "@m"))
    }

    @Test func noticeText() {
        #expect(PluginAutoCoordinator.noticeText([]) == nil)
        let one = PluginAutoCoordinator.noticeText([Self.done(.install, "Account 3", "expo")])
        #expect(one?.title == "Plugins synced")
        #expect(one?.body == "Installed expo on Account 3. Restart open Claude sessions to use it.")
        let three = PluginAutoCoordinator.noticeText(["expo", "parallel", "stripe"].map { Self.done(.install, "Account 3", $0) })
        #expect(three?.body == "Installed expo, parallel and stripe on Account 3. Restart open Claude sessions to use them.")
        let mixed = PluginAutoCoordinator.noticeText([Self.done(.install, "Default", "a"), Self.done(.update, "Default", "b"),
                                                       Self.done(.install, "Account 2", "c"), Self.done(.install, "Default", "d")])
        #expect(mixed?.body == "Installed a and d on Default. Updated b on Default. Installed c on Account 2. "
            + "Restart open Claude sessions to use them.")
    }
}

extension Array {
    /// The one element, when there's exactly one.
    var only: Element? { count == 1 ? first : nil }
}

@Suite struct PluginWatcherTests {
    @Test func watchesPluginSyncFiles() throws {
        let h = try TestHome()
        let files = Set(ChangeWatcher.watchedFiles(env: h.env, identities: [h.defaultIdentity]).map(\.path))
        #expect(files.contains(h.env.pluginJournalFile.path))
        #expect(files.contains(h.env.pluginPrefsFile.path))
        #expect(files.contains(h.env.pluginPlansDir.path))
    }

    @Test func watchesALinkedSettingsFileWhereItReallyIs() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let elsewhere = h.root.appendingPathComponent("dotfiles/claude-settings.json")
        try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try h.writeJSON(["enabledPlugins": ["a@m": true]], to: elsewhere)
        let link = two.dir.appendingPathComponent("settings.json")
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)

        let files = ChangeWatcher.watchedFiles(env: h.env, identities: [h.defaultIdentity, two])
        let paths = Set(files.map(\.path))
        #expect(paths.contains(FileOps.realPath(elsewhere)))
        // An ordinary file isn't listed twice under another spelling.
        let plain = h.env.defaultFolder.appendingPathComponent("settings.json")
        #expect(!paths.contains(FileOps.realPath(plain)) || FileOps.realPath(plain) == plain.path)

        let before = ChangeWatcher.fingerprint(files)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: elsewhere.path)
        #expect(ChangeWatcher.fingerprint(files) != before)
    }
}

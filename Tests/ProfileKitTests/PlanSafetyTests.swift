import Foundation
import Testing
@testable import ProfileKit

/// Runs a hook before each generic `claude` call, then hands it to the fake.
final class HookedClaude: ClaudeRunning, @unchecked Sendable {
    let inner: FakeClaude
    var beforeRun: (([String]) -> Void)?

    init(_ inner: FakeClaude) { self.inner = inner }

    func run(_ args: [String], target: ConfigTarget, allowCreate: Bool, timeout: TimeInterval) throws -> ProcessResult {
        beforeRun?(args)
        return try inner.run(args, target: target, allowCreate: allowCreate, timeout: timeout)
    }

    func version() -> String? { inner.version() }

    func runPlugin(_ args: [String], target: ConfigTarget, timeout: TimeInterval, lockFD: Int32?,
                   onSpawn: ((Int32) -> Void)?) throws -> ProcessResult {
        try inner.runPlugin(args, target: target, timeout: timeout, lockFD: lockFD, onSpawn: onSpawn)
    }
}

/// Old builds share the generic plan and journal files with this one; plugin work must never leak into them, and
/// anything an old build left behind with a plugin step must be refused before it does anything. Also the generic
/// executor's fail-closed rules.
@Suite struct PlanSafetyTests {
    let def: JSONValue = .stdio("npx", args: ["srv"])

    static func chmod(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A plan in the shape old builds saved: none of the newer optional fields.
    static func oldPlanJSON(id: String, kind: String, slug: String, name: String, newDef: String? = nil) -> String {
        let def = newDef.map { #","newDef":\#($0)"# } ?? ""
        return #"{"createdAt":"2026-01-01T00:00:00Z","id":"\#(id)","ops":[{"id":"op-1","identitySlug":"\#(slug)","included":true,"kind":"\#(kind)","name":"\#(name)"\#(def)}],"status":"pending","title":"Old","warnings":[]}"#
    }

    // MARK: Plugin files stay out of the generic ones

    @Test func pluginWorkIsInvisibleToTheGenericReaders() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        r.apply(plan)
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
        #expect(!r.types.isEmpty)

        #expect(!FileOps.exists(r.env.journalFile))
        #expect(Journal(url: r.env.journalFile).lines().isEmpty)
        #expect(ChangePlan.all(r.env).isEmpty)
        // Even pointed straight at the plugin files, the generic readers decode nothing.
        #expect(Journal(url: r.env.pluginJournalFile).lines().isEmpty)
        #expect((try? FileOps.readJSON(ChangePlan.self, from: PluginPlan.file(r.env, plan.id))) == nil)
        #expect(PluginPlan.file(r.env, plan.id).deletingLastPathComponent() != r.env.plansDir)
    }

    @Test func genericPlanIDsNeverLookLikePluginPlans() {
        for _ in 0..<50 {
            let id = ChangePlan(title: "t", ops: []).id
            #expect(!id.hasPrefix("pp-"))
            #expect(!PluginPlan.isID(id))
        }
    }

    // MARK: What old builds left behind

    @Test func oldPluginPlanIsRefusedBeforeAnything() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        let id = "20260101-000000-abcd"
        try Self.write(Self.oldPlanJSON(id: id, kind: "pluginInstall", slug: p.slug, name: "a@m"), to: ChangePlan.file(h.env, id: id))
        var plan = try ChangePlan.load(h.env, id: id)
        #expect(plan.ops.map(\.kind) == [.pluginInstall])

        let report = ex.apply(&plan)
        #expect(report.error == PlanExecutor.pluginRefusal)
        #expect(report.results.map(\.status) == [.failed])
        #expect(fake.allArgs.isEmpty && fake.pluginCalls.isEmpty)
        #expect(!FileOps.exists(h.env.journalFile))
        #expect(try ChangePlan.load(h.env, id: id).status == .pending)
    }

    @Test func mixedPlanRunsNothing() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        var plan = ChangePlan(title: "t", ops: [
            PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "new", catalogId: "c1", newDef: def),
            PlanOp(kind: .pluginInstall, identitySlug: p.slug, name: "a@m"),
        ])
        let report = ex.apply(&plan)
        #expect(report.error == PlanExecutor.pluginRefusal)
        #expect(report.results.allSatisfy { $0.status == .failed && $0.message == PlanExecutor.pluginRefusal })
        #expect(fake.allArgs.isEmpty)
        #expect(h.servers(p)["new"] == nil)
        #expect(!FileOps.exists(h.env.journalFile))
        #expect(plan.status == .pending)
    }

    @Test func oldPluginIntentSettlesWithoutRunningAnything() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        let journal = Journal(url: h.env.journalFile)
        try journal.append(JournalEntry(id: "e1", ts: Date(), planId: "old", opId: "op-1", identitySlug: p.slug, kind: .pluginInstall,
                                        name: "a@m", argsMasked: "", inverse: nil, status: .intent,
                                        preSha256: nil, postSha256: nil, error: nil))
        let notes = ex.reconcile()
        #expect(notes == ["Install plugin a@m in one was interrupted. The profile was re-read; check the Drift view."])
        let last = try #require(journal.lines().last)
        #expect(last.status == .failed && last.error == "Interrupted; re-read the profile afterwards")
        #expect(journal.unfinished().isEmpty)
        #expect(fake.allArgs.isEmpty && fake.pluginCalls.isEmpty)
        // Settled once: a second pass has nothing to do.
        #expect(ex.reconcile().isEmpty)
    }

    @Test func undoingAnOldPluginStepIsRefused() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        var old = ChangePlan(title: "Install a", ops: [PlanOp(kind: .pluginInstall, identitySlug: p.slug, name: "a@m")])
        old.status = .applied
        try old.save(h.env)
        try Journal(url: h.env.journalFile).append(JournalEntry(
            id: "e1", ts: Date(), planId: old.id, opId: old.ops[0].id, identitySlug: p.slug, kind: .pluginInstall, name: "a@m",
            argsMasked: "", inverse: PlanOp(kind: .pluginUninstall, identitySlug: p.slug, name: "a@m"), status: .done,
            preSha256: nil, postSha256: nil, error: nil))
        let before = try Data(contentsOf: h.env.journalFile)

        var undo = try #require(ex.undoPlan(for: old))
        #expect(undo.ops.map(\.kind) == [.pluginUninstall])
        let report = ex.apply(&undo)
        #expect(report.error == PlanExecutor.pluginRefusal)
        #expect(fake.allArgs.isEmpty && fake.pluginCalls.isEmpty)
        #expect(try Data(contentsOf: h.env.journalFile) == before)
    }

    /// The executor's own last line of defence, for any path that skips `apply`'s check.
    @Test func executeRefusesPluginKinds() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        for kind in OpKind.allCases where kind.isPlugin {
            #expect(throws: PDError.self) {
                try ex.execute(PlanOp(kind: kind, identitySlug: p.slug, name: "a@m"), backend: ex.backend(for: p), planId: "x")
            }
        }
        #expect(fake.allArgs.isEmpty && fake.pluginCalls.isEmpty)
        #expect(Journal(url: h.env.journalFile).lines().allSatisfy { $0.status == .failed })
    }

    @Test func oldServerPlanStillDecodesAndRuns() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        let id = "20260101-000000-efgh"
        try Self.write(Self.oldPlanJSON(id: id, kind: "mcpAdd", slug: p.slug, name: "new", newDef: #"{"command":"npx"}"#),
                       to: ChangePlan.file(h.env, id: id))
        var plan = try ChangePlan.load(h.env, id: id)
        #expect(plan.appliedMillis == nil && plan.catalogChange == nil)
        let report = ex.apply(&plan)
        #expect(report.ok)
        #expect(h.servers(p)["new"]?["command"] == "npx")
        #expect(try ChangePlan.load(h.env, id: id).status == .applied)
        // And an old journal line, written without the newer fields, still reads back.
        let line = #"{"argsMasked":"","id":"e9","identitySlug":"one","kind":"mcpRemove","name":"gone","opId":"o","planId":"p","status":"done","ts":"2026-01-01T00:00:00Z"}"#
        let handle = try FileHandle(forWritingTo: h.env.journalFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
        try handle.close()
        #expect(Journal(url: h.env.journalFile).lines().last?.id == "e9")
    }

    // MARK: Fail-closed

    @Test func unreadableJournalRefusesApply() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        try Self.write("", to: h.env.journalFile)
        try Self.chmod(h.env.journalFile, 0o000)
        defer { try? Self.chmod(h.env.journalFile, 0o600) }

        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "new", catalogId: "c1", newDef: def)])
        let report = ex.apply(&plan)
        #expect(report.error == "Can't read Ornetic's history")
        #expect(fake.allArgs.isEmpty)
        #expect(h.servers(p)["new"] == nil)
        #expect(plan.status == .pending)
    }

    @Test func unreadableJournalRefusesReconcile() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p])
        let journal = Journal(url: h.env.journalFile)
        try journal.append(JournalEntry(id: "e1", ts: Date(), planId: "x", opId: "o", identitySlug: p.slug, kind: .mcpAdd, name: "s",
                                        argsMasked: "", inverse: nil, status: .intent, preSha256: nil, postSha256: nil, error: nil))
        let before = try Data(contentsOf: h.env.journalFile)
        try Self.chmod(h.env.journalFile, 0o000)
        #expect(ex.reconcile() == ["Can't read Ornetic's history"])
        try Self.chmod(h.env.journalFile, 0o600)
        #expect(try Data(contentsOf: h.env.journalFile) == before)
        #expect(journal.unfinished().map(\.id) == ["e1"])
    }

    @Test func planIsReloadedUnderTheLock() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "new", catalogId: "c1", newDef: def)])
        // Another window or pdctl applied it while this copy waited.
        var elsewhere = plan
        elsewhere.status = .applied
        try elsewhere.save(h.env)

        let report = ex.apply(&plan)
        #expect(report.error == "This change is already applied.")
        #expect(fake.allArgs.isEmpty)
        #expect(!FileOps.exists(h.env.journalFile))

        for status in [ChangePlan.Status.discarded, .replaced] {
            elsewhere.status = status
            try elsewhere.save(h.env)
            #expect(ex.apply(&plan).error == "This change is already \(status.rawValue).")
        }
        #expect(fake.allArgs.isEmpty)
    }

    // MARK: Recording failures stop everything

    @Test func doneLineFailureHaltsEveryLaterOp() throws {
        let h = try TestHome()
        let one = try h.makeProfile("one")
        let two = try h.makeProfile("two")
        let fake = FakeClaude(home: h.root)
        let hooked = HookedClaude(fake)
        let ex = PlanExecutor(env: h.env, runner: hooked, identities: [one, two])
        let journal = h.env.journalFile
        // The intent is on disk by the time the CLI runs; the history turns read-only before the done line.
        hooked.beforeRun = { _ in try? Self.chmod(journal, 0o400) }
        defer { try? Self.chmod(journal, 0o600) }

        var plan = ChangePlan(title: "t", ops: [
            PlanOp(kind: .mcpAdd, identitySlug: one.slug, name: "a", catalogId: "c1", newDef: def),
            PlanOp(kind: .mcpAdd, identitySlug: one.slug, name: "b", catalogId: "c2", newDef: def),
            PlanOp(kind: .mcpAdd, identitySlug: two.slug, name: "c", catalogId: "c3", newDef: def),
        ])
        let report = ex.apply(&plan)
        #expect(report.error == PlanExecutor.recordFailure)
        #expect(report.results.map(\.status) == [.failed, .skipped, .skipped])
        #expect(report.results[0].message == PlanExecutor.recordFailure)
        #expect(report.results[1...].allSatisfy { $0.message == "Skipped after an earlier error: \(PlanExecutor.recordFailure)" })
        #expect(fake.allArgs.count == 1)
        #expect(h.servers(two).isEmpty)
        // The plan itself still saved, so its state isn't lost.
        #expect(try ChangePlan.load(h.env, id: plan.id).status == .failed)
        try Self.chmod(journal, 0o600)
        // The step's intent stays unfinished for recovery to settle.
        #expect(Journal(url: journal).unfinished().map(\.name) == ["a"])
    }

    @Test func undoRecordFailureHaltsToo() throws {
        let h = try TestHome()
        let one = try h.makeProfile("one")
        let two = try h.makeProfile("two")
        let fake = FakeClaude(home: h.root)
        let hooked = HookedClaude(fake)
        let ex = PlanExecutor(env: h.env, runner: hooked, identities: [one, two])
        var plan = ChangePlan(title: "t", ops: [
            PlanOp(kind: .mcpAdd, identitySlug: one.slug, name: "a", catalogId: "c1", newDef: def),
            PlanOp(kind: .mcpAdd, identitySlug: two.slug, name: "c", catalogId: "c3", newDef: def),
        ])
        #expect(ex.apply(&plan).ok)

        var undo = try #require(ex.undoPlan(for: plan))
        let journal = h.env.journalFile
        hooked.beforeRun = { _ in try? Self.chmod(journal, 0o400) }
        defer { try? Self.chmod(journal, 0o600) }
        let report = ex.apply(&undo)
        #expect(report.error == PlanExecutor.recordFailure)
        #expect(report.results.map(\.status) == [.failed, .skipped])
        try Self.chmod(journal, 0o600)
        // Nothing was marked undone, so Undo is still offered for the original change.
        #expect(Journal(url: journal).entries(forPlan: plan.id).allSatisfy { $0.status == .done })
    }

    @Test func planSaveFailureIsReported() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        try Self.chmod(h.env.plansDir, 0o500)
        defer { try? Self.chmod(h.env.plansDir, 0o700) }

        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "new", catalogId: "c1", newDef: def)])
        let report = ex.apply(&plan)
        #expect(report.results.map(\.status) == [.done])
        #expect(report.error == PlanExecutor.recordFailure)
        #expect(!report.ok)
        #expect(h.servers(p)["new"] != nil)
    }
}

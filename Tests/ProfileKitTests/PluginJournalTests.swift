import Foundation
import Testing
@testable import ProfileKit

/// The plugin journal, its reducer, plugin plans and preferences (plan §2.6, §2.8, §2.10, §2.13).
@Suite struct PluginJournalTests {
    static let a = PluginID.of("a@m")
    static let b = PluginID.of("b@m")
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func lines(_ r: PluginJournal.Read) -> [PJLine]? {
        if case .ok(let l) = r { return l }
        return nil
    }

    static func result(_ planId: String = "pp-1", _ stepId: String = "s1", _ status: PJStatus, attempt: String = UUID().uuidString,
                       origin: PluginPlan.Origin = .manual, kind: PluginPlan.Kind = .install, member: String = "m1",
                       plugin: PluginID = PluginJournalTests.a, reason: String? = nil, effects: PJEffects? = nil,
                       settingsAfter: SettingsView? = nil) -> PJResult {
        PJResult(attemptId: attempt, planId: planId, stepId: stepId, origin: origin, kind: kind, memberKey: member, plugin: plugin,
                 status: status, reason: reason, effects: effects, settingsAfter: settingsAfter)
    }

    static func line(_ e: PJEntry, _ at: Date = PluginJournalTests.t0) -> PJLine { PJLine(at: at, entry: e) }

    static func text(_ e: PJEntry, at: Date = PluginJournalTests.t0) throws -> String { String(decoding: try PluginJournal.encode(e, at: at), as: UTF8.self) }

    /// `v` written with every object's keys in reverse order: the same JSON, spelled differently.
    static func reversed(_ v: JSONValue) -> String {
        switch v {
        case .object(let o):
            return "{" + o.keys.sorted(by: >).map { JSONValue.string($0).canonicalString + ": " + reversed(o[$0]!) }.joined(separator: ", ") + "}"
        case .array(let a): return "[" + a.map(reversed).joined(separator: ", ") + "]"
        default: return v.canonicalString
        }
    }

    static var sampleResult: PJResult {
        result("pp-1", "s1", .done, attempt: "pa-1", effects: PJEffects(added: [a, b], changed: [], listChanged: ["b@m"]),
               settingsAfter: SettingsView(enabled: ["a@m": true, "b@m": true], marketplaces: ["m": "abc"], configs: ["a@m": "def"]))
    }

    // MARK: Encoding

    @Test func encodingIsCanonicalAndRoundTrips() throws {
        let entry = PJEntry.result(Self.sampleResult)
        let data = try PluginJournal.encode(entry, at: Self.t0)
        let s = String(decoding: data, as: UTF8.self)
        #expect(!s.contains("\n") && !s.contains(": "))
        #expect(s.hasPrefix(#"{"at":"#))
        #expect(s.contains(#""type":"result""#) && s.contains(#""v":1"#))

        let parsed = try #require(Self.lines(PluginJournal.parse(data + Data([0x0A]))))
        #expect(parsed == [PJLine(at: Self.t0, entry: entry)])
        #expect(try PluginJournal.encode(parsed[0].entry, at: parsed[0].at) == data)

        // The same line with keys in another order and spaces reads back as the same entry.
        let other = Self.reversed(try JSONValue.parse(data)) + "\n"
        #expect(other != s + "\n")
        #expect(Self.lines(PluginJournal.parse(Data(other.utf8))) == parsed)
    }

    @Test func fractionalSecondsSurvive() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000.25)
        let data = try PluginJournal.encode(.cancel(PJCancel(planId: "pp-1")), at: at)
        let parsed = try #require(Self.lines(PluginJournal.parse(data + Data([0x0A]))))
        #expect(abs(try #require(parsed.first).at.timeIntervalSince(at)) < 0.001)
        #expect(String(decoding: data, as: UTF8.self).contains(".250Z"))
    }

    @Test func settingsHashesIgnoreSpelling() throws {
        let home = try TestHome()
        let key = Data(repeating: 7, count: 32)
        let one = home.root.appendingPathComponent("one.json")
        let two = home.root.appendingPathComponent("two.json")
        let three = home.root.appendingPathComponent("three.json")
        try Data(#"{"pluginConfigs":{"a@m":{"options":{"token":"SECRET-VALUE","n":1.0}}},"extraKnownMarketplaces":{"m":{"source":{"repo":"o/m","source":"github"}}},"enabledPlugins":{"a@m":true}}"#.utf8).write(to: one)
        try Data(#"{"enabledPlugins": {"a@m": true}, "extraKnownMarketplaces": {"m": {"source": {"source": "github", "repo": "o/m"}}}, "pluginConfigs": {"a@m": {"options": {"n": 1, "token": "SECRET-VALUE"}}}}"#.utf8).write(to: two)
        try Data(#"{"enabledPlugins":{"a@m":true},"pluginConfigs":{"a@m":{"options":{"n":1,"token":"OTHER-VALUE"}}}}"#.utf8).write(to: three)

        let v1 = try SettingsView.read(one.path, key: key)
        let v2 = try SettingsView.read(two.path, key: key)
        let v3 = try SettingsView.read(three.path, key: key)
        #expect(v1 == v2)
        #expect(v1.configs["a@m"] == v2.configs["a@m"])
        #expect(v1.configs["a@m"] != v3.configs["a@m"])
        #expect(v3.marketplaces.isEmpty)

        // Another key gives other hashes.
        #expect(try SettingsView.read(one.path, key: Data(repeating: 8, count: 32)).configs != v1.configs)

        // Values never reach the view or the journal line that carries it.
        let encoded = String(decoding: try JSONEncoder().encode(v1), as: UTF8.self)
        #expect(!encoded.contains("SECRET") && !encoded.contains("o/m"))
        let line = try Self.text(.result(Self.result("pp-1", "s1", .done, settingsAfter: v1)))
        #expect(!line.contains("SECRET") && !line.contains("o/m"))
    }

    @Test func settingsReadRefusesBadShapes() throws {
        let home = try TestHome()
        let key = Data(repeating: 1, count: 32)
        let f = home.root.appendingPathComponent("s.json")
        #expect(try SettingsView.read(f.path, key: key) == SettingsView())
        for bad in [#"[1]"#, #"{"enabledPlugins":[]}"#, #"{"enabledPlugins":{"a@m":"yes"}}"#, #"{"pluginConfigs":3}"#, "{"] {
            try Data(bad.utf8).write(to: f)
            #expect(throws: SettingsView.ReadError.unreadable) { try SettingsView.read(f.path, key: key) }
        }
    }

    // MARK: Parsing

    @Test func tornTailIsSkipped() throws {
        let good = try Self.text(.cancel(PJCancel(planId: "pp-1")))
        let data = Data((good + "\n" + #"{"v":1,"type":"res"#).utf8)
        #expect(Self.lines(PluginJournal.parse(data))?.count == 1)
    }

    @Test func appendAfterATornTailAddsAMarker() throws {
        let home = try TestHome()
        let env = home.env
        let first = try Self.text(.cancel(PJCancel(planId: "pp-1")))
        try Data((first + "\n" + #"{"v":1,"ty"#).utf8).write(to: env.pluginJournalFile)
        try PluginJournal.append(env, .cancel(PJCancel(planId: "pp-2")), at: Self.t0)
        let text = String(decoding: try Data(contentsOf: env.pluginJournalFile), as: UTF8.self)
        let second = try Self.text(.cancel(PJCancel(planId: "pp-2")))
        #expect(text == first + "\n" + #"{"v":1,"ty"# + "\n" + #"{"type":"torn","v":1}"# + "\n" + second + "\n")
        let parsed = try #require(Self.lines(PluginJournal.read(env)))
        #expect(parsed.map(\.entry) == [.cancel(PJCancel(planId: "pp-1")), .cancel(PJCancel(planId: "pp-2"))])
        #expect(PluginHistory.load(env)?.isCancelled("pp-2") == true)
    }

    @Test func damagedMiddleLineStopsEverything() throws {
        let home = try TestHome()
        let good = try Self.text(.cancel(PJCancel(planId: "pp-1")))
        try Data((good + "\n{not json\n" + good + "\n").utf8).write(to: home.env.pluginJournalFile)
        #expect(Self.lines(PluginJournal.read(home.env)) == nil)
        #expect(PluginHistory.load(home.env) == nil)
    }

    @Test func newerLinesAreSkipped() throws {
        let good = try Self.text(.cancel(PJCancel(planId: "pp-1")))
        let at = PluginJournal.formatAt(Self.t0)
        let text = [
            #"{"v":1,"type":"future","at":"\#(at)","x":1}"#,
            #"{"v":2,"type":"cancel","at":"\#(at)","planId":"pp-9"}"#,
            #"{"v":1,"at":"\#(at)"}"#,
            "   ",
            good,
        ].joined(separator: "\n") + "\n"
        let parsed = try #require(Self.lines(PluginJournal.parse(Data(text.utf8))))
        #expect(parsed.map(\.entry) == [.cancel(PJCancel(planId: "pp-1"))])
    }

    @Test func badLinesAreDamage() throws {
        let at = PluginJournal.formatAt(Self.t0)
        for bad in [
            #"[1,2]"#,
            #""text""#,
            #"{"v":1,"type":"cancel","at":"yesterday","planId":"pp-1"}"#,
            #"{"v":1,"type":"cancel","planId":"pp-1"}"#,
            #"{"v":1,"type":"cancel","at":"\#(at)"}"#,
            #"{"v":1,"type":"result","at":"\#(at)","planId":"pp-1"}"#,
        ] {
            let data = Data((bad + "\n").utf8)
            #expect(Self.lines(PluginJournal.parse(data)) == nil, "\(bad)")
        }
    }

    @Test func unreadableOrLinkedJournalIsDamaged() throws {
        let home = try TestHome()
        let env = home.env
        #expect(Self.lines(PluginJournal.read(env)) == [])
        let real = home.root.appendingPathComponent("elsewhere.jsonl")
        try Data().write(to: real)
        try FileManager.default.createSymbolicLink(at: env.pluginJournalFile, withDestinationURL: real)
        #expect(Self.lines(PluginJournal.read(env)) == nil)
        try FileManager.default.removeItem(at: env.pluginJournalFile)
        try PluginJournal.append(env, .cancel(PJCancel(planId: "pp-1")), at: Self.t0)
        chmod(env.pluginJournalFile.path, 0)
        defer { chmod(env.pluginJournalFile.path, 0o600) }
        #expect(Self.lines(PluginJournal.read(env)) == nil)
    }

    @Test func startNewKeepsTheOldFile() throws {
        let home = try TestHome()
        let env = home.env
        #expect(try PluginJournal.startNewLocked(env, now: Self.t0) == nil)
        try Data("{broken\nmore\n".utf8).write(to: env.pluginJournalFile)
        #expect(PluginHistory.load(env) == nil)

        let kept = try #require(try PluginJournal.startNewLocked(env, now: Self.t0))
        #expect(kept.lastPathComponent == "plugin-journal-20270115-080000.jsonl")
        #expect(!FileOps.entryExists(env.pluginJournalFile))
        #expect(PluginHistory.load(env)?.lines.isEmpty == true)
        #expect(String(decoding: try Data(contentsOf: kept), as: UTF8.self) == "{broken\nmore\n")

        try Data("x\ny\n".utf8).write(to: env.pluginJournalFile)
        let again = try #require(try PluginJournal.startNewLocked(env, now: Self.t0))
        #expect(again.lastPathComponent == "plugin-journal-20270115-080000-2.jsonl")
    }

    // MARK: Plans

    @Test func planIDs() {
        #expect(PluginPlan.isID(PluginPlan.newID()))
        for bad in ["pp-", "PP-abc", "pp-ABC", "pp-../x", "../x", "pp-a/b", "20261204-101010-ab12", "pp-" + String(repeating: "a", count: 62)] {
            #expect(!PluginPlan.isID(bad), "\(bad)")
        }
        #expect(PluginPlan.isID("pp-" + String(repeating: "a", count: 61)))
    }

    @Test func plansAreWrittenOnce() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        #expect(try PluginPlan.load(r.env, plan.id) == plan)
        #expect(throws: (any Error).self) { try plan.save(r.env) }
        #expect(PluginPlan.all(r.env).map(\.id) == [plan.id])
        let mode = try FileManager.default.attributesOfItem(atPath: PluginPlan.file(r.env, plan.id).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func plansThatDontMatchAreRefused() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let data = try Data(contentsOf: PluginPlan.file(r.env, plan.id))

        // Copied under another ID.
        let other = PluginPlan.newID()
        try data.write(to: PluginPlan.file(r.env, other))
        #expect(throws: (any Error).self) { try PluginPlan.load(r.env, other) }

        // A newer version.
        var o = try #require(try JSONValue.parse(data).objectValue)
        o["v"] = .int(2)
        try FileOps.atomicWrite(Data(JSONValue.object(o).canonicalString.utf8), to: PluginPlan.file(r.env, plan.id))
        #expect(throws: (any Error).self) { try PluginPlan.load(r.env, plan.id) }
        #expect(PluginPlan.all(r.env).isEmpty)

        #expect(throws: (any Error).self) { try PluginPlan.load(r.env, "../plans/x") }
    }

    // MARK: Plan status

    /// A saved two-step plan: s1 installs a, s2 installs b, both on the default member.
    static func twoSteps(origin: PluginPlan.Origin = .manual) throws -> (PluginRun, PluginPlan) {
        let r = try PluginRun(plugins: [.init("a"), .init("b")], enabled: ["a@m": true, "b@m": true])
        let plan = try r.plan([r.step("s1", "a@m", origin: origin), r.step("s2", "b@m", origin: origin)], origin: origin)
        return (r, plan)
    }

    @Test func planStatus() throws {
        let (_, plan) = try Self.twoSteps()
        let id = plan.id
        func status(_ entries: [PJEntry], now: Date? = nil) -> PluginHistory.PlanStatus {
            PluginHistory(entries.map { Self.line($0) }).status(plan, now: now ?? plan.createdAt)
        }
        #expect(status([]) == .pending)
        #expect(status([.result(Self.result(id, "s1", .done))]) == .partial)
        #expect(status([.result(Self.result(id, "s1", .done)), .result(Self.result(id, "s2", .noChange))]) == .applied)
        #expect(status([.result(Self.result(id, "s1", .failed)), .result(Self.result(id, "s2", .failed))]) == .failed)
        #expect(status([.result(Self.result(id, "s1", .failed)), .result(Self.result(id, "s2", .stale))]) == .failed)
        #expect(status([.result(Self.result(id, "s1", .failed))]) == .partial)

        // An acknowledged step never counts as applied.
        let halt = Self.result(id, "s1", .unexpected, attempt: "pa-h", reason: PJReason.postcondition)
        let acked: [PJEntry] = [.result(halt), .result(Self.result(id, "s2", .done)), .haltCleared(PJHaltCleared(attemptIds: ["pa-h"]))]
        #expect(PluginHistory(acked.map { Self.line($0) }).stepState(id, "s1") == .acknowledged)
        #expect(status(acked) == .partial)
        #expect(status([.result(halt), .haltCleared(PJHaltCleared(attemptIds: ["pa-h"]))]) == .partial)

        // A newer result for the same step replaces the older one.
        #expect(status([.result(Self.result(id, "s1", .failed)), .result(Self.result(id, "s1", .done)),
                        .result(Self.result(id, "s2", .done))]) == .applied)

        // Cancel.
        #expect(status([.cancel(PJCancel(planId: id))]) == .cancelled)
        #expect(status([.result(Self.result(id, "s1", .done)), .result(Self.result(id, "s2", .done)), .cancel(PJCancel(planId: id))]) == .applied)

        // Other plans' lines don't count.
        #expect(status([.result(Self.result("pp-other", "s1", .done)), .cancel(PJCancel(planId: "pp-other"))]) == .pending)
    }

    @Test func manualPlansExpireAutoPlansDont() throws {
        let (_, manual) = try Self.twoSteps()
        let later = manual.createdAt.addingTimeInterval(PluginPlan.ttl)
        let h = PluginHistory()
        #expect(h.status(manual, now: later.addingTimeInterval(-1)) == .pending)
        #expect(h.status(manual, now: later) == .expired)
        let pair = PairKey(member: manual.steps[0].memberKey, plugin: Self.a)
        #expect(h.hasOutstanding(manual, pair: pair, now: later.addingTimeInterval(-1)))
        #expect(!h.hasOutstanding(manual, pair: pair, now: later))

        let done = PluginHistory([Self.line(.result(Self.result(manual.id, "s1", .done))),
                                  Self.line(.result(Self.result(manual.id, "s2", .done)))])
        #expect(done.status(manual, now: later) == .applied)

        let (_, auto) = try Self.twoSteps(origin: .auto)
        #expect(h.status(auto, now: auto.createdAt.addingTimeInterval(30 * 24 * 3600)) == .pending)
    }

    @Test func runningIsSeenFromAnotherReader() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        var seen: (PluginHistory.StepState, PluginHistory.PlanStatus)?
        let env = r.env
        r.fake.beforeSpawn = { args, _ in
            // A fresh read from disk, as another process would make. The setup check that follows runs too: skip it.
            if args[1] == "install", let h = PluginHistory.load(env) { seen = (h.stepState(plan.id, "s1"), h.status(plan, now: plan.createdAt)) }
        }
        #expect(r.apply(plan).ok)
        #expect(seen?.0 == .running)
        #expect(seen?.1 == .running)
        #expect(r.history.status(plan, now: r.clock.now) == .applied)
        #expect(r.history.runningIntents.isEmpty)
    }

    // MARK: Backoff

    @Test func backoffDoublesAndCaps() {
        let hour: TimeInterval = 3600
        func until(_ statuses: [(PJStatus, PluginPlan.Origin)], kind: PluginPlan.Kind = .install) -> Date? {
            let lines = statuses.enumerated().map { i, s in
                Self.line(.result(Self.result(s.0 == .done ? "pp-d" : "pp-\(i)", "s1", s.0, origin: s.1)), Self.t0.addingTimeInterval(Double(i) * hour))
            }
            return PluginHistory(lines).backoffUntil(member: "m1", plugin: Self.a, kind: kind)
        }
        func at(_ i: Int, plus h: Double) -> Date { Self.t0.addingTimeInterval(Double(i) * hour + h * hour) }

        #expect(until([]) == nil)
        #expect(until([(.failed, .auto)]) == at(0, plus: 6))
        #expect(until([(.failed, .auto), (.stale, .auto)]) == at(1, plus: 12))
        #expect(until([(.failed, .auto), (.failed, .auto), (.failed, .auto)]) == at(2, plus: 24))
        #expect(until(Array(repeating: (.failed, .auto), count: 4)) == at(3, plus: 48))
        #expect(until(Array(repeating: (.failed, .auto), count: 9)) == at(8, plus: 48))
        // A success resets the count; only failures after it count.
        #expect(until([(.failed, .auto), (.failed, .auto), (.done, .auto)]) == nil)
        #expect(until([(.failed, .auto), (.noChange, .auto), (.failed, .auto)]) == at(2, plus: 6))
        // Manual failures and halts don't count.
        #expect(until([(.failed, .manual)]) == nil)
        #expect(until([(.failed, .auto), (.failed, .manual)]) == at(0, plus: 6))
        #expect(until([(.failed, .auto), (.unexpected, .auto), (.failed, .auto)]) == at(2, plus: 12))
        // Other kinds, members and plugins are separate.
        #expect(until([(.failed, .auto)], kind: .update) == nil)
        let other = PluginHistory([Self.line(.result(Self.result("pp-1", "s1", .failed, origin: .auto, member: "m2")))])
        #expect(other.backoffUntil(member: "m1", plugin: Self.a, kind: .install) == nil)
        #expect(other.backoffUntil(member: "m2", plugin: Self.b, kind: .install) == nil)
    }

    // MARK: Derived state

    @Test func pendingSetupQueuesAndClears() {
        var entries: [PJEntry] = [
            .result(Self.result("pp-1", "s1", .done, effects: PJEffects(added: [Self.b]))),
            .result(Self.result("pp-2", "s1", .failed, member: "m2")),
        ]
        let k = { (m: String, p: PluginID) in PairKey(member: m, plugin: p) }
        func pending() -> [PairKey] { PluginHistory(entries.map { Self.line($0) }).pendingSetup }
        #expect(pending() == [k("m1", Self.a), k("m1", Self.b)])
        entries.append(.setupCheck(PJSetupCheck(plugin: Self.a, memberKey: "m1", keys: ["region"], unavailable: false)))
        #expect(pending() == [k("m1", Self.b)])
        entries.append(.setupCheck(PJSetupCheck(plugin: Self.b, memberKey: "m1", keys: nil, unavailable: true)))
        #expect(pending().isEmpty)
        // A later install queues the pair again.
        entries.append(.result(Self.result("pp-3", "s1", .done)))
        #expect(pending() == [k("m1", Self.a)])
    }

    @Test func priorEffectsAndCheckpoint() {
        let v1 = SettingsView(enabled: ["a@m": true])
        let v2 = SettingsView(enabled: ["a@m": true, "b@m": true])
        let h = PluginHistory([
            Self.line(.result(Self.result("pp-1", "s1", .done, effects: PJEffects(added: [Self.a, Self.b], listChanged: ["b@m"]), settingsAfter: v1))),
            Self.line(.result(Self.result("pp-1", "s2", .noChange, member: "m2", settingsAfter: v2))),
            Self.line(.result(Self.result("pp-1", "s3", .failed, member: "m2", effects: PJEffects(added: [Self.b]), settingsAfter: v1))),
            Self.line(.result(Self.result("pp-2", "s1", .done, effects: PJEffects(added: [Self.a], listChanged: ["a@m"])))),
        ])
        #expect(h.priorEffects("pp-1", memberKey: "m1") == PriorEffects(listOn: [Self.b], installed: [Self.a, Self.b]))
        #expect(h.priorEffects("pp-1", memberKey: "m2") == PriorEffects(listOn: [Self.b], installed: []))
        #expect(h.checkpoint("pp-1") == v2)
        #expect(h.checkpoint("pp-2") == nil)
        #expect(h.checkpoint("pp-3") == nil)
    }

    @Test func haltsFeedTheDriftContext() {
        let h = PluginHistory([
            Self.line(.result(Self.result("pp-1", "s1", .unexpected, attempt: "x1", reason: PJReason.otherId))),
            Self.line(.result(Self.result("pp-1", "s2", .unresolved, attempt: "x2", plugin: Self.b, reason: PJReason.keyMissing))),
            Self.line(.result(Self.result("pp-2", "s1", .unexpected, attempt: "x3", member: "m2", reason: PJReason.postcondition))),
            Self.line(.haltCleared(PJHaltCleared(attemptIds: ["x3"]))),
            Self.line(.setupCheck(PJSetupCheck(plugin: Self.a, memberKey: "m2", keys: ["region"], unavailable: false))),
            Self.line(.setupCheck(PJSetupCheck(plugin: Self.b, memberKey: "m2", keys: [], unavailable: false))),
        ])
        #expect(h.isHalted)
        #expect(h.stepState("pp-2", "s1") == .acknowledged)
        #expect(h.stepState("pp-1", "s1") == .halted)
        var ctx = DriftContext()
        h.apply(to: &ctx)
        #expect(ctx.otherIdConflict == [PairKey(member: "m1", plugin: Self.a)])
        #expect(ctx.unresolved == [PairKey(member: "m1", plugin: Self.b)])
        #expect(ctx.needsSetup == [PairKey(member: "m2", plugin: Self.a): ["region"]])

        let cleared = PluginHistory(h.lines + [Self.line(.haltCleared(PJHaltCleared(attemptIds: ["x1", "x2"])))])
        #expect(!cleared.isHalted)
    }

    // MARK: Preferences

    @Test func prefsLoadAndUpdate() throws {
        let home = try TestHome()
        let env = home.env
        #expect(PluginPrefs.load(env) == .ok(PluginPrefs()))

        try PluginPrefs.update(env) { $0.autoInstall = true; $0.syncOff = ["z", "b", "m"] }
        #expect(PluginPrefs.load(env).prefs == PluginPrefs(autoInstall: true, autoUpdate: false, syncOff: ["z", "b", "m"]))
        let o = try #require(try JSONValue.parse(Data(contentsOf: env.pluginPrefsFile)).objectValue)
        #expect(o["syncOff"] == .array(["b", "m", "z"]))
        #expect(o["v"] == .int(1))

        // Extra keys are ignored.
        try Data(#"{"v":1,"autoInstall":false,"autoUpdate":true,"syncOff":["k"],"later":{"x":1}}"#.utf8).write(to: env.pluginPrefsFile)
        #expect(PluginPrefs.load(env).prefs == PluginPrefs(autoInstall: false, autoUpdate: true, syncOff: ["k"]))
        #expect(PluginPrefs(syncOff: ["k"]).isSyncOn("j") && !PluginPrefs(syncOff: ["k"]).isSyncOn("k"))
    }

    @Test func badPrefsAreUnreadableUntilReset() throws {
        let home = try TestHome()
        let env = home.env
        for bad in [
            #"{"v":2,"autoInstall":false,"autoUpdate":false,"syncOff":[]}"#,
            #"{"v":1,"autoInstall":"yes","autoUpdate":false,"syncOff":[]}"#,
            #"{"v":1,"autoInstall":false,"syncOff":[]}"#,
            #"{"v":1,"autoInstall":false,"autoUpdate":false,"syncOff":[1]}"#,
            #"{"v":1,"autoInstall":false,"autoUpdate":false,"syncOff":"m"}"#,
            "[]", "{",
        ] {
            try Data(bad.utf8).write(to: env.pluginPrefsFile)
            #expect(PluginPrefs.load(env) == .unreadable, "\(bad)")
            #expect(throws: (any Error).self) { try PluginPrefs.update(env) { $0.autoInstall = true } }
            #expect(String(decoding: try Data(contentsOf: env.pluginPrefsFile), as: UTF8.self) == bad)
        }
        try PluginPrefs.reset(env)
        #expect(PluginPrefs.load(env) == .ok(PluginPrefs()))
    }

    @Test func cliVersionGate() {
        for ok in ["2.1.332", "2.1.400", "2.2.0", "3.0.0", "2.1.332 (Claude Code)", " 2.1.400"] {
            #expect(PluginCLI.isSupported(ok), "\(ok)")
        }
        for no in [nil, "", "2.1.331", "2.0.999", "1.9.999", "2.1", "garbage", "v2.1.400", "2.1.x"] as [String?] {
            #expect(!PluginCLI.isSupported(no), "\(String(describing: no))")
        }
    }
}

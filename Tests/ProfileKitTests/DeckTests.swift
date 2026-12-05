import Foundation
import Testing
@testable import ProfileKit

/// The v2 engine: one list for every account, safe Sync, Review choices, undo covering the server list.
@Suite struct DeckTests {
    struct World {
        let h: TestHome
        let fake: FakeClaude
        var ids: [Identity]
        var scan: MachineScan { h.scan() }
        var ex: PlanExecutor { PlanExecutor(env: h.env, runner: fake, identities: scan.identities) }
        func report(_ c: Catalog) -> DriftReport {
            PlanBuilder.driftReport(env: h.env, scan: scan, catalog: c, canonicalizer: Canonicalizer(runner: fake, env: h.env))
        }
    }

    func world(_ profiles: [String: [String: JSONValue]]) throws -> World {
        let h = try TestHome()
        var ids: [Identity] = []
        for name in profiles.keys.sorted() { ids.append(try h.makeProfile(name, servers: profiles[name]!)) }
        return World(h: h, fake: FakeClaude(home: h.root), ids: ids)
    }

    /// Imports, applies the first-run change, returns the catalog.
    func firstRun(_ w: World) -> Catalog {
        let imp = Deck.simpleImport(scan: w.scan, settings: AppSettings())
        let new = w.report(imp.catalog)
        var plan = Deck.changePlan(scan: w.scan, old: nil, new: new, title: "Use all on every account")
        #expect(w.ex.apply(&plan, newCatalog: imp.catalog).ok)
        return Catalog.load(w.h.env)!
    }

    @Test func firstRunPicksMostCommonAndAddsEverywhere() throws {
        let w = try world([
            "a": ["gh": .stdio("gh"), "only": .stdio("o")],
            "b": ["gh": .stdio("gh")],
            "c": ["gh": .stdio("gh-other")],
        ])
        let imp = Deck.simpleImport(scan: w.scan, settings: AppSettings())
        #expect(imp.serverCount == 2 && imp.accountCount == 3)
        #expect(imp.catalog.servers.values.first { $0.name == "gh" }?.def["command"] == "gh")
        #expect(imp.catalog.profiles.values.allSatisfy { $0.overrides.isEmpty && $0.add.isEmpty && $0.remove.isEmpty })
        let c = firstRun(w)
        #expect(w.h.servers(w.ids[1])["only"] != nil) // added to b
        #expect(w.h.servers(w.ids[2])["gh"]?["command"] == "gh-other") // different copy never overwritten
        let items = Deck.reviewItems(scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        #expect(items.map(\.id) == ["editedOutside/gh"])
        #expect(items[0].slugs == ["c"])
    }

    @Test func syncIsOnlySafeStepsAndNamedForWhatItDoes() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        var c = firstRun(w)
        // Outside the app: x removed from b, z appears on a.
        Deck.addServer(name: "zoo", def: .stdio("zoo"), catalog: &c)
        try c.save(w.h.env)
        try w.h.makeProfile("b", servers: [:])
        let sync = Deck.syncPlan(scan: w.scan, report: w.report(c))
        #expect(sync.ops.allSatisfy { $0.included })
        #expect(!sync.ops.contains { $0.identitySlug == "b" && $0.name == "x" }) // removed outside: not re-added
        #expect(Deck.writes(sync).map { "\($0.identitySlug):\($0.name)" }.sorted() == ["a:zoo", "b:zoo"])
        #expect(sync.title == "Update 2 accounts")
        let one = Deck.syncPlan(scan: w.scan, report: w.report(c), only: ["a"])
        #expect(one.title == "Add zoo to a")
    }

    @Test func editingAServerUpdatesUntrackedIdenticalCopiesToo() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        // A catalog written by v1 where nothing was tracked yet.
        var c = Catalog()
        let id = Deck.addServer(name: "x", def: .stdio("x"), catalog: &c)
        Deck.setKeepInStep("a", on: true, catalog: &c)
        Deck.setKeepInStep("b", on: true, catalog: &c)
        try c.save(w.h.env)
        let old = w.report(c)
        var n = c
        n.servers[id]!.def = .stdio("x2")
        var plan = Deck.changePlan(scan: w.scan, old: old, new: w.report(n), title: "Save x")
        #expect(Deck.writes(plan).map(\.kind) == [.mcpReplace, .mcpReplace])
        #expect(w.ex.apply(&plan, newCatalog: n).ok)
        #expect(w.ids.allSatisfy { w.h.servers($0)["x"]?["command"] == "x2" })
        // One undo puts back both the list and the files.
        var undo = try #require(w.ex.undoPlan(for: plan))
        #expect(w.ex.undoBlocker(for: plan) == nil)
        #expect(w.ex.apply(&undo).ok)
        #expect(Catalog.load(w.h.env) == c)
        #expect(w.ids.allSatisfy { w.h.servers($0)["x"]?["command"] == "x" })
    }

    @Test func deleteAndRenameRemoveEverywhere() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        let c = firstRun(w)
        let id = c.serverID(named: "x")!
        var r = c
        r.servers[id]!.name = "y"
        var plan = Deck.changePlan(scan: w.scan, old: w.report(c), new: w.report(r), title: "Rename")
        #expect(w.ex.apply(&plan, newCatalog: r).ok)
        #expect(w.ids.allSatisfy { w.h.servers($0)["x"] == nil && w.h.servers($0)["y"] != nil })
        var d = r
        d.deleteServer(id)
        var del = Deck.changePlan(scan: w.scan, old: w.report(r), new: w.report(d), title: "Delete")
        #expect(w.ex.apply(&del, newCatalog: d).ok)
        #expect(w.ids.allSatisfy { w.h.servers($0).isEmpty })
    }

    @Test func undoRefusesWhenTheListChangedSince() throws {
        let w = try world(["a": [:]])
        var c = firstRun(w)
        let before = c
        Deck.addServer(name: "n", def: .stdio("n"), catalog: &c)
        var plan = Deck.changePlan(scan: w.scan, old: w.report(before), new: w.report(c), title: "Add n")
        #expect(w.ex.apply(&plan, newCatalog: c).ok)
        var later = c
        Deck.addServer(name: "m", def: .stdio("m"), catalog: &later)
        try later.save(w.h.env)
        #expect(w.ex.undoBlocker(for: plan) == "The server list changed since.")
        var undo = try #require(w.ex.undoPlan(for: plan))
        let rep = w.ex.apply(&undo)
        #expect(!rep.ok)
        #expect(Catalog.load(w.h.env) == later)
        #expect(w.h.servers(w.ids[0])["n"] != nil)
    }

    @Test func undoRefusesWhenAFileChangedSince() throws {
        let w = try world(["a": [:]])
        var c = firstRun(w)
        let before = c
        Deck.addServer(name: "n", def: .stdio("n"), catalog: &c)
        var plan = Deck.changePlan(scan: w.scan, old: w.report(before), new: w.report(c), title: "Add n")
        #expect(w.ex.apply(&plan, newCatalog: c).ok)
        // Something else in the file changing (Claude rewrites it constantly) doesn't get in the way.
        try w.h.makeProfile("a", servers: ["n": .stdio("n"), "other": .stdio("o")])
        #expect(w.ex.undoBlocker(for: plan) == nil)
        // The server this change added being edited does.
        try w.h.makeProfile("a", servers: ["n": .stdio("edited"), "other": .stdio("o")])
        #expect(w.ex.undoBlocker(for: plan) == "n on a changed since.")
        try w.h.makeProfile("a", servers: ["other": .stdio("o")])
        #expect(w.ex.undoBlocker(for: plan) == "n on a changed since.")
    }

    @Test func keepTheirsSticksAcrossSyncAndIsNotAnExtra() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        let c = firstRun(w)
        try w.h.makeProfile("b", servers: ["x": .stdio("mine")]) // edited outside
        let items = Deck.reviewItems(scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        let item = try #require(items.first)
        #expect(item.kind == .editedOutside && item.slugs == ["b"])
        let res = Deck.resolve(item, .keepTheirs, scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        let nc = try #require(res.catalog)
        var plan = Deck.changePlan(scan: w.scan, old: w.report(c), new: w.report(nc), title: res.title, extra: res.ops)
        #expect(w.ex.apply(&plan, newCatalog: nc).ok)
        let after = Catalog.load(w.h.env)!
        let rep = w.report(after)
        #expect(Deck.writes(Deck.syncPlan(scan: w.scan, report: rep)).isEmpty)
        #expect(Deck.reviewItems(scan: w.scan, report: rep, catalog: after, settings: AppSettings()).isEmpty)
        #expect(w.h.servers(w.ids[1])["x"]?["command"] == "mine")
        #expect(Deck.accounts(for: after.serverID(named: "x")!, catalog: after, slugs: ["a", "b"]) == ["a"])
    }

    @Test func useEverywhereOverwritesTheOutsideEdit() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        let c = firstRun(w)
        try w.h.makeProfile("b", servers: ["x": .stdio("mine")])
        let item = Deck.reviewItems(scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())[0]
        let res = Deck.resolve(item, .useEverywhere, scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        var plan = ChangePlan(title: res.title, ops: res.ops)
        #expect(w.ex.apply(&plan).ok)
        #expect(w.h.servers(w.ids[1])["x"]?["command"] == "x")
    }

    @Test func removedOutsideChoices() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        let c = firstRun(w)
        try w.h.makeProfile("b", servers: [:])
        let item = Deck.reviewItems(scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())[0]
        #expect(item.kind == .removedOutside)
        let back = Deck.resolve(item, .addBack, scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        #expect(back.ops.map(\.kind) == [.mcpAdd])
        let off = Deck.resolve(item, .leaveOff, scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        var plan = Deck.changePlan(scan: w.scan, old: w.report(c), new: w.report(off.catalog!), title: off.title, extra: off.ops)
        #expect(Deck.writes(plan).isEmpty)
        #expect(w.ex.apply(&plan, newCatalog: off.catalog!).ok)
        let after = Catalog.load(w.h.env)!
        #expect(Deck.reviewItems(scan: w.scan, report: w.report(after), catalog: after, settings: AppSettings()).isEmpty)
        #expect(ManagedState.load(w.h.env, slug: "b").entries["x"] == nil)
    }

    @Test func extraOnOneAccount() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        let c = firstRun(w)
        try w.h.makeProfile("b", servers: ["x": .stdio("x"), "foo": .stdio("foo")])
        let item = Deck.reviewItems(scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())[0]
        #expect(item.kind == .extra && item.slugs == ["b"])
        let ign = Deck.resolve(item, .ignore, scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        #expect(Deck.reviewItems(scan: w.scan, report: w.report(c), catalog: c, settings: ign.settings!).isEmpty)
        let all = Deck.resolve(item, .addToAll, scan: w.scan, report: w.report(c), catalog: c, settings: AppSettings())
        var plan = Deck.changePlan(scan: w.scan, old: w.report(c), new: w.report(all.catalog!), title: all.title)
        #expect(w.ex.apply(&plan, newCatalog: all.catalog!).ok)
        #expect(w.h.servers(w.ids[0])["foo"]?["command"] == "foo")
        #expect(ManagedState.load(w.h.env, slug: "b").entries["foo"] != nil) // tracked, not rewritten
    }

    @Test func onlyOnSomeAccountsRoundTrips() throws {
        let w = try world(["a": [:], "b": [:], "c": [:]])
        var c = firstRun(w)
        let id = Deck.addServer(name: "s", def: .stdio("s"), catalog: &c)
        #expect(Deck.accounts(for: id, catalog: c, slugs: ["a", "b", "c"]) == ["a", "b", "c"])
        Deck.setAccounts(id, to: ["b"], catalog: &c)
        #expect(Deck.accounts(for: id, catalog: c, slugs: ["a", "b", "c"]) == ["b"])
        Deck.setAccounts(id, to: ["a", "b", "c"], catalog: &c)
        #expect(c.profiles.values.allSatisfy { $0.remove.isEmpty && $0.add.isEmpty })
        // A server outside the main set goes on add lists.
        let side = c.addServer(name: "side", def: .stdio("side"))
        Deck.setAccounts(side, to: ["c"], catalog: &c)
        #expect(c.profiles["c"]!.add == [side])
        #expect(Deck.isExpressible(side, catalog: c))
    }

    @Test func overridesAreReadOnlyUntilMadeTheSame() throws {
        var c = Catalog()
        let id = Deck.addServer(name: "gh", def: .stdio("gh"), catalog: &c)
        Deck.setKeepInStep("p", on: true, catalog: &c)
        c.profiles["p"]!.overrides.append(.init(serverId: id, pointer: "/env/X", op: .set, value: "1"))
        #expect(!Deck.isExpressible(id, catalog: c))
        Deck.makeSameEverywhere(id, catalog: &c)
        #expect(Deck.isExpressible(id, catalog: c))
    }

    @Test func keepInStepOffStopsTracking() throws {
        let w = try world(["a": ["x": .stdio("x")], "b": ["x": .stdio("x")]])
        var c = firstRun(w)
        #expect(!ManagedState.load(w.h.env, slug: "b").entries.isEmpty)
        Deck.setKeepInStep("b", on: false, catalog: &c)
        var plan = ChangePlan(title: "Stop", ops: Deck.untrackAll(w.h.env, slug: "b"))
        #expect(w.ex.apply(&plan, newCatalog: c).ok)
        #expect(ManagedState.load(w.h.env, slug: "b").entries.isEmpty)
        #expect(w.h.servers(w.ids[1])["x"] != nil)
        #expect(!w.report(c).managed.contains("b"))
    }

    @Test func replacedPendingAndSettingsDecodeOld() throws {
        let h = try TestHome()
        try ChangePlan(title: "old", ops: []).save(h.env)
        #expect(ChangePlan.replacePending(h.env).count == 1)
        #expect(ChangePlan.pending(h.env).isEmpty)
        try Data(#"{"terminalApp":"iTerm"}"#.utf8).write(to: h.env.settingsFile)
        let s = AppSettings.load(h.env)
        #expect(s.terminalApp == "iTerm" && s.hiddenAccounts == ["claude-explicit"] && s.ignored.isEmpty)
        #expect(s.isHidden("claude-explicit"))
    }

    @Test func lockIsExclusiveAndReleases() throws {
        let h = try TestHome()
        let a = try #require(AppLock.tryAcquire(h.env).lock)
        // A second open in the same process conflicts like another process would.
        guard case .busy = AppLock.tryAcquire(h.env) else { Issue.record("expected busy"); return }
        a.release()
        a.release()
        #expect(a.isReleased)
        let b = try #require(AppLock.tryAcquire(h.env).lock)
        b.release()
    }
}

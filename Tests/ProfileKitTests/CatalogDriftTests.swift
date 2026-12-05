import Foundation
import Testing
@testable import ProfileKit

@Suite struct ResolverTests {
    func sample() -> (Catalog, a: String, b: String, c: String) {
        var cat = Catalog()
        let a = cat.addServer(name: "alpha", def: .stdio("npx", args: ["alpha"], env: ["KEY": "${ALPHA_KEY}"]))
        let b = cat.addServer(name: "beta", def: .http("https://beta.example/mcp"))
        let c = cat.addServer(name: "gamma", def: .stdio("gamma"))
        let core = cat.addSet(name: "Core", serverIds: [a, b])
        cat.profiles["p1"] = Catalog.ProfileSpec(setIds: [core])
        cat.profiles["p2"] = Catalog.ProfileSpec(setIds: [core], add: [c], remove: [b])
        return (cat, a, b, c)
    }

    @Test func setsAddsRemoves() {
        let (cat, _, _, _) = sample()
        #expect(Resolver.resolve(catalog: cat, identitySlug: "p1").servers.keys.sorted() == ["alpha", "beta"])
        #expect(Resolver.resolve(catalog: cat, identitySlug: "p2").servers.keys.sorted() == ["alpha", "gamma"])
        let none = Resolver.resolve(catalog: cat, identitySlug: "nobody")
        #expect(!none.managed && none.servers.isEmpty)
    }

    @Test func overridesApplyPerProfile() {
        var (cat, a, _, _) = sample()
        cat.profiles["p1"]!.overrides = [Catalog.Override(serverId: a, pointer: "/env/KEY", op: .set, value: "${P1_KEY}")]
        let r = Resolver.resolve(catalog: cat, identitySlug: "p1")
        #expect(r.servers["alpha"]?.def["env"]?["KEY"] == "${P1_KEY}")
        #expect(r.servers["alpha"]?.problem == nil)
        #expect(Resolver.resolve(catalog: cat, identitySlug: "p2").servers["alpha"]?.def["env"]?["KEY"] == "${ALPHA_KEY}")
    }

    @Test func protectedPointerRejected() {
        var (cat, a, _, _) = sample()
        cat.profiles["p1"]!.overrides = [Catalog.Override(serverId: a, pointer: "/command", op: .set, value: "evil")]
        let r = Resolver.resolve(catalog: cat, identitySlug: "p1")
        if case .badOverride = r.servers["alpha"]?.problem {} else { Issue.record("expected badOverride") }
        #expect(r.servers["alpha"]?.def["command"] == "npx")
    }

    @Test func duplicateNamesFlagged() {
        var (cat, _, _, _) = sample()
        let dup = cat.addServer(name: "alpha", def: .stdio("other"))
        cat.profiles["p1"]!.add = [dup]
        if case .duplicateName = Resolver.resolve(catalog: cat, identitySlug: "p1").servers["alpha"]?.problem {} else { Issue.record("expected duplicateName") }
    }

    @Test func orphanOverridesReported() {
        var (cat, _, _, c) = sample()
        cat.profiles["p1"]!.overrides = [Catalog.Override(serverId: c, pointer: "/args", op: .set, value: ["x"])]
        #expect(Resolver.resolve(catalog: cat, identitySlug: "p1").orphanOverrides.count == 1)
    }

    @Test func variablesAndDefaults() {
        let def: JSONValue = .stdio("x", args: ["${A}", "${B:-fallback}"], env: ["C": "pre-${C}-post"])
        #expect(Catalog.referencedVariables(in: def) == ["A", "B", "C"])
        #expect(Catalog.hasDefault("B", in: def))
        #expect(!Catalog.hasDefault("A", in: def))
    }

    @Test func validation() {
        #expect(Resolver.basicValidation(["type": "stdio"]) != nil)
        #expect(Resolver.basicValidation(["type": "http"]) != nil)
        #expect(Resolver.basicValidation(.stdio("x")) == nil)
        #expect(Resolver.isValidName("my-server_1"))
        #expect(!Resolver.isValidName("bad name"))
    }
}

@Suite struct DriftEngineTests {
    let def: JSONValue = ["type": "stdio", "command": "x"]
    let other: JSONValue = ["type": "stdio", "command": "y"]
    func desired(_ d: JSONValue) -> DesiredServer { DesiredServer(catalogId: "c1", canonical: d) }
    func managed(_ name: String, _ d: JSONValue) -> ManagedState {
        var m = ManagedState(); m.entries[name] = .init(catalogId: "c1", writtenHash: Normalizer.hash(d), journalId: nil); return m
    }
    func state(_ rows: [DriftRow], _ n: String = "s") -> DriftState? { rows.first { $0.name == n }?.state }

    @Test func everyState() {
        #expect(state(DriftEngine.compute(actual: ["s": def], desired: ["s": desired(def)], managed: managed("s", def))) == .inSync)
        #expect(state(DriftEngine.compute(actual: ["s": def], desired: ["s": desired(other)], managed: managed("s", def))) == .outdated)
        #expect(state(DriftEngine.compute(actual: ["s": other], desired: ["s": desired(def)], managed: managed("s", def))) == .editedOutside)
        #expect(state(DriftEngine.compute(actual: [:], desired: ["s": desired(def)], managed: managed("s", def))) == .removedOutside)
        #expect(state(DriftEngine.compute(actual: [:], desired: ["s": desired(def)], managed: ManagedState())) == .missing)
        #expect(state(DriftEngine.compute(actual: ["s": def], desired: ["s": desired(def)], managed: ManagedState())) == .matchesUnmanaged)
        #expect(state(DriftEngine.compute(actual: ["s": other], desired: ["s": desired(def)], managed: ManagedState())) == .unmanaged)
        #expect(state(DriftEngine.compute(actual: ["s": def], desired: [:], managed: ManagedState())) == .unmanaged)
        #expect(state(DriftEngine.compute(actual: ["s": def], desired: [:], managed: managed("s", def))) == .toRemove)
        #expect(DriftEngine.compute(actual: [:], desired: [:], managed: managed("s", def)).isEmpty)
    }

    @Test func badges() {
        let rows = DriftEngine.compute(actual: ["s": other], desired: ["s": desired(def)], managed: ManagedState(),
                                       pluginServers: [PluginServer(plugin: "p", server: "srv", definition: def)],
                                       needsAuth: ["s"], unresolved: { _, _ in ["TOKEN"] })
        let s = rows.first { $0.name == "s" }!
        #expect(s.badges.contains(.needsAuth))
        #expect(s.badges.contains(.unresolvedSecret(["TOKEN"])))
        #expect(s.badges.contains(.duplicatesPlugin("p")))
        #expect(s.badges.contains { if case .differsFromCatalog = $0 { true } else { false } })
        #expect(rows.contains { $0.badges.contains(.pluginProvided("p")) })
    }

    @Test func driftFlag() {
        #expect(!DriftState.inSync.isDrift && !DriftState.unmanaged.isDrift)
        #expect(DriftState.missing.isDrift && DriftState.editedOutside.isDrift)
    }
}

@Suite struct PlanBuilderTests {
    @Test func makeAllMatchIncludesSafeOpsOnly() throws {
        let h = try TestHome()
        let p1 = try h.makeProfile("one", servers: ["a": ["type": "stdio", "command": "a"]])
        let p2 = try h.makeProfile("two", servers: ["a": ["type": "stdio", "command": "different"], "z": .stdio("z")])
        _ = try h.makeProfile(nil, servers: [:])
        let scan = h.scan()
        var cat = Catalog()
        let a = cat.addServer(name: "a", def: .stdio("a"))
        let b = cat.addServer(name: "b", def: .stdio("b"))
        let core = cat.addSet(name: "Core", serverIds: [a, b])
        cat.profiles[p1.slug] = .init(setIds: [core])
        cat.profiles[p2.slug] = .init(setIds: [core])
        let fake = FakeClaude(home: h.root)
        let canon = Canonicalizer(runner: fake, env: h.env)
        let report = PlanBuilder.driftReport(env: h.env, scan: scan, catalog: cat, canonicalizer: canon)
        let plan = PlanBuilder.makeAllMatch(scan: scan, report: report)
        let inc = plan.includedOps.map { "\($0.identitySlug):\($0.kind.rawValue):\($0.name)" }.sorted()
        #expect(inc == ["one:mcpAdd:b", "one:track:a", "two:mcpAdd:b"])
        // The differing unmanaged "a" in two is offered but off.
        #expect(plan.ops.contains { $0.identitySlug == "two" && $0.name == "a" && $0.kind == .mcpReplace && !$0.included })
        // The default profile isn't in the catalog: untouched.
        #expect(!plan.ops.contains { $0.identitySlug == "default" })
        // Unmanaged extra "z" is never removed.
        #expect(!plan.ops.contains { $0.name == "z" })
    }
}

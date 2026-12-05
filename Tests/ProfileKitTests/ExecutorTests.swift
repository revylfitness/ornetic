import Foundation
import Testing
@testable import ProfileKit

@Suite struct ExecutorTests {
    let def: JSONValue = .stdio("npx", args: ["srv"])

    @Test func addThenUndo() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one", servers: ["keep": .stdio("k")])
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "new", catalogId: "c1", newDef: def)])
        let report = ex.apply(&plan)
        #expect(report.ok)
        #expect(plan.status == .applied)
        #expect(h.servers(p)["new"]?["command"] == "npx")
        #expect(ManagedState.load(h.env, slug: p.slug).entries["new"]?.catalogId == "c1")
        #expect(report.backups[p.slug] != nil)

        var undo = try #require(ex.undoPlan(for: plan))
        #expect(undo.ops.map(\.kind) == [.mcpRemove])
        #expect(ex.apply(&undo).ok)
        #expect(h.servers(p)["new"] == nil)
        #expect(h.servers(p)["keep"] != nil)
        #expect(ManagedState.load(h.env, slug: p.slug).entries["new"] == nil)
        // The original entry is now marked undone, so a second undo has nothing to do.
        #expect(ex.undoPlan(for: plan) == nil)
    }

    /// The Claude backend reads and fingerprints `.claude.json` exactly as the executor always has.
    @Test func claudeBackendIsUnchanged() throws {
        let h = try TestHome()
        let a: JSONValue = .stdio("a", env: ["K": "v"])
        let p = try h.makeProfile("one", servers: ["a": a, "b": .stdio("b")])
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p])
        let b = ex.backend(for: p)
        #expect(b is ClaudeBackend)
        #expect(b.file == p.configFile(home: h.root))
        #expect(b.read() == ClaudeConfig.read(p.configFile(home: h.root)))
        #expect(b.entryHash("a") == Normalizer.hash(a))
        #expect(b.entryHash("missing") == JournalEntry.absent)
        #expect(b.same(.stdio("a", env: ["K": "v"]), a))
        let backup = try #require(try b.prepare(planId: "p1"))
        #expect(FileOps.exists(backup))
        let u = try b.undoReference(name: "a", old: a, planId: "p1", accountBackup: backup)
        #expect(u.backupPath == backup.path)
        #expect(u.masked == Masking.mask(a))
        var op = PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "a", newDef: .stdio("x"))
        #expect(try b.definition(for: op) == .stdio("x"))
        op.backupPath = backup.path
        #expect(try b.definition(for: op) == a)
    }

    @Test func removeUndoRestoresOldDefinition() throws {
        let h = try TestHome()
        let old: JSONValue = .stdio("old", env: ["A": "1"])
        let p = try h.makeProfile("one", servers: ["s": old])
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpRemove, identitySlug: p.slug, name: "s", oldDef: old)])
        #expect(ex.apply(&plan).ok)
        #expect(h.servers(p)["s"] == nil)
        var undo = try #require(ex.undoPlan(for: plan))
        #expect(ex.apply(&undo).ok)
        #expect(Normalizer.equal(h.servers(p)["s"]!, old))
    }

    @Test func undoCheckLooksOnlyAtTheServerThatChanged() throws {
        let h = try TestHome()
        let old: JSONValue = .stdio("old", env: ["A": "1"])
        let p = try h.makeProfile("one", servers: ["s": old, "keep": .stdio("k")])
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpRemove, identitySlug: p.slug, name: "s", oldDef: old)])
        #expect(ex.apply(&plan).ok)
        try plan.save(h.env)
        #expect(ex.undoBlocker(for: plan) == nil)
        // Another server changes, and one is added: neither is this change's business.
        try h.makeProfile("one", servers: ["keep": .stdio("k2"), "extra": .stdio("e")])
        #expect(ex.undoBlocker(for: plan) == nil)
        // The removed server coming back some other way is.
        try h.makeProfile("one", servers: ["keep": .stdio("k2"), "s": .stdio("someone-else")])
        #expect(ex.undoBlocker(for: plan) == "s on one changed since.")
        // Gone again: undo is fine and restores the exact old definition next to the unrelated edits.
        try h.makeProfile("one", servers: ["keep": .stdio("k2"), "extra": .stdio("e")])
        var undo = try #require(ex.undoPlan(for: plan))
        #expect(ex.apply(&undo).ok)
        #expect(Normalizer.equal(h.servers(p)["s"]!, old))
        #expect(h.servers(p)["keep"]?["command"] == "k2")
        #expect(h.servers(p)["extra"] != nil)
        #expect(ex.undoBlocker(for: plan) != nil)
        #expect(ex.undoPlan(for: plan) == nil)
    }

    @Test func undoCheckFallsBackToTheWholeFileForOlderHistory() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one", servers: ["keep": .stdio("k")])
        let journal = Journal(url: h.env.journalFile)
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p], journal: journal)
        let file = p.configFile(home: h.env.home)
        try journal.append(JournalEntry(id: "e1", ts: Date(), planId: "old", opId: "o", identitySlug: p.slug, kind: .mcpAdd, name: "s",
                                        argsMasked: "", inverse: PlanOp(kind: .mcpRemove, identitySlug: p.slug, name: "s"), status: .done,
                                        preSha256: nil, postSha256: Hashing.fileSHA256(file), error: nil))
        var plan = ChangePlan(title: "t", ops: [])
        plan.id = "old"
        #expect(ex.undoBlocker(for: plan) == nil)
        try h.makeProfile("one", servers: ["keep": .stdio("k"), "extra": .stdio("e")])
        #expect(ex.undoBlocker(for: plan) == "one changed since.")
    }

    @Test func replaceRestoresOldWhenNewIsRejected() throws {
        let h = try TestHome()
        let old: JSONValue = .stdio("old")
        let p = try h.makeProfile("one", servers: ["s": old])
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        // No command or url: the fake CLI rejects it, like the real one.
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpReplace, identitySlug: p.slug, name: "s", catalogId: "c", newDef: ["type": "stdio"], oldDef: old)])
        #expect(!ex.apply(&plan).ok)
        #expect(Normalizer.equal(h.servers(p)["s"]!, old))
    }

    /// A server another app changed stays known as changed after the app replaces it, removes it, and takes either back.
    @Test func undoRemembersWhatTheAppWroteBefore() throws {
        let h = try TestHome()
        let ours: JSONValue = .stdio("ours"), theirs: JSONValue = .stdio("theirs")
        let p = try h.makeProfile("one", servers: ["keep": .stdio("k")])
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p])
        func entry() -> ManagedState.Entry? { ManagedState.load(h.env, slug: p.slug).entries["s"] }
        var add = ChangePlan(title: "add", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "s", catalogId: "c", newDef: ours)])
        #expect(ex.apply(&add).ok)
        let written = try #require(entry()?.writtenHash)
        try h.makeProfile("one", servers: ["keep": .stdio("k"), "s": theirs])
        #expect(written != Normalizer.hash(theirs))

        var replace = ChangePlan(title: "replace", ops: [PlanOp(kind: .mcpReplace, identitySlug: p.slug, name: "s", catalogId: "c", newDef: ours, oldDef: theirs)])
        #expect(ex.apply(&replace).ok)
        #expect(entry()?.writtenHash == Normalizer.hash(try #require(h.servers(p)["s"])))
        var back = try #require(ex.undoPlan(for: replace))
        #expect(ex.apply(&back).ok)
        #expect(Normalizer.equal(try #require(h.servers(p)["s"]), theirs))
        #expect(entry()?.writtenHash == written && entry()?.catalogId == "c")

        var remove = ChangePlan(title: "remove", ops: [PlanOp(kind: .mcpRemove, identitySlug: p.slug, name: "s", oldDef: theirs)])
        #expect(ex.apply(&remove).ok)
        #expect(h.servers(p)["s"] == nil && entry() == nil)
        var again = try #require(ex.undoPlan(for: remove))
        #expect(ex.apply(&again).ok)
        #expect(Normalizer.equal(try #require(h.servers(p)["s"]), theirs))
        #expect(entry()?.writtenHash == written && entry()?.catalogId == "c")

        // A replacement Claude rejects leaves their version there, remembered the same way.
        var bad = ChangePlan(title: "bad", ops: [PlanOp(kind: .mcpReplace, identitySlug: p.slug, name: "s", catalogId: "c", newDef: ["type": "stdio"], oldDef: theirs)])
        #expect(!ex.apply(&bad).ok)
        #expect(Normalizer.equal(try #require(h.servers(p)["s"]), theirs))
        #expect(entry()?.writtenHash == written)
        #expect(h.servers(p)["keep"] != nil)
    }

    @Test func failureStopsOnlyThatProfile() throws {
        let h = try TestHome()
        let p1 = try h.makeProfile("one")
        let p2 = try h.makeProfile("two")
        let fake = FakeClaude(home: h.root)
        fake.failAdd = ["bad"]
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p1, p2])
        var plan = ChangePlan(title: "t", ops: [
            PlanOp(kind: .mcpAdd, identitySlug: p1.slug, name: "bad", catalogId: "c", newDef: def),
            PlanOp(kind: .mcpAdd, identitySlug: p1.slug, name: "after", catalogId: "c", newDef: def),
            PlanOp(kind: .mcpAdd, identitySlug: p2.slug, name: "fine", catalogId: "c", newDef: def),
        ])
        let r = ex.apply(&plan)
        #expect(r.results.map(\.status) == [.failed, .skipped, .done])
        #expect(plan.status == .partial)
        #expect(h.servers(p1).isEmpty)
        #expect(h.servers(p2)["fine"] != nil)
    }

    @Test func addOfIdenticalExistingJustTracks() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one", servers: ["s": ["type": "stdio", "command": "npx", "args": ["srv"]]])
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "s", catalogId: "c", newDef: def)])
        #expect(ex.apply(&plan).ok)
        #expect(!fake.allArgs.contains { $0.starts(with: ["mcp", "add-json"]) })
        #expect(ManagedState.load(h.env, slug: p.slug).entries["s"] != nil)
    }

    @Test func addOverDifferentExistingFails() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one", servers: ["s": .stdio("something-else")])
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "s", catalogId: "c", newDef: def)])
        #expect(!ex.apply(&plan).ok)
        #expect(h.servers(p)["s"]?["command"] == "something-else")
    }

    @Test func missingConfigNeverCallsCLI() throws {
        let h = try TestHome()
        let dir = h.root.appendingPathComponent(".claude_ghost")
        let ghost = Identity(slug: "ghost", dir: dir, isDefault: false, displayName: "ghost")
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [ghost])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: "ghost", name: "s", catalogId: "c", newDef: def)])
        #expect(!ex.apply(&plan).ok)
        #expect(fake.allArgs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func defaultProfileUsesUnsetTarget() throws {
        let h = try TestHome()
        let d = try h.makeProfile(nil)
        let fake = FakeClaude(home: h.root)
        let ex = PlanExecutor(env: h.env, runner: fake, identities: [d])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: "default", name: "s", catalogId: "c", newDef: def)])
        #expect(ex.apply(&plan).ok)
        #expect(fake.calls.first?.target == .defaultProfile)
        #expect(h.servers(d)["s"] != nil)
    }

    @Test func reconcileSettlesInterruptedIntents() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        var st = ManagedState()
        st.entries["ghost"] = .init(catalogId: "c", writtenHash: "x", journalId: "j")
        try st.save(h.env, slug: p.slug)
        let journal = Journal(url: h.env.journalFile)
        try journal.append(JournalEntry(id: "e1", ts: Date(), planId: "p", opId: "o", identitySlug: p.slug, kind: .mcpAdd, name: "ghost",
                                        argsMasked: "", inverse: nil, status: .intent, preSha256: nil, postSha256: nil, error: nil))
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p], journal: journal)
        #expect(ex.reconcile().count == 1)
        #expect(journal.unfinished().isEmpty)
        #expect(journal.entries().first?.status == .failed)
        #expect(ManagedState.load(h.env, slug: p.slug).entries["ghost"] == nil)
        #expect(ex.reconcile().isEmpty)
    }

    @Test func journalNeverHoldsSecretValues() throws {
        let h = try TestHome()
        let p = try h.makeProfile("one")
        let secret = "sk-live-abcdefghijklmnopqrstuvwxyz012345"
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "s", catalogId: "c", newDef: .stdio("x", env: ["TOKEN": secret]))])
        #expect(ex.apply(&plan).ok)
        var text = try String(contentsOf: h.env.journalFile, encoding: .utf8)
        #expect(!text.contains("abcdefghijklmnop"))
        // Remove it, then undo: the journal still has no value, but undo restores the exact token from the backup.
        var rm = ChangePlan(title: "rm", ops: [PlanOp(kind: .mcpRemove, identitySlug: p.slug, name: "s")])
        #expect(ex.apply(&rm).ok)
        text = try String(contentsOf: h.env.journalFile, encoding: .utf8)
        #expect(!text.contains("abcdefghijklmnop"))
        var undo = try #require(ex.undoPlan(for: rm))
        #expect(ex.apply(&undo).ok)
        #expect(h.servers(p)["s"]?["env"]?["TOKEN"]?.stringValue == secret)
    }

    @Test func linkOpAndUndo() throws {
        let h = try TestHome()
        let source = h.root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("shared".utf8).write(to: source.appendingPathComponent("CLAUDE.md"))
        let p = try h.makeProfile("one")
        try Data("mine".utf8).write(to: p.dir.appendingPathComponent("CLAUDE.md"))
        let ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [p])
        var plan = ChangePlan(title: "t", ops: [PlanOp(kind: .link, identitySlug: p.slug, name: "CLAUDE.md", sourcePath: source.path)])
        #expect(ex.apply(&plan).ok)
        #expect(FileOps.isSymlink(p.dir.appendingPathComponent("CLAUDE.md")))
        var undo = try #require(ex.undoPlan(for: plan))
        #expect(ex.apply(&undo).ok)
        #expect(!FileOps.isSymlink(p.dir.appendingPathComponent("CLAUDE.md")))
        #expect(try String(contentsOf: p.dir.appendingPathComponent("CLAUDE.md"), encoding: .utf8) == "mine")
    }
}

@Suite struct CanonicalizerTests {
    @Test func secretsNeverReachTheCLI() throws {
        let h = try TestHome()
        let fake = FakeClaude(home: h.root)
        let canon = Canonicalizer(runner: fake, env: h.env)
        let secret = "FictionalOpaqueValueForTests0123456789"
        let out = try canon.canonicalize(.stdio("npx", args: ["--token", secret], env: ["T": secret])).get()
        #expect(out["type"] == "stdio")
        #expect(out["env"]?["T"]?.stringValue == secret)
        #expect(!fake.allArgs.joined().joined().contains(secret))
        let cache = try String(contentsOf: h.env.canonCacheFile, encoding: .utf8)
        #expect(!cache.contains(secret))
    }

    @Test func cachedSecondTimeAndErrorsSurface() throws {
        let h = try TestHome()
        let fake = FakeClaude(home: h.root)
        let canon = Canonicalizer(runner: fake, env: h.env)
        _ = canon.canonicalize(.stdio("a", env: ["X": "1"]))
        let n = fake.allArgs.count
        _ = canon.canonicalize(.stdio("a", env: ["X": "2"]))  // same shape, different value
        #expect(fake.allArgs.count == n)
        if case .failure = canon.canonicalize(["type": "stdio"]) {} else { Issue.record("expected failure") }
    }
}

@Suite struct CLIGuardTests {
    @Test func refusesMissingFolderOrConfig() throws {
        let h = try TestHome()
        let cli = ClaudeCLI(env: h.env)
        #expect(throws: PDError.self) { try cli.checkPreconditions(.defaultProfile, allowCreate: false) }
        let dir = h.root.appendingPathComponent(".claude_x")
        #expect(throws: PDError.self) { try cli.checkPreconditions(.dir(dir), allowCreate: false) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(throws: PDError.self) { try cli.checkPreconditions(.dir(dir), allowCreate: false) }
        try Data("{}".utf8).write(to: dir.appendingPathComponent(".claude.json"))
        try cli.checkPreconditions(.dir(dir), allowCreate: false)
    }

    @Test func childEnvironmentIsExplicit() throws {
        let h = try TestHome()
        let cli = ClaudeCLI(env: h.env)
        #expect(cli.childEnvironment(for: .defaultProfile)["CLAUDE_CONFIG_DIR"] == nil)
        #expect(cli.childEnvironment(for: .dir(URL(fileURLWithPath: "/x")))["CLAUDE_CONFIG_DIR"] == "/x")
        #expect(cli.childEnvironment(for: .defaultProfile)["HOME"] == h.root.path)
    }
}

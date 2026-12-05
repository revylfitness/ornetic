import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// Codex's shared skills (one link each, next to its own) and its instructions (AGENTS.md linked to the shared
/// CLAUDE.md): what's linked, what's never touched, Undo, and working out an interrupted change.
@Suite struct CodexLinkTests {
    struct Home {
        let h: TestHome
        let codex: Identity
        var env: PDEnvironment { h.env }
        var shared: URL { h.env.defaultFolder.appendingPathComponent("skills") }
        var skills: URL { codex.dir.appendingPathComponent("skills") }

        init() throws {
            h = try TestHome()
            codex = Identity(slug: "codex", dir: h.root.appendingPathComponent(".codex"), isDefault: true, displayName: "Codex", tool: .codex)
            try FileOps.ensureDirectory(codex.dir)
        }

        /// A skill folder with a SKILL.md (front matter `name:` when given).
        @discardableResult
        func skill(_ folder: URL, name: String? = nil) throws -> URL {
            try FileOps.ensureDirectory(folder)
            let text = name.map { "---\nname: \($0)\ndescription: d\n---\nBody.\n" } ?? "# \(folder.lastPathComponent)\nBody.\n"
            try Data(text.utf8).write(to: folder.appendingPathComponent("SKILL.md"))
            return folder
        }
        func sharedSkill(_ n: String, name: String? = nil) throws { try skill(shared.appendingPathComponent(n), name: name) }
        func emptyFolder(_ n: String, mode: Int) throws {
            let p = skills.appendingPathComponent(n)
            try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
            chmod(p.path, mode_t(mode))
        }
        func link(_ n: String) -> String? { FileOps.readLink(skills.appendingPathComponent(n)) }
        func mode(_ n: String) -> Int? { CodexSkills.emptyFolderMode(skills.appendingPathComponent(n)) }

        var executor: PlanExecutor { PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [codex]) }
        var journal: Journal { Journal(url: h.env.journalFile) }
        var record: CodexSkills.Record { CodexSkills.record(h.env, slug: codex.slug) }

        func listOp(_ kind: OpKind, _ items: [LinkListItem], on: Bool) -> ChangePlan {
            var op = PlanOp(kind: kind, identitySlug: codex.slug, name: "skills", argument: on ? "on" : "off")
            op.linkItems = items
            return ChangePlan(title: "t", ops: [op])
        }
        /// Turns shared skills on the way the switch does: every free one, and the empty folders in the way.
        func turnOn() -> (ChangePlan, ApplyReport) {
            let s = CodexSkills.survey(h.env, codexHome: codex.dir)
            var plan = listOp(.linkList, CodexSkills.linkItems(s.free) + CodexSkills.linkItems(s.emptyInTheWay), on: true)
            let r = executor.apply(&plan)
            return (plan, r)
        }
        func undo(_ plan: ChangePlan) throws -> ApplyReport {
            var u = try #require(executor.undoPlan(for: plan))
            return executor.apply(&u)
        }
    }

    // MARK: What's linked

    @Test func onlyWhatCodexDoesntHaveIsLinked() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        try t.sharedSkill("alpha")
        try t.sharedSkill("beta", name: "beta-skill")
        try t.sharedSkill("gamma")
        try t.sharedSkill("delta")
        try t.sharedSkill(".hidden")
        try FileOps.ensureDirectory(t.shared.appendingPathComponent("nested/inner"))
        try Data("x".utf8).write(to: t.shared.appendingPathComponent("nested/inner/SKILL.md"))
        try FileManager.default.createSymbolicLink(atPath: t.shared.appendingPathComponent("ghost").path, withDestinationPath: "/nonexistent-pd-test")
        try Data("x".utf8).write(to: t.shared.appendingPathComponent("notes.md"))
        // Codex has alpha itself, beta-skill in .system, and gamma in ~/.agents/skills.
        try t.skill(t.skills.appendingPathComponent("alpha"))
        try t.skill(t.skills.appendingPathComponent(".system/other-folder"), name: "beta-skill")
        try t.skill(t.h.root.appendingPathComponent(".agents/skills/gamma"))

        #expect(CodexSkills.shared(t.env).map(\.folder) == ["alpha", "beta", "delta", "gamma"], "hidden, nested-only, dangling and plain files are skipped")
        let s = CodexSkills.survey(t.env, codexHome: t.codex.dir)
        #expect(s.free.map(\.folder) == ["delta"])
        #expect(s.alreadyHas.map(\.folder) == ["alpha", "beta", "gamma"])
        let systemBefore = UITest.tree(t.skills.appendingPathComponent(".system"))
        let agentsBefore = UITest.tree(t.h.root.appendingPathComponent(".agents"))

        let (plan, r) = t.turnOn()
        #expect(r.ok && plan.status == .applied)
        #expect(t.link("delta") == t.shared.appendingPathComponent("delta").path)
        #expect(!FileOps.isSymlink(t.skills.appendingPathComponent("alpha")), "Codex's own alpha is left as it was")
        #expect(UITest.tree(t.skills.appendingPathComponent(".system")) == systemBefore)
        #expect(UITest.tree(t.h.root.appendingPathComponent(".agents")) == agentsBefore)
        #expect(t.record.on && t.record.links.map(\.name) == ["delta"])
        #expect(r.results.first?.message?.contains("Added 1 shared skill.") == true)
    }

    @Test func aDuplicateNameKeepsTheFirstAndLeavesTheEmptyFolderOfOneCodexHas() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        try t.sharedSkill("a-one", name: "dup")
        try t.sharedSkill("b-two", name: "dup")
        try t.sharedSkill("release-notes")
        #expect(CodexSkills.shared(t.env).map(\.folder) == ["a-one", "release-notes"])
        // Codex already has a "release-notes" skill elsewhere, so the empty folder of that name isn't replaced.
        try t.skill(t.skills.appendingPathComponent(".system/notes"), name: "release-notes")
        try t.emptyFolder("release-notes", mode: 0o755)
        let s = CodexSkills.survey(t.env, codexHome: t.codex.dir)
        #expect(s.emptyInTheWay.isEmpty && s.alreadyHas.map(\.folder) == ["release-notes"])
        _ = t.turnOn()
        #expect(t.mode("release-notes") == 0o755 && !FileOps.isSymlink(t.skills.appendingPathComponent("release-notes")))
        #expect(t.link("a-one") != nil && t.link("b-two") == nil)
    }

    @Test func anEmptyFolderIsReplacedAndUndoPutsItBackWithItsMode() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        try t.sharedSkill("alpha")
        try t.sharedSkill("beta")
        try t.emptyFolder("beta", mode: 0o750)
        let s = CodexSkills.survey(t.env, codexHome: t.codex.dir)
        #expect(s.free.map(\.folder) == ["alpha"] && s.emptyInTheWay.map(\.mode) == [0o750])

        let (plan, r) = t.turnOn()
        #expect(r.ok)
        #expect(t.link("alpha") != nil && t.link("beta") == t.shared.appendingPathComponent("beta").path)
        let done = try #require(t.journal.entries(forPlan: plan.id).first)
        #expect(done.status == .done)
        #expect(done.inverse?.kind == .unlinkList && done.inverse?.argument == "off")
        #expect(done.inverse?.linkItems?.first { $0.name == "beta" }?.replacedEmptyFolderMode == 0o750)
        #expect(!FileOps.entryExists(CodexSkills.stepsFile(t.env, slug: "codex")), "the steps are dropped once it's done")

        #expect(try t.undo(plan).ok)
        #expect(t.mode("beta") == 0o750, "beta is an empty folder with its mode again")
        #expect(!FileOps.entryExists(t.skills.appendingPathComponent("alpha")))
        #expect(!t.record.on && t.record.links.isEmpty)
    }

    @Test func foldersWithAnythingInThemAreNeverTouched() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        try t.sharedSkill("beta")
        try t.emptyFolder("beta", mode: 0o700)
        try Data().write(to: t.skills.appendingPathComponent("beta/.DS_Store"))
        #expect(CodexSkills.survey(t.env, codexHome: t.codex.dir).blocked.map(\.folder) == ["beta"])
        // Even a change that was told the folder was empty leaves it alone once it isn't.
        var plan = t.listOp(.linkList, [LinkListItem(name: "beta", source: t.shared.appendingPathComponent("beta").path, replacedEmptyFolderMode: 0o700)], on: true)
        let r = t.executor.apply(&plan)
        #expect(FileOps.entryExists(t.skills.appendingPathComponent("beta/.DS_Store")) && !FileOps.isSymlink(t.skills.appendingPathComponent("beta")))
        #expect(r.results.first?.message == "1 wasn't added because Codex's skills folder already has something with the same name.")
        // A link the item's name doesn't match, or a name that climbs out of the folder, is refused.
        var bad = t.listOp(.linkList, [LinkListItem(name: "../escape", source: t.shared.appendingPathComponent("beta").path),
                                       LinkListItem(name: "other", source: t.shared.appendingPathComponent("beta").path)], on: true)
        _ = t.executor.apply(&bad)
        #expect(!FileOps.entryExists(t.codex.dir.appendingPathComponent("escape")) && t.link("other") == nil)
    }

    @Test func aSkillsFolderThatsALinkIsLeftAlone() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        try t.sharedSkill("alpha")
        let elsewhere = t.h.root.appendingPathComponent("elsewhere")
        try FileOps.ensureDirectory(elsewhere)
        try FileManager.default.createSymbolicLink(at: t.skills, withDestinationURL: elsewhere)
        let s = CodexSkills.survey(t.env, codexHome: t.codex.dir)
        #expect(s.folderProblem?.contains("link to another folder") == true && s.free.isEmpty)
        var plan = t.listOp(.linkList, [LinkListItem(name: "alpha", source: t.shared.appendingPathComponent("alpha").path)], on: true)
        _ = t.executor.apply(&plan)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    // MARK: Off

    @Test func offRemovesOnlyTheLinksTheAppMadeThatStillPointThere() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        for n in ["alpha", "beta", "zeta"] { try t.sharedSkill(n) }
        try FileOps.ensureDirectory(t.skills)
        // The user linked zeta themselves; the app didn't make it.
        try FileManager.default.createSymbolicLink(atPath: t.skills.appendingPathComponent("zeta").path, withDestinationPath: t.shared.appendingPathComponent("zeta").path)
        _ = t.turnOn()
        #expect(t.record.links.map(\.name) == ["alpha", "beta"])
        // beta now points somewhere else.
        try FileManager.default.removeItem(at: t.skills.appendingPathComponent("beta"))
        try FileManager.default.createSymbolicLink(atPath: t.skills.appendingPathComponent("beta").path, withDestinationPath: "/tmp")

        var off = t.listOp(.unlinkList, t.record.links, on: false)
        let r = t.executor.apply(&off)
        #expect(!FileOps.entryExists(t.skills.appendingPathComponent("alpha")))
        #expect(t.link("beta") == "/tmp" && t.link("zeta") == t.shared.appendingPathComponent("zeta").path)
        #expect(r.results.first?.message == "Removed 1 shared skill. 1 was left alone because it was changed outside the app.")
        #expect(!t.record.on && t.record.links.isEmpty)
        // Undo of Off makes only the link it removed.
        #expect(try t.undo(off).ok)
        #expect(t.link("alpha") != nil && t.link("beta") == "/tmp")
        #expect(t.record.on && t.record.links.map(\.name) == ["alpha"])
    }

    @Test func anOffThatStopsKeepsTheLinksItDidntReachForNextTime() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        for n in ["alpha", "beta"] { try t.sharedSkill(n) }
        _ = t.turnOn()
        // The step file can't be written (something else is where it goes), so Off stops before its first step.
        let steps = CodexSkills.stepsFile(t.env, slug: "codex")
        try FileOps.ensureDirectory(steps)
        var off = t.listOp(.unlinkList, t.record.links, on: false)
        let r = t.executor.apply(&off)
        #expect(r.results.first?.message?.contains("Stopped part way") == true)
        #expect(t.link("alpha") != nil && t.link("beta") != nil)
        #expect(t.record.links.map(\.name) == ["alpha", "beta"], "links Off didn't reach stay in the record")
        try FileManager.default.removeItem(at: steps)
        var again = t.listOp(.unlinkList, t.record.links, on: false)
        #expect(t.executor.apply(&again).ok)
        #expect(t.link("alpha") == nil && t.link("beta") == nil && t.record.links.isEmpty)
    }

    // MARK: Interrupted

    /// Writes the intent line the executor writes before a list change, and returns its plan.
    func interrupted(_ t: Home, _ kind: OpKind, _ items: [LinkListItem], on: Bool, entry: String) throws -> ChangePlan {
        let plan = t.listOp(kind, items, on: on)
        var planned = PlanOp(kind: kind == .linkList ? .unlinkList : .linkList, identitySlug: "codex", name: "skills", argument: on ? "off" : "on")
        planned.linkItems = items
        try t.journal.append(JournalEntry(id: entry, ts: Date(), planId: plan.id, opId: plan.ops[0].id, identitySlug: "codex", kind: kind,
                                          name: "skills", argsMasked: on ? "on" : "off", inverse: planned, status: .intent,
                                          preSha256: nil, postSha256: nil, error: nil))
        return plan
    }

    @Test func anInterruptedOnIsWorkedOutFromItsSteps() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        for n in ["alpha", "beta"] { try t.sharedSkill(n) }
        try t.emptyFolder("beta", mode: 0o711)
        let alpha = t.shared.appendingPathComponent("alpha").path, beta = t.shared.appendingPathComponent("beta").path
        let items = [LinkListItem(name: "alpha", source: alpha), LinkListItem(name: "beta", source: beta, replacedEmptyFolderMode: 0o711)]
        let plan = try interrupted(t, .linkList, items, on: true, entry: "e1")
        // alpha was linked; beta's empty folder was taken away, then the app stopped before linking it.
        let log = CodexSkills.StepLog(url: CodexSkills.stepsFile(t.env, slug: "codex"), entry: "e1")
        try log.write(.link, "alpha", source: alpha)
        try FileManager.default.createSymbolicLink(atPath: t.skills.appendingPathComponent("alpha").path, withDestinationPath: alpha)
        try log.write(.rmdir, "beta", mode: 0o711)
        #expect(rmdir(t.skills.appendingPathComponent("beta").path) == 0)

        let notes = t.executor.reconcile()
        #expect(notes.count == 1 && notes[0].contains("was interrupted. What it changed was worked out again and can be undone."))
        #expect(t.journal.unfinished().isEmpty)
        #expect(t.mode("beta") == 0o711, "beta's empty folder is back")
        #expect(t.record.on && t.record.links.map(\.name) == ["alpha"])
        #expect(!FileOps.entryExists(CodexSkills.stepsFile(t.env, slug: "codex")))
        #expect(try t.undo(plan).ok)
        #expect(t.link("alpha") == nil && t.mode("beta") == 0o711 && !t.record.on)
    }

    @Test func anInterruptedOffKeepsWhatItDidntReach() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        for n in ["alpha", "beta"] { try t.sharedSkill(n) }
        try t.emptyFolder("alpha", mode: 0o700)
        _ = t.turnOn()
        let items = t.record.links
        let alpha = try #require(items.first { $0.name == "alpha" })
        #expect(alpha.replacedEmptyFolderMode == 0o700)
        let plan = try interrupted(t, .unlinkList, items, on: false, entry: "e2")
        // alpha's link was removed, then the app stopped before putting its empty folder back or reaching beta.
        let log = CodexSkills.StepLog(url: CodexSkills.stepsFile(t.env, slug: "codex"), entry: "e2")
        try log.write(.unlink, "alpha", source: alpha.source)
        #expect(unlink(t.skills.appendingPathComponent("alpha").path) == 0)

        #expect(t.executor.reconcile().count == 1)
        #expect(t.mode("alpha") == 0o700, "alpha's empty folder is put back, as a finished Off does")
        #expect(t.record.links.map(\.name) == ["beta"] && !t.record.on, "beta is still the app's link")
        #expect(t.link("beta") != nil)
        let done = try #require(t.journal.entries(forPlan: plan.id).first)
        #expect(done.inverse?.linkItems == [LinkListItem(name: "alpha", source: alpha.source, replacedEmptyFolderMode: 0o700)])
        // Undo links alpha again in place of its empty folder.
        #expect(try t.undo(plan).ok)
        #expect(t.link("alpha") == alpha.source && t.record.on)
        #expect(t.record.links.first { $0.name == "alpha" }?.replacedEmptyFolderMode == 0o700)
    }

    // MARK: Instructions

    @Test func codexInstructionsLinkReplaceAndUndo() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        let source = t.env.defaultFolder
        try FileOps.ensureDirectory(source)
        try Data("# Shared\n".utf8).write(to: source.appendingPathComponent("CLAUDE.md"))
        let agents = t.codex.dir.appendingPathComponent("AGENTS.md")
        let own = Data("# Codex's own\n".utf8)
        try own.write(to: agents)
        func status() -> LinkStatus { LinkInspector.status(name: "AGENTS.md", folder: t.codex.dir, source: source, sourceName: "CLAUDE.md") }
        #expect(status() == .ownDifferent)

        var op = PlanOp(kind: .link, identitySlug: "codex", name: "AGENTS.md", sourcePath: source.path)
        op.linkSourceName = "CLAUDE.md"
        var plan = ChangePlan(title: "t", ops: [op])
        #expect(t.executor.apply(&plan).ok)
        #expect(FileOps.readLink(agents) == source.appendingPathComponent("CLAUDE.md").path && status() == .shared)
        #expect(try t.undo(plan).ok)
        #expect(!FileOps.isSymlink(agents))
        #expect(try Data(contentsOf: agents) == own)

        // Off keeps a separate copy; Undo links it again to CLAUDE.md, not to a file named AGENTS.md.
        var on = ChangePlan(title: "t", ops: [op])
        try FileManager.default.removeItem(at: agents)
        #expect(t.executor.apply(&on).ok)
        var off = ChangePlan(title: "t", ops: [PlanOp(kind: .unlink, identitySlug: "codex", name: "AGENTS.md")])
        #expect(t.executor.apply(&off).ok)
        #expect(!FileOps.isSymlink(agents) && status() == .ownIdentical)
        #expect(try String(contentsOf: agents, encoding: .utf8) == "# Shared\n")
        #expect(try t.undo(off).ok)
        #expect(FileOps.readLink(agents) == source.appendingPathComponent("CLAUDE.md").path)
    }

    // MARK: Refusals and the watcher

    @Test func codexTakesOnlyItsOwnLinkChanges() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        let claude = t.h.defaultIdentity
        func allowed(_ op: PlanOp, _ i: Identity) -> Bool { (try? PlanExecutor.checkAllowed(op, i)) != nil }
        var agents = PlanOp(kind: .link, identitySlug: "codex", name: "AGENTS.md", sourcePath: "/x")
        agents.linkSourceName = "CLAUDE.md"
        #expect(allowed(agents, t.codex))
        #expect(allowed(PlanOp(kind: .unlink, identitySlug: "codex", name: "AGENTS.md"), t.codex))
        #expect(allowed(PlanOp(kind: .linkList, identitySlug: "codex", name: "skills"), t.codex))
        #expect(!allowed(PlanOp(kind: .link, identitySlug: "codex", name: "AGENTS.md", sourcePath: "/x"), t.codex), "AGENTS.md only links to CLAUDE.md")
        #expect(!allowed(PlanOp(kind: .link, identitySlug: "codex", name: "skills", sourcePath: "/x"), t.codex), "never the whole skills folder")
        #expect(!allowed(PlanOp(kind: .unlink, identitySlug: "codex", name: "config.toml"), t.codex))
        #expect(!allowed(PlanOp(kind: .pluginInstall, identitySlug: "codex", name: "p"), t.codex))
        #expect(!allowed(PlanOp(kind: .linkList, identitySlug: "default", name: "skills"), claude))
        var wrong = PlanOp(kind: .link, identitySlug: "default", name: "settings.json", sourcePath: "/x")
        wrong.linkSourceName = "CLAUDE.md"
        #expect(!LinkExecutor.canLink("settings.json", sourceName: "CLAUDE.md") && allowed(PlanOp(kind: .link, identitySlug: "default", name: "skills", sourcePath: "/x"), claude))
    }

    @Test func theWatcherNeverWalksCodexsSkillsFolder() throws {
        let t = try Home()
        defer { try? FileManager.default.removeItem(at: t.h.root) }
        try t.sharedSkill("alpha")
        try t.skill(t.skills.appendingPathComponent("mine"))
        _ = t.turnOn()
        let urls = ChangeWatcher.watchedFiles(env: t.env, identities: [t.codex]).map(\.path)
        for f in ["AGENTS.md", "AGENTS.override.md", "skills/alpha"] { #expect(urls.contains(t.codex.dir.appendingPathComponent(f).path), "\(f) isn't watched") }
        #expect(urls.contains(CodexSkills.recordFile(t.env, slug: "codex").path))
        #expect(!urls.contains { $0.hasPrefix(t.skills.appendingPathComponent("mine").path) }, "Codex's own skills are walked")
    }
}

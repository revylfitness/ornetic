import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The switches on the server, folder and file pages: what they change on disk, and that Undo puts it back.
@Suite @MainActor struct SwitchTests {
    func model(_ scenario: DemoScenario = .allSame) throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-switch-test-" + UUID().uuidString)
        let model = AppModel(deps: try Deps.demo(scenario, root: root), actions: RecordedActions(chosenFolder: nil))
        model.loadNow()
        return model
    }
    func config(_ m: AppModel, _ slug: String) throws -> URL { try #require(m.identity(slug)).configFile(home: m.env.home) }
    func bytes(_ m: AppModel, _ slug: String) throws -> Data { try Data(contentsOf: config(m, slug)) }
    func servers(_ m: AppModel, _ slug: String) -> [String: JSONValue] { m.input?.scan.status(slug)?.config.mcpServers ?? [:] }
    func id(_ m: AppModel, _ name: String) throws -> String { try #require(m.input?.catalog?.serverID(named: name)) }
    func state(_ m: AppModel, _ name: String, _ slug: String) throws -> AccountSwitch.Control {
        Presenter.serverSwitch(name: name, id: m.input?.catalog?.serverID(named: name), slug: slug, try #require(m.input)).control
    }
    func note(_ m: AppModel, _ name: String) throws -> String? {
        Presenter.rowNote(name: name, id: try id(m, name), try #require(m.input))?.text
    }
    func write(_ m: AppModel, _ slug: String, _ name: String, _ def: JSONValue?) throws {
        let file = try config(m, slug)
        var obj = try #require(try JSONValue.parse(Data(contentsOf: file)).objectValue)
        var s = obj["mcpServers"]?.objectValue ?? [:]
        s[name] = def
        obj["mcpServers"] = .object(s)
        try FileOps.atomicWrite(JSONValue.object(obj).canonicalData, to: file)
    }
    let other = JSONValue.object(["type": .string("http"), "url": .string("https://changed.example/mcp")])

    @Test func offReallyRemovesAndUndoPutsItBack() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let linear = try id(m, "linear")
        let before = servers(m, "work")
        let others = try ["default", "personal", "api"].map { try bytes(m, $0) }

        #expect(await m.changeServer("linear", id: linear, slug: "work", on: false))
        #expect(servers(m, "work")["linear"] == nil)
        #expect(Set(servers(m, "work").keys) == Set(before.keys).subtracting(["linear"]))
        #expect(try state(m, "linear", "work") == .toggle(false, nil, false))
        #expect(try note(m, "linear") == "Not on work")
        #expect(Presenter.serversCard(try #require(m.input)) == nil, "a server turned off for one account isn't something to review")
        #expect(try ["default", "personal", "api"].map { try bytes(m, $0) } == others)
        let plan = try #require(m.lastUndoable)
        #expect(plan.title == "Remove linear from work")

        #expect(await m.undo(plan.id) != nil)
        #expect(servers(m, "work") == before)
        #expect(try state(m, "linear", "work") == .toggle(true, nil, false))
        #expect(try note(m, "linear") == nil)
    }

    @Test func onAddsBackAndNotesFollow() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let linear = try id(m, "linear")
        let before = servers(m, "work")
        for slug in ["work", "api", "personal"] { #expect(await m.changeServer("linear", id: linear, slug: slug, on: false)) }
        #expect(try note(m, "linear") == "Only on Default")
        #expect(await m.changeServer("linear", id: linear, slug: "default", on: false))
        #expect(try note(m, "linear") == "Not on any account")
        #expect(Presenter.canTurnOnForAll(name: "linear", id: linear, try #require(m.input)).count == 4)

        #expect(await m.changeServer("linear", id: linear, slug: "work", on: true))
        #expect(servers(m, "work") == before)
        #expect(try note(m, "linear") == "Only on work")
        #expect(m.lastUndoable?.title == "Add linear to work")

        #expect(await m.turnOnForAll("linear", id: linear))
        #expect(try note(m, "linear") == nil)
        #expect(m.lastUndoable?.title == "Add linear to 3 accounts")
        for slug in ["default", "personal", "api"] { #expect(servers(m, slug)["linear"] != nil) }
    }

    @Test func twoFlipsThenTwoUndos() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let linear = try id(m, "linear"), github = try id(m, "github")
        let start = servers(m, "work")
        #expect(await m.changeServer("linear", id: linear, slug: "work", on: false))
        let first = try #require(m.lastUndoable)
        #expect(await m.changeServer("github", id: github, slug: "work", on: false))
        let second = try #require(m.lastUndoable)
        #expect(Set(servers(m, "work").keys) == Set(start.keys).subtracting(["linear", "github"]))
        // Newest first, the way Edit ▸ Undo goes. (The older one waits its turn: the list changed after it.)
        #expect(m.undoBlocker(first) == "The server list changed since.")
        #expect(await m.undo(second.id) != nil)
        #expect(servers(m, "work")["github"] == start["github"])
        #expect(await m.undo(first.id) != nil)
        #expect(servers(m, "work") == start)
    }

    @Test func replacingADifferentVersionBacksItUp() async throws {
        let m = try model(.editedOutside)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let c7 = try id(m, "context7")
        let theirs = try #require(servers(m, "personal")["context7"])
        #expect(try state(m, "context7", "personal") == .replace("Changed in another app"))
        #expect(await m.changeServer("context7", id: c7, slug: "personal", on: true, reviewed: m.input))
        #expect(servers(m, "personal")["context7"] == servers(m, "work")["context7"])
        #expect(try state(m, "context7", "personal") == .toggle(true, nil, false))
        let plan = try #require(m.lastUndoable)
        #expect(plan.title == "Replace context7 on personal")
        #expect(await m.undo(plan.id) != nil)
        #expect(servers(m, "personal")["context7"] == theirs)
        // Back exactly where it started, still asking before it replaces anything.
        #expect(try state(m, "context7", "personal") == .replace("Changed in another app"))
        #expect(try note(m, "context7") == "Changed on personal")
    }

    @Test func aSeparateVersionIsKeptUntilAsked() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let linear = try id(m, "linear")
        let shared = try #require(servers(m, "work")["linear"])
        #expect(await m.changeServer("linear", id: linear, slug: "work", on: false))
        // Added again in Claude, the same as the shared one: a switch that's off, and turning it on changes nothing in the file.
        try write(m, "work", "linear", shared)
        m.loadNow()
        #expect(try state(m, "linear", "work") == .toggle(false, "Added separately", false))
        let same = servers(m, "work")
        #expect(await m.changeServer("linear", id: linear, slug: "work", on: true))
        #expect(servers(m, "work") == same)
        #expect(try state(m, "linear", "work") == .toggle(true, nil, false))

        // Added in Claude with another address: no switch, and nothing sweeps it up.
        #expect(await m.changeServer("linear", id: linear, slug: "work", on: false))
        try write(m, "work", "linear", other)
        m.loadNow()
        #expect(try state(m, "linear", "work") == .replace("Uses a different version"))
        #expect(try note(m, "linear") == "Different on work")
        #expect(Presenter.canTurnOnForAll(name: "linear", id: linear, try #require(m.input)).isEmpty)
        #expect(await m.turnOnForAll("linear", id: linear) == false)
        #expect(servers(m, "work")["linear"] == other)
        // "Use Shared…" replaces it; Undo brings their version back.
        #expect(await m.changeServer("linear", id: linear, slug: "work", on: true, reviewed: m.input))
        #expect(Normalizer.equal(try #require(servers(m, "work")["linear"]), shared))
        let plan = try #require(m.lastUndoable)
        #expect(plan.title == "Replace linear on work")
        #expect(await m.undo(plan.id) != nil)
        #expect(servers(m, "work")["linear"] == other)
        #expect(try state(m, "linear", "work") == .replace("Uses a different version"))
    }

    @Test func addingAFoundServerToEveryAccountAndUndo() async throws {
        let m = try model(.onlyOnOne)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let slugs = try #require(m.input).visible.map(\.slug)
        let before = slugs.map { servers(m, $0) }
        let foo = try #require(servers(m, "work")["foo"])
        #expect(await m.addToEveryAccount("nope") == false)
        #expect(await m.addToEveryAccount("foo"))
        for slug in slugs { #expect(servers(m, slug)["foo"].map { Normalizer.equal($0, foo) } == true, "\(slug)") }
        for (slug, was) in zip(slugs, before) { #expect(Set(servers(m, slug).keys) == Set(was.keys).union(["foo"])) }
        var list = Presenter.serversList(try #require(m.input))
        #expect(list.found.isEmpty && list.shared.contains { $0.name == "foo" && $0.note == nil })
        #expect(try state(m, "foo", "personal") == .toggle(true, nil, false))
        let plan = try #require(m.lastUndoable)
        #expect(plan.title == "Add foo to every account")
        // Already in the list: there's nothing found to add any more.
        #expect(await m.addToEveryAccount("foo") == false)

        #expect(await m.undo(plan.id) != nil)
        #expect(slugs.map { servers(m, $0) } == before)
        list = Presenter.serversList(try #require(m.input))
        #expect(list.found.map(\.name) == ["foo"] && !list.shared.contains { $0.name == "foo" })
        #expect(Presenter.serverId(named: "foo", try #require(m.input)) == nil)
    }

    @Test func addingOneFoundServerOnFirstRunLeavesTheRestAlone() async throws {
        let m = try model(.firstRun)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        #expect(m.input?.catalog == nil)
        let slugs = try #require(m.input).visible.map(\.slug)
        // personal has its own github: it keeps it until asked.
        try write(m, "personal", "github", other)
        m.loadNow()
        let before = slugs.map { servers(m, $0) }

        #expect(await m.addToEveryAccount("sentry"))
        for (slug, was) in zip(slugs, before) {
            var now = servers(m, slug)
            #expect(now["sentry"] != nil, "\(slug)")
            now["sentry"] = was["sentry"]
            #expect(now == was, "\(slug): only sentry changed")
        }
        var list = Presenter.serversList(try #require(m.input))
        #expect(list.shared.map(\.name) == ["sentry"])
        #expect(list.found.map(\.name) == ["context7", "filesystem", "github", "linear"])
        #expect(!Presenter.pageNeedsAttention(try #require(m.input), .servers))
        let first = try #require(m.lastUndoable)

        #expect(await m.addToEveryAccount("github"))
        #expect(servers(m, "personal")["github"] == other, "a different version is never replaced without asking")
        #expect(try state(m, "github", "personal") == .replace("Uses a different version"))
        #expect(try state(m, "github", "work") == .toggle(true, nil, false))
        // It's raised as a difference, not as something that was changed behind the app's back.
        let seen = try #require(m.input)
        let gh = try id(m, "github")
        #expect(Presenter.serversCard(seen)?.text == "personal has a different version of github.")
        #expect(Presenter.serversCard(seen)?.button == "Review…")
        #expect(Presenter.accountStatus(seen, slug: "personal")?.text == "Some of its servers are different from the shared ones.")
        #expect(Presenter.accountStatus(seen, slug: "work") == nil)
        #expect(Presenter.rowNote(name: "github", id: gh, seen) == RowNote(text: "Different on personal", warning: true))
        let second = try #require(m.lastUndoable)
        #expect(second.title == "Add github to every account")

        #expect(await m.undo(second.id) != nil)
        #expect(await m.undo(first.id) != nil)
        #expect(slugs.map { servers(m, $0) } == before)
        list = Presenter.serversList(try #require(m.input))
        #expect(list.shared.isEmpty && list.found.count == 5)
    }

    @Test func aHiddenAccountStaysOffEveryPage() throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let work = try #require(m.identity("work"))
        _ = try LinkExecutor.makeOwnCopy(item: "skills", folder: work.dir)
        let file = work.dir.appendingPathComponent("skills/private-only/SKILL.md")
        try FileOps.ensureDirectory(file.deletingLastPathComponent())
        try FileOps.atomicWrite(Data("private".utf8), to: file)
        var settings = AppSettings.load(m.env)
        settings.hiddenAccounts.append("work")
        try settings.save(m.env)
        m.loadNow()
        let input = try #require(m.input)
        #expect(!m.accounts.contains { $0.id == "work" })
        #expect(!Presenter.folderAccounts("skills", input).contains { $0.id == "work" })
        #expect(!Presenter.serverAccounts(name: "linear", id: try id(m, "linear"), input).contains { $0.id == "work" })
        #expect(Presenter.search(input, "private-only").isEmpty)
        #expect(!Presenter.search(input, "work").contains { $0.place == .item(.account("work")) })
        #expect(Presenter.validSelection(input, .account("work")) != .account("work"))
    }

    @Test func theAccountThatKeepsTheSharedFilesCannotBeRemoved() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        #expect(await m.removeAccount("default", deleteLogin: false) != nil)
        #expect(m.identity("default") != nil)
    }

    @Test func aStaleDecisionOverwritesNothing() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let linear = try id(m, "linear")
        let reviewed = try #require(m.input)
        try write(m, "work", "linear", other)
        let changed = try bytes(m, "work")
        #expect(await m.changeServer("linear", id: linear, slug: "work", on: false, reviewed: reviewed) == false)
        #expect(m.alert == AppModel.staleMessage || m.lastError == AppModel.staleMessage || m.lastMessage == AppModel.staleMessage)
        #expect(try bytes(m, "work") == changed)
        #expect(await m.changeServer("linear", id: linear, slug: "work", on: true, reviewed: reviewed) == false)
        #expect(try bytes(m, "work") == changed)
        #expect(m.input?.catalog == reviewed.catalog)
    }

    @Test func anAccountNamedWithANumberIsSpelledOutInSentences() async throws {
        let m = try model(.onlyOnOne)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        await m.rename("work", to: "2", color: nil)
        let i = try #require(m.input)
        #expect(i.name("work") == "2")
        #expect(i.called("work") == "account 2")
        #expect(i.called("work", first: true) == "Account 2")
        #expect(i.called("personal", first: true) == "personal")
        #expect(i.called(["work", "personal"], first: true) == "Account 2 and personal")
        #expect(i.names(["personal", "work"]) == "personal and account 2")
        // The row for a server only that account has, and the sentence about it.
        #expect(Presenter.serversList(i).found.first { $0.id == "foo" }?.note?.text == "Only on account 2")
        let item = try #require(Presenter.reviewItems(i).first { $0.name == "foo" })
        #expect(Presenter.reviewSentence(item, i) == "foo is only on account 2.")
        // Its own version of a shared server: the sentence starts with a capital.
        try write(m, "work", "linear", .http("https://other.example/mcp"))
        m.loadNow()
        let j = try #require(m.input)
        let changed = try #require(Presenter.reviewItems(j).first { $0.name == "linear" })
        #expect(Presenter.reviewSentence(changed, j) == "linear was changed on account 2 outside the app.")
        #expect(try note(m, "linear") == "Changed on account 2")
        // A name with more than digits in it is left alone.
        await m.rename("personal", to: "2_api", color: nil)
        #expect(try #require(m.input).called("personal", first: true) == "2_api")
    }

    @Test func aNewAccountNeedsAName() throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        #expect(!AppModel.isNamed(""))
        #expect(!AppModel.isNamed("  \n"))
        #expect(AppModel.isNamed(" Client "))
        #expect(m.newFolder(for: "") == "~/.claude_name")
        #expect(m.newFolder(for: "   ") == "~/.claude_name")
        #expect(m.newFolder(for: "Client Work") == "~/.claude_client_work")
    }

    @Test func anAccountThatSharesNothingGetsOnlyThatServer() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        try await m.createAccount(name: "Client", useShared: false)
        let slug = try #require(m.input?.visible.first { $0.displayName == "Client" }).slug
        #expect(m.input?.catalog?.profiles[slug] == nil)
        #expect(!FileOps.exists(try #require(m.identity(slug)).dir.appendingPathComponent("settings.json")))
        #expect(servers(m, slug).isEmpty)
        #expect(try state(m, "linear", slug) == .toggle(false, nil, false))
        #expect(await m.changeServer("linear", id: try id(m, "linear"), slug: slug, on: true))
        #expect(Set(servers(m, slug).keys) == ["linear"])
        // A server added later doesn't reach it.
        #expect(await m.saveServer(id: nil, name: "later", def: .stdio("later-mcp"), notes: nil, accounts: nil))
        #expect(Set(servers(m, slug).keys) == ["linear"])
        #expect(servers(m, "work")["later"] != nil)
        #expect(await m.changeServer("linear", id: try id(m, "linear"), slug: slug, on: false))
        #expect(servers(m, slug).isEmpty)
    }

    @Test func aFailedChangeLeavesTheSwitchWhereItWas() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-switch-test-" + UUID().uuidString)
        var deps = try Deps.demo(.failedChange, root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        deps.runner = FailingClaude(home: deps.env.home, failDirs: ["work"])
        let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
        m.loadNow()
        let sentry = try id(m, "sentry")
        #expect(try state(m, "sentry", "work") == .toggle(true, "Update waiting", false))
        // Turning it off succeeds (there's nothing in the account to remove) and stops the waiting update.
        #expect(await m.changeServer("sentry", id: sentry, slug: "work", on: false))
        #expect(try state(m, "sentry", "work") == .toggle(false, nil, false))
        #expect(try note(m, "sentry") == "Update waiting", "personal is still waiting")
        // Turning it on again runs into the same failure: the call says no and the switch stays off.
        let list = m.input?.catalog
        #expect(await m.changeServer("sentry", id: sentry, slug: "work", on: true) == false)
        #expect(servers(m, "work")["sentry"] == nil)
        #expect(m.input?.catalog == list)
        #expect(m.alert?.hasPrefix("Couldn't add sentry.") == true, "\(m.alert ?? "no alert")")
        #expect(m.alert?.contains("History") == false, "it was taken back cleanly")
        #expect(try state(m, "sentry", "work").isOff)
    }

    @Test func sharingAFolderAndUndo() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let local = try #require(m.identity("work")).dir.appendingPathComponent("skills")
        #expect(FileOps.isSymlink(local))
        #expect(await m.changeShared("skills", slug: "work", on: false))
        #expect(!FileOps.isSymlink(local))
        #expect(Presenter.folderSwitch("skills", slug: "work", try #require(m.input)).control == .toggle(false, "Has a separate copy", false))
        let file = local.appendingPathComponent("client-only/SKILL.md")
        try FileOps.ensureDirectory(file.deletingLastPathComponent())
        try FileOps.atomicWrite(Data("Client instructions".utf8), to: file)
        m.loadNow()
        #expect(Presenter.folderSwitch("skills", slug: "work", try #require(m.input)).asksBeforeOn)
        #expect(await m.changeShared("skills", slug: "work", on: true, seen: m.seen("skills", slug: "work")))
        #expect(FileOps.isSymlink(local))
        let plan = try #require(m.lastUndoable)
        #expect(await m.undo(plan.id) != nil)
        #expect(!FileOps.isSymlink(local))
        #expect(try String(contentsOf: file, encoding: .utf8) == "Client instructions")
    }

    @Test func replacingSettingsAndUndoRestoresTheExactFile() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        for item in ["settings.json", "CLAUDE.md"] {
            let local = try #require(m.identity("personal")).dir.appendingPathComponent(item)
            if FileOps.isSymlink(local) { #expect(await m.changeShared(item, slug: "personal", on: false)) }
            try FileOps.atomicWrite(Data("  mine, \(item)\n\n".utf8), to: local)
            m.loadNow()
            let mine = try Data(contentsOf: local)
            #expect(Presenter.shareConfirmation(item, slug: "personal", try #require(m.input)) != nil)
            #expect(await m.changeShared(item, slug: "personal", on: true, seen: m.seen(item, slug: "personal")))
            #expect(FileOps.isSymlink(local))
            let plan = try #require(m.lastUndoable)
            #expect(await m.undo(plan.id) != nil)
            #expect(!FileOps.isSymlink(local))
            #expect(try Data(contentsOf: local) == mine)
        }
    }

    @Test func aStaleFileDecisionKeepsTheOtherEdit() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let local = try #require(m.identity("personal")).dir.appendingPathComponent("settings.json")
        let seen = try #require(m.seen("settings.json", slug: "personal"))
        try FileOps.atomicWrite(Data("{\"model\":\"changed\"}".utf8), to: local)
        #expect(await m.changeShared("settings.json", slug: "personal", on: true, seen: seen) == false)
        #expect(!FileOps.isSymlink(local))
        #expect(try String(contentsOf: local, encoding: .utf8).contains("changed"))
        // The account that keeps the shared files can't be switched.
        #expect(await m.changeShared("settings.json", slug: "default", on: false) == false)
    }

    @Test func aBlockedUndoStaysInTheEditMenu() async throws {
        let m = try model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let um = UndoManager()
        m.undoManager = um
        #expect(await m.changeServer("linear", id: try id(m, "linear"), slug: "work", on: false))
        #expect(um.canUndo && um.undoActionName == "Remove linear from work")
        // Another app puts a different linear there: undoing would overwrite it, so it's refused.
        try write(m, "work", "linear", other)
        let changed = try bytes(m, "work")
        um.undo()
        for _ in 0..<300 where m.busy || !um.canUndo { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try bytes(m, "work") == changed)
        #expect(um.canUndo && um.undoActionName == "Remove linear from work")
        #expect(!um.canRedo)
        // Once the other app's edit is gone, the same menu item works.
        try write(m, "work", "linear", nil)
        um.undo()
        for _ in 0..<300 where m.busy || servers(m, "work")["linear"] == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(servers(m, "work")["linear"] != nil)
        #expect(um.canRedo && um.redoActionName == "Remove linear from work")
    }
}

private extension AccountSwitch.Control {
    var isOff: Bool { if case .toggle(false, _, _) = self { true } else { false } }
}

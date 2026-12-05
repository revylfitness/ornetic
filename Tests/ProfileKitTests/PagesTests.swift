import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// Every string the page presenter can produce for this input, for the wording check.
func pagesText(_ i: DeckInput) -> [String] {
    var t: [String] = []
    if let c = Presenter.serversCard(i) { t += [c.text, c.button].compactMap { $0 } }
    let list = Presenter.serversList(i)
    for s in list.shared + list.found {
        t += [s.summary, s.note?.text].compactMap { $0 }
        if let d = Presenter.serverDetails(name: s.name, id: s.serverId, i) { t += [d.label, d.value, d.signIn].compactMap { $0 } }
        if let id = s.serverId {
            let c = Presenter.removeServerConfirmation(name: s.name, id: id, i)
            t += [c.title, c.message, c.button]
        }
        for r in Presenter.serverAccounts(name: s.name, id: s.serverId, i) {
            if let c = r.state.caption { t.append(c) }
            let c = Presenter.replaceServerConfirmation(name: s.name, slug: r.id, i)
            t += [c.title, c.message, c.button]
        }
    }
    for item in SharedFiles.items {
        for r in Presenter.folderAccounts(item, i) {
            if let c = r.state.caption { t.append(c) }
            if let c = Presenter.shareConfirmation(item, slug: r.id, i) { t += [c.title, c.message, c.button] }
        }
    }
    for page in SetupPage.sidebar { t += [page.title, Presenter.blurb(page)] }
    for q in ["a", "e", "i", "o", "s"] { for h in Presenter.search(i, q) { t += [h.title, h.detail] } }
    return t
}

/// What the Settings-style pages show in every demo situation.
@Suite struct PagesTests {
    func load(_ s: DemoScenario) throws -> DeckInput {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-pages-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
        let w = try DemoScenario.build(s, root: root)
        return DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)
    }
    func item(_ i: DeckInput, _ name: String) throws -> ServerItem {
        let l = Presenter.serversList(i)
        return try #require((l.shared + l.found).first { $0.name == name })
    }
    func row(_ i: DeckInput, _ name: String, _ slug: String) throws -> AccountSwitch {
        let s = try item(i, name)
        return try #require(Presenter.serverAccounts(name: name, id: s.serverId, i).first { $0.id == slug }).state
    }

    @Test func everythingTheSameIsQuiet() throws {
        let i = try load(.allSame)
        let l = Presenter.serversList(i)
        #expect(l.shared.map(\.name) == ["context7", "filesystem", "github", "linear"])
        #expect(l.found.isEmpty)
        #expect(l.shared.allSatisfy { $0.note == nil })
        #expect(Presenter.serversCard(i) == nil)
        #expect(SetupPage.sidebar.allSatisfy { !Presenter.pageNeedsAttention(i, $0) })
        for s in l.shared {
            let rows = Presenter.serverAccounts(name: s.name, id: s.serverId, i)
            #expect(rows.count == 4)
            #expect(rows.allSatisfy { $0.state.control == .toggle(true, nil, false) && $0.state.enabled })
            #expect(Presenter.canTurnOnForAll(name: s.name, id: s.serverId, i).isEmpty)
        }
        #expect(try item(i, "github").local == false)
        #expect(try item(i, "filesystem").local == true)
    }

    @Test func removedInClaudeShowsOffWithAReason() throws {
        let i = try load(.removedOutside)
        #expect(try item(i, "linear").note == RowNote(text: "Removed on work", warning: true))
        #expect(try row(i, "linear", "work").control == .toggle(false, "Removed in Claude", false))
        #expect(try row(i, "linear", "personal").control == .toggle(true, nil, false))
        #expect(Presenter.serversCard(i)?.button == "Review…")
        #expect(Presenter.pageNeedsAttention(i, .servers))
        #expect(!Presenter.pageNeedsAttention(i, .skills))
        #expect(Presenter.canTurnOnForAll(name: "linear", id: try item(i, "linear").serverId, i) == ["work"])
    }

    @Test func changedElsewhereAsksBeforeReplacing() throws {
        let i = try load(.editedOutside)
        #expect(try item(i, "context7").note == RowNote(text: "Changed on personal", warning: true))
        let state = try row(i, "context7", "personal")
        #expect(state.control == .replace("Changed in another app"))
        #expect(!state.isOn && !state.asksBeforeOn)
        // A different version is never swept up by "Turn On for All".
        #expect(Presenter.canTurnOnForAll(name: "context7", id: try item(i, "context7").serverId, i).isEmpty)
        let c = Presenter.replaceServerConfirmation(name: "context7", slug: "personal", i)
        #expect(c.title == "Replace “context7” on “personal”?")
        #expect(c.message.contains("backup") && c.message.contains("undo"))
        #expect(c.button == "Replace")
    }

    @Test func keysAndBrokenServersAreFlagged() throws {
        let i = try load(.missingKey)
        #expect(try item(i, "context7").note == RowNote(text: "Needs a key", warning: true))
        #expect(try row(i, "context7", "work").control == .toggle(true, "Needs a key", false))
        #expect(Presenter.serversCard(i)?.button == "Add Key…")

        let j = try load(.invalid)
        #expect(try item(j, "broken").note == RowNote(text: "Can't be added", warning: true))
        #expect(try row(j, "broken", "work").control == .none("Can't be added until it's edited"))
        #expect(Presenter.serversCard(j)?.button == "Edit…")
        #expect(Presenter.canTurnOnForAll(name: "broken", id: try item(j, "broken").serverId, j).isEmpty)

        let k = try load(.failedChange)
        #expect(try item(k, "sentry").note == RowNote(text: "Update waiting", warning: true))
        #expect(try row(k, "sentry", "work").control == .toggle(true, "Update waiting", false))
        #expect(Presenter.serversCard(k)?.button == "Details…")
    }

    @Test func serversOnlyOnSomeAccountsAreListedApart() throws {
        let i = try load(.onlyOnOne)
        let l = Presenter.serversList(i)
        #expect(l.found.map(\.name) == ["foo"])
        #expect(l.found.first?.serverId == nil)
        #expect(l.found.first?.note == RowNote(text: "Only on work", warning: false))
        #expect(try row(i, "foo", "work").control == .none("Has it"))
        #expect(try row(i, "foo", "personal").control == .none("Doesn't have it"))
        // The new window lists it itself, so nothing asks for a review and nothing is flagged.
        #expect(Presenter.serversCard(i) == nil)
        #expect(!Presenter.pageNeedsAttention(i, .servers))
    }

    @Test func firstRunHasNoDeadSwitches() throws {
        let i = try load(.firstRun)
        let l = Presenter.serversList(i)
        #expect(l.shared.isEmpty)
        #expect(l.found.map(\.name) == ["context7", "filesystem", "github", "linear", "sentry"])
        #expect(try item(i, "github").note?.text == "On every account")
        #expect(try item(i, "linear").note?.text == "On 3 of 4 accounts")
        #expect(try item(i, "sentry").note?.text == "Only on work")
        for s in l.found {
            for r in Presenter.serverAccounts(name: s.name, id: nil, i) {
                guard case .none = r.state.control else { Issue.record("\(s.name) on \(r.id) shows a switch"); continue }
            }
        }
        #expect(Presenter.serversCard(i)?.button == "Use all 5 on every account")
    }

    @Test func aServersPageSaysOnlyWhatIsSafeToShow() throws {
        let i = try load(.allSame)
        let linear = try #require(Presenter.serverId(named: "linear", i))
        #expect(linear == i.catalog?.serverID(named: "linear"))
        #expect(Presenter.serverId(named: "nope", i) == nil)
        #expect(Presenter.serverDetails(name: "linear", id: linear, i)
                == ServerDetails(label: "Address", value: "mcp.linear.app", signIn: "In Claude", keys: [], serverId: linear))
        let fs = try #require(Presenter.serverDetails(name: "filesystem", id: Presenter.serverId(named: "filesystem", i), i))
        #expect(fs.label == "Command" && fs.signIn == nil)
        #expect(Presenter.serverDetails(name: "nope", id: nil, i) == nil)

        // A key is named, never shown, and counts as missing while any account lacks it.
        let k = try load(.missingKey)
        let d = try #require(Presenter.serverDetails(name: "context7", id: Presenter.serverId(named: "context7", k), k))
        #expect(d.keys.count == 1 && d.keys.allSatisfy { !$0.saved && !$0.name.isEmpty })
        #expect(d.signIn == nil)
        for scenario in DemoScenario.allCases {
            let j = try load(scenario)
            let l = Presenter.serversList(j)
            for s in l.shared + l.found {
                guard let d = Presenter.serverDetails(name: s.name, id: s.serverId, j) else { Issue.record("\(scenario): no details for \(s.name)"); continue }
                #expect(!d.value.contains("=") && !d.value.contains(" ") || d.value == "Runs on this Mac" || d.value == "Remote server", "\(scenario): \(d.value)")
            }
        }

        // One that isn't in the shared list still has a page.
        let o = try load(.onlyOnOne)
        #expect(Presenter.serverId(named: "foo", o) == nil)
        let foo = try #require(Presenter.serverDetails(name: "foo", id: nil, o))
        #expect(foo.serverId == nil && foo.keys.isEmpty)
    }

    @Test func removingAServerSaysWhoLosesIt() throws {
        let i = try load(.allSame)
        let linear = try #require(Presenter.serverId(named: "linear", i))
        let c = Presenter.removeServerConfirmation(name: "linear", id: linear, i)
        #expect(c.title == "Remove “linear”?" && c.button == "Remove")
        #expect(c.message.hasPrefix("It's removed from every account. It's on 4 accounts ("), "\(c.message)")
        #expect(c.message.contains("mcp__linear__*") && c.message.hasSuffix("You can undo this."))
        // On one account, and on none.
        var catalog = try #require(i.catalog)
        Deck.setAccounts(linear, to: ["work"], catalog: &catalog)
        var one = i; one.catalog = catalog
        #expect(Presenter.removeServerConfirmation(name: "linear", id: linear, one).message.contains(" It's on work. "))
        Deck.setAccounts(linear, to: [], catalog: &catalog)
        var none = i; none.catalog = catalog
        #expect(Presenter.removeServerConfirmation(name: "linear", id: linear, none).message.contains(" No account has it yet. "))
    }

    @Test func aFoundServerUsesTheVersionMostAccountsHave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-pages-found-\(UUID().uuidString.prefix(6))")
        let w = try DemoScenario.build(.firstRun, root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        func input() -> DeckInput { DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes) }
        func write(_ slug: String, _ name: String, _ def: JSONValue) throws {
            let file = try #require(input().identity(slug)).configFile(home: w.env.home)
            var obj = try #require(try JSONValue.parse(Data(contentsOf: file)).objectValue)
            var s = obj["mcpServers"]?.objectValue ?? [:]
            s[name] = def
            obj["mcpServers"] = .object(s)
            try FileOps.atomicWrite(JSONValue.object(obj).canonicalData, to: file)
        }
        let i = input()
        let everyone = try #require(Presenter.foundDefinition("github", i))
        #expect(Set(everyone.has) == Set(i.visible.map(\.slug)) && everyone.differs.isEmpty)
        let sentry = try #require(Presenter.foundDefinition("sentry", i))
        #expect(sentry.has == ["work"] && sentry.differs.isEmpty)
        #expect(Presenter.foundDefinition("nope", i) == nil)

        // One account with another version: the other three win, and its row says so.
        let other = JSONValue.object(["type": .string("http"), "url": .string("https://changed.example/mcp")])
        try write("personal", "github", other)
        let j = input()
        let github = try #require(Presenter.foundDefinition("github", j))
        #expect(Set(github.has) == Set(j.visible.map(\.slug)).subtracting(["personal"]) && github.differs == ["personal"])
        #expect(!Normalizer.equal(github.def, other))
        #expect(try row(j, "github", "personal").control == .none("Has a different version"))
        #expect(try row(j, "github", "work").control == .none("Has it"))
        #expect(try item(j, "github").note?.text == "On every account")

        // One each: the account listed first wins, so the answer doesn't change between looks.
        try write("personal", "sentry", other)
        let k = input()
        let order = k.visible.map(\.slug).filter { ["personal", "work"].contains($0) }
        let tie = try #require(Presenter.foundDefinition("sentry", k))
        #expect(tie.has == [order[0]] && tie.differs == [order[1]])
        #expect(Presenter.foundDefinition("sentry", k)?.has == tie.has)
    }

    @Test func foldersAndFiles() throws {
        let i = try load(.allSame)
        let skills = Dictionary(uniqueKeysWithValues: Presenter.folderAccounts("skills", i).map { ($0.id, $0.state) })
        #expect(skills["default"]?.control == .toggle(true, "The shared skills are kept in this account", false))
        #expect(skills["default"]?.enabled == false)
        #expect(skills["work"]?.control == .toggle(true, nil, false))
        #expect(Presenter.shareConfirmation("skills", slug: "work", i) == nil)

        let settings = Dictionary(uniqueKeysWithValues: Presenter.folderAccounts("settings.json", i).map { ($0.id, $0.state) })
        #expect(settings["personal"]?.control == .toggle(false, "Has different settings", true))
        #expect(settings["personal"]?.asksBeforeOn == true)
        let c = try #require(Presenter.shareConfirmation("settings.json", slug: "personal", i))
        #expect(c.title == "Replace the settings on “personal”?")
        #expect(c.message.contains("backup") && c.message.contains("undo"))
        #expect(!c.message.contains("sonnet"), "the confirmation never quotes a file")
        #expect(SetupPage.sidebar.allSatisfy { !Presenter.blurb($0).isEmpty })
    }

    @Test func ownFolderItemsAreCountedBeforeReplacing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-pages-own-\(UUID().uuidString.prefix(6))")
        let w = try DemoScenario.build(.allSame, root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        func input() -> DeckInput { DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes) }
        let work = try #require(input().identity("work"))
        _ = try LinkExecutor.makeOwnCopy(item: "skills", folder: work.dir)
        // An exact copy can be swapped for the shared folder without losing anything, so it doesn't ask.
        let copy = input()
        #expect(Presenter.folderSwitch("skills", slug: "work", copy).control == .toggle(false, "Has a separate copy", false),
                "\(String(describing: copy.shared.status["work"]?["skills"])) \(String(describing: copy.shared.ownCount["work"]))")
        let file = work.dir.appendingPathComponent("skills/client-only/SKILL.md")
        try FileOps.ensureDirectory(file.deletingLastPathComponent())
        try FileOps.atomicWrite(Data("Client instructions".utf8), to: file)
        let i = input()
        #expect(Presenter.folderSwitch("skills", slug: "work", i).control == .toggle(false, "Has 3 skills of its own", true))
        let c = try #require(Presenter.shareConfirmation("skills", slug: "work", i))
        #expect(c.title == "Replace the skills on “work”?")
        #expect(c.message == "Its 3 skills will be moved to a backup. You can undo this.")
    }

    @Test func searchFindsPagesServersItemsAndAccounts() throws {
        let i = try load(.allSame)
        #expect(Presenter.search(i, "  ").isEmpty)
        #expect(Presenter.search(i, "LINEAR").map(\.place) == [.server("linear")])
        #expect(Presenter.search(i, "linear").first?.detail == "MCP Servers")
        #expect(Presenter.search(i, "githubcopilot").map(\.title) == ["github"])
        #expect(Presenter.search(i, "skills").contains { $0.place == .item(.page(.skills)) && $0.detail.isEmpty })
        #expect(Presenter.search(i, "release").contains { $0.title == "release-notes" && $0.detail == "Skills" && $0.place == .item(.page(.skills)) })
        #expect(Presenter.search(i, "work").contains { $0.place == .item(.account("work")) && $0.detail == "Accounts" })
        #expect(Presenter.search(i, "zzzz").isEmpty)
        // A server only some accounts have is still findable.
        let j = try load(.onlyOnOne)
        #expect(Presenter.search(j, "foo").map(\.place) == [.server("foo")])
    }

    @Test func noEngineWordsOnAnyPage() throws {
        for s in DemoScenario.allCases {
            let i = try load(s)
            let l = Presenter.serversList(i)
            let names = i.scan.identities.map(\.displayName) + i.scan.identities.map(\.slug) + (l.shared + l.found).map(\.name)
                + SharedFiles.items.flatMap { i.shared.entries[$0] ?? [] }
            for t in pagesText(i) {
                #expect(Copy.bannedWord(in: t, ignoring: names) == nil, "\(s): \"\(t)\"")
            }
        }
    }
}

import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// The menu bar's menu: every row of the copy table, the order and limit, the account rows, the all-clear lines,
/// notification keys and text, and finding a fix's problem again when it's clicked.
@Suite struct MenuBarTests {
    final class Home {
        let root: URL
        var world: DemoScenario.World
        init(_ s: DemoScenario) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-menu-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
            world = try DemoScenario.build(s, root: root)
            // As after the app's first read: every account there now was always there.
            try KnownAccounts.save(Set(input.scan.identities.map(\.slug)), world.env)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        var input: DeckInput { DeckInput.load(env: world.env, runner: world.runner, store: MemorySecretStore(world.secrets), probes: world.probes) }
        var model: MenuBarModel { Presenter.menuBar(input) }
        func servers(_ folder: String?, _ edit: (inout [String: JSONValue]) -> Void) throws { try DemoScenario.setServers(root, folder, edit) }
        func settings(_ edit: (inout AppSettings) -> Void) throws {
            var s = AppSettings.load(world.env); edit(&s); try s.save(world.env)
        }
        func catalog(_ edit: (inout Catalog) -> Void) throws {
            var c = try #require(Catalog.load(world.env)); edit(&c); try c.save(world.env)
        }
        /// A new Claude Code account made outside the app, with these servers.
        func newAccount(_ folder: String, servers: [String: JSONValue] = [:]) throws {
            try DemoScenario.writeJSON(["mcpServers": .object(servers)], root.appendingPathComponent(".claude_\(folder)/.claude.json"))
        }
    }

    static let stdio: JSONValue = ["type": "stdio", "command": "foo-mcp", "args": [], "env": [:]]

    func only(_ m: MenuBarModel) throws -> MenuProblem {
        #expect(m.allProblems.count == 1, "\(m.allProblems.map(\.heading))")
        return try #require(m.allProblems.first)
    }
    func titles(_ p: MenuProblem) -> [String] { p.buttons.map(\.title) }

    // MARK: All clear and accounts

    @Test func allClearWithFourAccounts() throws {
        let m = try Home(.allSame).model
        #expect(m.allProblems.isEmpty && m.problems.isEmpty && m.more == nil)
        #expect(m.allClear == "All 4 accounts are up to date")
        #expect(!m.dot && m.accessibilityLabel == "Ornetic")
        #expect(m.claudeHeading == "Accounts" && m.codexRows.isEmpty)
        #expect(m.claudeRows.map(\.name) == ["Default", "api", "personal", "work"])
        #expect(m.claudeRows.allSatisfy { $0.subtitle == nil && !$0.loggedOut && $0.tooltip == nil })
        #expect(m.claudeRows.first?.action == .perform(.openAccount(slug: m.claudeRows[0].id)))
        #expect(m.busyLine == nil && m.fixesEnabled && m.result == nil && m.undo == nil)
    }

    @Test func allClearBeforeAnythingIsShared() throws {
        let m = try Home(.firstRun).model
        #expect(m.allProblems.isEmpty)
        #expect(m.allClear == "Open Ornetic to get started")
    }

    @Test func allClearWithOneAccount() throws {
        let h = try Home(.realClone)
        let i = h.input
        try h.catalog { c in for s in i.visible.map(\.slug) where s != "2" { c.profiles[s] = nil } }
        try h.settings { $0.keptSeparate = i.visible.map(\.slug).filter { $0 != "2" } }
        let m = h.model
        #expect(m.allProblems.isEmpty, "\(m.allProblems.map(\.heading))")
        #expect(m.allClear == "Account 2 is up to date")
    }

    @Test func rowSubtitlesAreNotProblems() throws {
        let h = try Home(.realClone)
        // A folder with settings but no .claude.json yet: Claude Code hasn't been opened with it.
        try DemoScenario.writeJSON([:], h.root.appendingPathComponent(".claude_5/settings.json"))
        let m = h.model
        let rows = Dictionary(uniqueKeysWithValues: m.claudeRows.map { ($0.name, $0) })
        let loggedOut = try #require(rows["2_api"])
        #expect(loggedOut.subtitle == "Not logged in" && loggedOut.loggedOut)
        #expect(loggedOut.action == .perform(.logIn(slug: loggedOut.id)) && loggedOut.tooltip == "Log In…")
        // Never opened: says so, whatever its login state; clicking it still logs in or opens it as usual.
        let unopened = try #require(rows["5"])
        #expect(unopened.subtitle == "Not opened yet")
        #expect(unopened.action == .perform(unopened.loggedOut ? .logIn(slug: "5") : .openAccount(slug: "5")))
        #expect(rows["2"]?.subtitle == nil)
        // Only Default's missing server needs the user; logged-out and unopened accounts don't.
        #expect(m.allProblems.map(\.kind) == [.behind])
    }

    @Test func codexHeadings() throws {
        let m = try Home(.codex).model
        #expect(m.claudeHeading == "Claude Code" && m.codexHeading == "Codex")
        #expect(m.claudeRows.count == 4 && m.codexRows.map(\.name) == ["Codex"])
        #expect(m.allClear == "All 5 accounts are up to date")
        #expect(m.render().contains("Claude Code\n  Default"))
    }

    @Test func hiddenAccountsAreLeftOut() throws {
        let h = try Home(.hiddenAccount)
        try h.servers(nil) { _ in }
        try DemoScenario.writeJSON(["mcpServers": ["hidden-only": Self.stdio]], h.root.appendingPathComponent(".claude/.claude.json"))
        let i = h.input
        #expect(i.scan.identities.count > i.visible.count)
        let m = h.model
        #expect(m.claudeRows.count == i.visible.count)
        #expect(!m.claudeRows.contains { $0.id == "claude-explicit" })
        #expect(m.allProblems.isEmpty && !m.dot)
    }

    // MARK: The copy table

    @Test func onlyOnOneAccount() throws {
        let p = try only(Home(.onlyOnOne).model)
        #expect(p.kind == .extra && p.heading == "foo is only on work" && p.subtitle == "It isn't shared")
        #expect(titles(p) == ["Add to All Accounts", "Keep on work Only"])
        #expect(p.keys == ["extra/work/foo"] && p.outside)
    }

    @Test func onlyOnNumberedAccounts() throws {
        let h = try Home(.realClone)
        try h.servers("2") { $0["notion2"] = Self.stdio }
        #expect(h.model.allProblems.map(\.kind) == [.extra, .behind])
        var p = try #require(h.model.allProblems.first)
        #expect(p.heading == "notion2 is only on account 2")
        #expect(titles(p) == ["Add to All Accounts", "Keep on Account 2 Only"])
        #expect(p.keys == ["extra/2/notion2"])
        try h.servers(nil) { $0["notion2"] = Self.stdio }
        p = try #require(h.model.allProblems.first { $0.kind == .extra })
        #expect(p.heading == "notion2 is only on Default and account 2")
        #expect(titles(p) == ["Add to All Accounts", "Keep on 2 Accounts Only"])
        #expect(Set(p.keys) == ["extra/2/notion2", "extra/\(h.input.visible[0].slug)/notion2"])
    }

    @Test func onEveryAccountButNotShared() throws {
        let h = try Home(.allSame)
        for f in [nil, "work", "personal", "api"] { try h.servers(f) { $0["bar"] = Self.stdio } }
        let p = try only(h.model)
        #expect(p.heading == "bar is on all 4 accounts but isn't shared" && p.subtitle == nil)
        #expect(titles(p) == ["Add to Shared Servers", "Leave As Is"])
        #expect(p.buttons[1].action.isFix)
        if case .decide(_, let d, _) = p.buttons[0].action { #expect(d == .addToAll) } else { Issue.record("not a decision") }
        if case .decide(_, let d, _) = p.buttons[1].action { #expect(d == .ignore) } else { Issue.record("not a decision") }
    }

    @Test func keyLikeSettingsGoToTheWindow() throws {
        let h = try Home(.allSame)
        let keyed: JSONValue = ["type": "stdio", "command": "baz-mcp", "args": [], "env": ["BAZ_TOKEN": "00000000000000000000000001"]]
        for f in [nil, "work", "personal", "api"] { try h.servers(f) { $0["baz"] = keyed } }
        var p = try only(h.model)
        #expect(titles(p) == ["Review in Ornetic…", "Leave As Is"])
        #expect(p.buttons[0].action == .perform(.review) && !p.buttons[0].action.isFix)
        for f in ["work", "personal", "api"] { try h.servers(f) { $0["baz"] = nil } }
        p = try only(h.model)
        #expect(titles(p) == ["Review in Ornetic…", "Keep on Default Only"])
    }

    @Test func keyLikeDetection() {
        #expect(Findings.looksLikeKey(["command": "x", "env": ["K": "FictionalOpaqueValueForTests0123456789"]]))
        #expect(Findings.looksLikeKey(["type": "http", "headers": ["Authorization": "Bearer abc"]]))
        #expect(Findings.looksLikeKey(["type": "http", "url": "https://mcp.example/mcp?api_key=abc123"]))
        #expect(Findings.looksLikeKey(["command": "npx", "args": ["-y", "pkg", "--token=abc123"]]))
        #expect(!Findings.looksLikeKey(["command": "x", "env": ["K": "${K}"]]))
        #expect(!Findings.looksLikeKey(["command": "npx", "args": ["-y", "@upstash/context7-mcp"]]))
        #expect(!Findings.looksLikeKey(["type": "http", "url": "https://mcp.example/mcp?region=eu"]))
    }

    @Test func removedOutside() throws {
        let h = try Home(.removedOutside)
        var p = try only(h.model)
        #expect(p.kind == .removed && p.heading == "linear was removed from work" && p.subtitle == "Changed outside Ornetic")
        #expect(titles(p) == ["Add It Back", "Leave It Off work"])
        #expect(p.keys == ["removed/work/linear"])
        try h.servers("personal") { $0["linear"] = nil }
        p = try only(h.model)
        #expect(p.heading == "linear was removed from personal and work")
        #expect(titles(p) == ["Add It Back", "Leave It Off 2 Accounts"])
    }

    @Test func changedOutside() throws {
        let h = try Home(.editedOutside)
        var p = try only(h.model)
        #expect(p.kind == .changed && p.heading == "context7 was changed on personal" && p.subtitle == "Changed outside Ornetic")
        #expect(titles(p) == ["Keep personal's Version", "Use the Shared Version"])
        #expect(p.keys == ["changed/personal/context7"])
        try h.servers("work") { $0["context7"] = Self.stdio }
        p = try only(h.model)
        #expect(titles(p) == ["Keep Their Versions", "Use the Shared Version"])
    }

    @Test func alwaysDifferent() throws {
        // An account that had its own version before the server was shared: different, not changed, and not notified.
        let h = try Home(.realClone)
        try h.servers("3") { $0["linear"] = Self.stdio }
        let p = try #require(h.model.allProblems.first { $0.id == "different/linear" })
        #expect(p.heading == "Account 3 has a different version of linear" && p.subtitle == nil)
        #expect(titles(p) == ["Keep Account 3's Version", "Use the Shared Version"])
        #expect(p.keys.isEmpty && !p.outside)
    }

    @Test func behindAddRemoveOlderAndSeveral() throws {
        // Missing: Default lacks one shared server.
        var p = try only(Home(.realClone).model)
        #expect(p.kind == .behind && p.heading == "Default is missing zoo-mcp" && p.subtitle == nil)
        #expect(titles(p) == ["Add zoo-mcp to Default"])
        #expect(p.keys.isEmpty)

        // Still there: the shared list no longer has it.
        var h = try Home(.allSame)
        try h.catalog { c in c.servers = c.servers.filter { $0.value.name != "linear" }; for k in c.sets.keys { c.sets[k]!.serverIds.removeAll { !c.servers.keys.contains($0) } } }
        p = try only(h.model)
        #expect(p.heading == "linear is still on 4 accounts" && p.subtitle == "It's no longer shared")
        #expect(titles(p) == ["Remove linear from 4 Accounts"])

        // Older: the shared version changed.
        h = try Home(.allSame)
        try h.catalog { c in let id = c.serverID(named: "linear")!; c.servers[id]!.def = DemoHome.http("https://mcp.linear.example/v2") }
        p = try only(h.model)
        #expect(p.heading == "4 accounts have an older linear")
        #expect(titles(p) == ["Update linear on 4 Accounts"])

        // Several, with nothing removed: one button updates them.
        h = try Home(.realClone)
        try h.servers("3") { $0["github"] = nil }
        p = try only(h.model)
        #expect(p.heading == "2 accounts need updates" && p.subtitle == "Adds zoo-mcp and github")
        #expect(titles(p) == ["Update 2 Accounts"])
        if case .update(let slugs, _) = p.buttons[0].action { #expect(Set(slugs).count == 2) } else { Issue.record("not an update") }

        // Several, removing something: the window shows what would go.
        h = try Home(.allSame)
        try h.catalog { c in
            c.servers = c.servers.filter { $0.value.name != "linear" }
            for k in c.sets.keys { c.sets[k]!.serverIds.removeAll { !c.servers.keys.contains($0) } }
            let id = c.serverID(named: "context7")!; c.servers[id]!.def = DemoHome.stdio("npx", ["-y", "@upstash/context7-mcp@2"])
        }
        p = try only(h.model)
        #expect(p.heading == "4 accounts need updates")
        #expect(p.subtitle == "Removes linear, updates context7")
        #expect(titles(p) == ["Review in Ornetic…"] && p.buttons[0].action == .show(.page(.servers)))
    }

    @Test func couldNotUpdate() throws {
        let p = try only(Home(.failedChange).model)
        #expect(p.kind == .failed && p.heading.hasPrefix("Couldn't update ") && p.subtitle == nil)
        #expect(p.heading == "Couldn't update personal and work")
        #expect(titles(p) == ["Try Again"] && p.keys.isEmpty)
    }

    @Test func needsAKey() throws {
        let h = try Home(.missingKey)
        var p = try only(h.model)
        #expect(p.kind == .needsKey && p.heading == "context7 needs a key" && p.subtitle == "No account can use it yet")
        #expect(titles(p) == ["Add Key…"] && p.keys.isEmpty)
        if case .perform(.addKey) = p.buttons[0].action {} else { Issue.record("not Add Key") }
        // A key kept for one account only: the others can't use it yet.
        h.world.secrets["work/CONTEXT7_API_KEY"] = "x"
        p = try only(h.model)
        #expect(p.subtitle == "Default, api and personal can't use it yet")
    }

    @Test func cannotBeAdded() throws {
        let p = try only(Home(.invalid).model)
        #expect(p.kind == .invalid && p.heading == "broken can't be added")
        #expect(p.subtitle == "Enter the command that starts the server")
        #expect(titles(p) == ["Edit…"])
    }

    @Test func unreadableFile() throws {
        let h = try Home(.realClone)
        try Data("{ not json".utf8).write(to: h.root.appendingPathComponent(".claude_2/.claude.json"))
        let m = h.model
        let p = try #require(m.allProblems.first { $0.kind == .unreadable })
        #expect(p.heading == "Account 2's .claude.json can't be read")
        #expect(p.subtitle == "Ornetic won't change it until it can be read")
        #expect(p.buttons.isEmpty && p.headingAction == .show(.account("2")))
        #expect(p.keys == ["unreadable/2"])
        #expect(m.claudeRows.first { $0.id == "2" }?.subtitle == "Can't be read")
    }

    @Test func newAccountAndKeepSeparate() throws {
        let h = try Home(.realClone)
        try h.newAccount("4")
        let p = try #require(h.model.allProblems.first { $0.kind == .newAccount })
        #expect(p.heading == "Account 4 doesn't use the shared servers" && p.subtitle == nil)
        #expect(titles(p) == ["Use Shared Servers", "Keep Separate"])
        #expect(p.buttons[0].action == .useShared(slug: "4") && p.buttons[1].action == .keepSeparate(slug: "4"))
        #expect(p.keys == ["new/4"] && p.target == .show(.account("4")))
        try h.settings { $0.keptSeparate = ["4"] }
        #expect(!h.model.allProblems.contains { $0.kind == .newAccount })
        // Still listed with the other accounts, and asked about again once that choice is undone.
        #expect(h.model.claudeRows.contains { $0.id == "4" })
        try h.settings { $0.keptSeparate = [] }
        #expect(h.model.allProblems.contains { $0.id == p.id })
    }

    @Test func codexNewAccountOpensTheWindow() throws {
        let h = try Home(.codex)
        let codex = try #require(h.input.visible.first { $0.isCodex })
        try h.catalog { $0.profiles[codex.slug] = nil }
        try KnownAccounts.save(try #require(KnownAccounts.load(h.world.env)).subtracting([codex.slug]), h.world.env)
        let p = try only(h.model)
        #expect(p.heading == "Codex doesn't use the shared servers")
        #expect(p.buttons[0].action == .show(.account(codex.slug)))
        // Before "Add Codex" has run once, the window adds it by itself: nothing to ask.
        try h.settings { $0.codexAdded = false }
        #expect(h.model.allProblems.isEmpty)
    }

    // MARK: Order, limit and state

    @Test func orderAndLimit() throws {
        let h = try Home(.realClone)
        try Data("{ not json".utf8).write(to: h.root.appendingPathComponent(".claude_3/.claude.json"))
        try h.newAccount("4")
        try h.servers("2") { $0["notion2"] = Self.stdio }
        let m = h.model
        #expect(m.allProblems.map(\.kind) == [.extra, .newAccount, .behind, .unreadable])
        #expect(m.problems.map(\.kind) == [.extra, .newAccount, .behind])
        #expect(m.more == "Show 1 More in Ornetic")
        #expect(m.accessibilityLabel == "Ornetic, 4 things need you" && m.dot)
        #expect(m.allClear == nil)
    }

    @Test func busyLines() throws {
        let i = try Home(.realClone).input
        #expect(Presenter.menuBar(i, state: .init(busy: .blocked)).busyLine == "Finish in Ornetic first")
        #expect(Presenter.menuBar(i, state: .init(busy: .updating("2"))).busyLine == "Updating account 2…")
        #expect(Presenter.menuBar(i, state: .init(busy: .updating(nil))).busyLine == "Updating…")
        #expect(Presenter.menuBar(i, state: .init(busy: .checking)).busyLine == "Checking…")
        #expect(!Presenter.menuBar(i, state: .init(busy: .blocked)).fixesEnabled)
        #expect(Presenter.menuBar(nil).busyLine == "Checking…")
        let m = Presenter.menuBar(i, state: .init(busy: .blocked))
        #expect(m.render().contains("[Add zoo-mcp to Default] (off)"))
    }

    @Test func resultAndUndoLines() throws {
        let i = try Home(.allSame).input
        let r = MenuResult.failed("Add to All Accounts", reason: "The catalog couldn't be saved.")
        #expect(r.title == "Couldn't finish Add to All Accounts" && r.subtitle == "The server list couldn't be saved")
        let u = MenuUndo(button: "Add to All Accounts", subtitle: "notion", kind: .change(planId: "p1"))
        let m = Presenter.menuBar(i, state: .init(result: r, undo: u))
        #expect(m.result == r && m.undo?.title == "Undo Add to All Accounts" && m.undo?.subtitle == "notion")
        #expect(MenuResult.changed.title == "This changed while you were looking at it. Try again.")
    }

    // MARK: Keys and finding a problem again

    @Test func keysAndFixesAreStableAcrossRescans() throws {
        let h = try Home(.realClone)
        try h.newAccount("4")
        try h.servers("2") { $0["notion2"] = Self.stdio }
        try h.servers("3") { $0["linear"] = Self.stdio }
        let a = h.model.allProblems, b = h.model.allProblems
        #expect(a.map(\.id) == b.map(\.id))
        #expect(a.map(\.keys) == b.map(\.keys))
        #expect(a.map(\.buttons) == b.map(\.buttons))
    }

    @Test func aFixFindsItsProblemAgain() throws {
        let h = try Home(.removedOutside)
        let p = try only(h.model)
        let addBack = p.buttons[0].action
        #expect(Presenter.menuCheck(addBack, problemID: p.id, h.input) == .ready)
        // Removed from another account too: the same problem, but not the one that was offered.
        try h.servers("personal") { $0["linear"] = nil }
        #expect(Presenter.menuCheck(addBack, problemID: p.id, h.input) == .changed)
        // Put back everywhere: nothing to do.
        let def = try #require(h.input.scan.status(h.input.visible[0].slug)?.config.mcpServers["linear"])
        try h.servers("personal") { $0["linear"] = def }
        try h.servers("work") { $0["linear"] = def }
        #expect(Presenter.menuCheck(addBack, problemID: p.id, h.input) == .gone)
        // Opening something is always fine.
        #expect(Presenter.menuCheck(.perform(.review), problemID: p.id, h.input) == .ready)
    }

    @Test func anUpdateWhoseStepsChangedIsNotRun() throws {
        let h = try Home(.realClone)
        let p = try only(h.model)
        #expect(Presenter.menuCheck(p.buttons[0].action, problemID: p.id, h.input) == .ready)
        try h.catalog { c in let id = c.serverID(named: "zoo-mcp")!; c.servers[id]!.def = DemoHome.http("https://mcp.zoo.example/v2") }
        #expect(Presenter.menuCheck(p.buttons[0].action, problemID: p.id, h.input) == .changed)
    }

    // MARK: Notifications

    @Test func noticeForOneProblem() throws {
        let p = try only(Home(.onlyOnOne).model)
        let n = try #require(Presenter.menuNotice([p]))
        #expect(n.title == "foo is only on work" && n.body == "Changed outside Ornetic")
        #expect(n.keys == ["extra/work/foo"] && n.target == .perform(.review))
    }

    @Test func noticeCombinesSeveral() throws {
        let h = try Home(.realClone)
        try h.newAccount("4")
        try h.servers("2") { $0["notion2"] = Self.stdio }
        try h.servers("3") { $0["notion3"] = Self.stdio }
        let ps = h.model.allProblems
        var n = try #require(Presenter.menuNotice(ps))
        #expect(n.title == "3 changes outside Ornetic")
        #expect(n.body == "notion2 is only on account 2, and 2 more")
        #expect(Set(n.keys) == ["extra/2/notion2", "extra/3/notion3", "new/4"])
        #expect(n.target == .show(nil))
        // The update Default needs isn't notified: it comes from something done in the window.
        #expect(!n.title.contains("4"))
        try Data("{ not json".utf8).write(to: h.root.appendingPathComponent(".claude_2_api/.claude.json"))
        n = try #require(Presenter.menuNotice(h.model.allProblems))
        #expect(n.title == "4 things need you")
        let one = try #require(h.model.allProblems.first { $0.kind == .newAccount })
        #expect(Presenter.menuNotice([one])?.body == "Added outside Ornetic")
        let unreadable = try #require(h.model.allProblems.first { $0.kind == .unreadable })
        #expect(Presenter.menuNotice([unreadable])?.body == "Ornetic won't change it until it can be read")
    }

    @Test func problemsFromTheWindowNeverNotify() throws {
        for s in [DemoScenario.failedChange, .missingKey, .invalid, .realClone] {
            let ps = try Home(s).model.allProblems
            #expect(!ps.isEmpty)
            #expect(Presenter.menuNotice(ps) == nil, "\(s)")
        }
        let f = Presenter.failedNotice("Add to All Accounts")
        #expect(f.title == "Couldn't finish Add to All Accounts" && f.body == "Open Ornetic to see why")
    }

    @Test func noticesHoldOnlyNames() throws {
        let h = try Home(.realClone)
        try h.newAccount("4")
        try h.servers("2") { $0["notion2"] = DemoHome.http("https://user:pw@mcp.example/mcp?token=abc") }
        for p in h.model.allProblems {
            guard let n = Presenter.menuNotice([p]) else { continue }
            for t in [n.title, n.body] {
                #expect(!t.contains("@") && !t.contains("://") && !t.contains(h.root.path) && !t.contains("abc"), "\(t)")
            }
        }
    }

    // MARK: Words

    @Test func noBannedWordsAnywhere() throws {
        var text: [String] = []
        for s in DemoScenario.allCases {
            let h = try Home(s)
            let i = h.input
            for st in [MenuBarState(), .init(busy: .blocked), .init(busy: .updating(i.visible.first?.slug)), .init(busy: .checking)] {
                text += Presenter.menuBar(i, state: st).allText
            }
            let m = h.model
            if let n = Presenter.menuNotice(m.allProblems) { text += [n.title, n.body] }
            for p in m.allProblems { if let n = Presenter.menuNotice([p]) { text += [n.title, n.body] } }
        }
        let h = try Home(.realClone)
        try h.newAccount("4")
        try h.servers("2") { $0["notion2"] = Self.stdio }
        try h.servers("3") { $0["linear"] = Self.stdio }
        try Data("{ not json".utf8).write(to: h.root.appendingPathComponent(".claude_2_api/.claude.json"))
        text += h.model.allText
        text += [MenuResult.failed("Add to All Accounts", reason: "The catalog's profile couldn't be saved.").subtitle!,
                 MenuResult.changed.title, Presenter.failedNotice("Keep Separate").title, Presenter.failedNotice("Keep Separate").body,
                 MenuUndo(button: "Keep on Account 2 Only", subtitle: "notion2", kind: .settings(ignored: [], keptSeparate: [])).title]
        #expect(text.count > 200)
        for t in text { #expect(Copy.bannedWord(in: t) == nil, "\(t)") }
        // No sentence ends with a full stop, and none starts with a check mark.
        for t in Presenter.menuBar(h.input).allText where t != MenuResult.changed.title { #expect(!t.hasSuffix(".") && !t.hasPrefix("✓"), "\(t)") }
    }

    @Test func menuCommandPrintsTheDemo() throws {
        let h = try Home(.removedOutside)
        let text = Presenter.menuBar(h.input).render(showKeys: true)
        #expect(text.hasPrefix("Ornetic, 1 thing needs you"))
        #expect(text.contains("⚠ linear was removed from work\n  Changed outside Ornetic\n    [Add It Back]\n    [Leave It Off work]"))
        #expect(text.contains("keys: removed/work/linear"))
        #expect(text.hasSuffix("Quit Ornetic  ⌘Q"))
    }
}

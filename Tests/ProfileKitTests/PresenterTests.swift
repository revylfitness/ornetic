import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// What the main screen says in every demo situation, and that it never uses engine words.
@Suite struct PresenterTests {
    func load(_ s: DemoScenario) throws -> (DeckInput, DemoScenario.World) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-presenter-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
        let w = try DemoScenario.build(s, root: root)
        let input = DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)
        return (input, w)
    }

    func allText(_ i: DeckInput) -> [String] {
        let st = Presenter.statusLine(i)
        var t = [st.text, st.button].compactMap { $0 }
        for a in Presenter.accountRows(i) { t += [a.name, a.detail, a.note].compactMap { $0 } }
        for s in Presenter.serverRows(i) { t += [s.name, s.detail, s.button].compactMap { $0 } }
        for r in Presenter.reviewRows(i) { t.append(r.text); t += r.choices.map(\.title) }
        if let p = Presenter.syncChange(i) { t.append(p.title) }
        t.append(st.message)
        t.append(Presenter.openFolderName(i))
        if let s = Presenter.serversCard(i) { t += [s.text, s.button].compactMap { $0 } }
        for slug in i.scan.identities.map(\.slug) {
            if let s = Presenter.accountStatus(i, slug: slug) { t += [s.text, s.button].compactMap { $0 } }
        }
        t += SetupPage.allCases.map(\.title)
        for page in SetupPage.sharing {
            for slug in i.visible.map(\.slug) {
                t.append(Presenter.sharingTitle(page.items, account: slug, shared: true))
                t.append(Presenter.sharingTitle(page.items, account: slug, shared: false))
            }
        }
        for a in Presenter.accountRows(i) { if let s = a.separate { t.append(s) } }
        return t
    }

    @Test func sharedSetup() throws {
        let (i, _) = try load(.allSame)
        #expect(Presenter.attention(i) == Attention())
        #expect(Presenter.serversCard(i) == nil)
        // Default holds the files; work shares them; personal and api have their own settings.
        let settings = Dictionary(uniqueKeysWithValues: Presenter.folderAccounts("settings.json", i).map { ($0.id, $0.state) })
        #expect(settings.values.filter(\.isOn).count == 2)
        #expect(Presenter.folderAccounts("CLAUDE.md", i).allSatisfy { $0.state.isOn })

        let home = i.visible.first { i.shared.status[$0.slug]?["settings.json"] == .source }!.slug
        #expect(settings[home]?.isOn == true && settings[home]?.enabled == false)
        #expect(settings[home]?.caption == "The shared settings are kept in this account")
        #expect(settings["work"]?.control == .toggle(true, nil, false))
        #expect(settings["personal"]?.control == .toggle(false, "Has different settings", true))
        #expect(Presenter.folderSwitch("skills", slug: "work", i).control == .toggle(true, nil, false))
        #expect(SetupPage.servers.items.isEmpty, "servers are switched on each server's page")

        #expect(Presenter.separateNote(i, slug: "personal") == "Separate settings")
        #expect(Presenter.separateNote(i, slug: "work") == nil)
        #expect(Presenter.separateNote(i, slug: home) == nil)
        #expect(Presenter.accountRows(i).first { $0.id == "personal" }?.separate == "Separate settings")
        #expect(Presenter.sharingTitle(["settings.json"], account: "work", shared: true) == "Share settings with work")
        #expect(Presenter.sharingTitle(["skills", "agents", "commands"], account: "work", shared: false) == "Give work separate skills, agents and commands")
        #expect(i.shared.settingsKeys == ["includeCoAuthoredBy", "model", "permissions"])
        #expect(i.shared.entries["commands"] == ["ship", "test"])
        #expect(i.shared.instructions?.hasPrefix("# How we work") == true)
    }

    @Test func sharedSetupFirstRunAndNothingToShare() throws {
        let (i, w) = try load(.firstRun)
        #expect(Presenter.serversCard(i)?.intent == .useAll)
        #expect(Presenter.attention(i).pages.isEmpty, "first run isn't a problem")
        // With nothing in the shared folder there's nothing to switch on.
        let folders = (try FileManager.default.contentsOfDirectory(atPath: w.env.home.path)).filter { $0.hasPrefix(".claude") }
        for f in folders { for item in ["CLAUDE.md", "skills", "agents", "commands"] + (f == ".claude" ? ["settings.json"] : []) {
            try? FileManager.default.removeItem(at: w.env.home.appendingPathComponent(f).appendingPathComponent(item))
        } }
        let empty = DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)
        let rows = Presenter.folderAccounts("CLAUDE.md", empty)
        #expect(rows.count == 4 && rows.allSatisfy { !$0.state.enabled && !$0.state.isOn })
        #expect(rows.allSatisfy { $0.state.caption == "No shared instructions yet" })
        #expect(rows.allSatisfy { Presenter.shareConfirmation("CLAUDE.md", slug: $0.id, empty) == nil })
        // work's link to the settings file that's gone isn't raised: there's nothing to switch to.
        #expect(empty.shared.status["work"]?["settings.json"].map { if case .broken = $0 { true } else { false } } == true)
        #expect(!Presenter.pageNeedsAttention(empty, .settings))
        #expect(Presenter.folderSwitch("settings.json", slug: "work", empty) == AccountSwitch(.toggle(false, "No shared settings yet", false), enabled: false))
    }

    @Test func statusTone() throws {
        #expect(Presenter.statusLine(try load(.allSame).0).tone == .good)
        #expect(Presenter.statusLine(try load(.allSame).0).message == "All 4 accounts have the same 4 servers.")
        #expect(Presenter.statusLine(try load(.firstRun).0).tone == .start)
        #expect(Presenter.statusLine(try load(.realClone).0).tone == .attention)
        #expect(Presenter.statusLine(try load(.failedChange).0).tone == .failed)
    }

    @Test func allSame() throws {
        let (i, _) = try load(.allSame)
        let st = Presenter.statusLine(i)
        #expect(st.text == "✓ All 4 accounts have the same 4 servers.")
        #expect(st.allGood && st.button == nil)
        #expect(Presenter.serverRows(i).allSatisfy { $0.detail == nil && !$0.problem })
        let summaries = Dictionary(uniqueKeysWithValues: Presenter.serverRows(i).map { ($0.name, $0.summary) })
        #expect(summaries["linear"] == "mcp.linear.app")
        #expect(summaries["context7"] == "@upstash/context7-mcp")
        #expect(summaries["github"] == "api.githubcopilot.com")
        #expect(Presenter.accountRows(i).map(\.name) == ["Default", "api", "personal", "work"] || Presenter.accountRows(i).count == 4)
        let api = Presenter.accountRows(i).first { $0.id.contains("api") }!
        #expect(api.detail == "API key" && api.primary == .open)
    }

    @Test func realClone() throws {
        let (i, _) = try load(.realClone)
        let st = Presenter.statusLine(i)
        #expect(st.text == "Default is missing zoo-mcp.")
        #expect(st.button == "Add zoo-mcp to Default")
        #expect(st.intent == .sync)
        let rows = Presenter.accountRows(i)
        #expect(rows.count == 6)
        #expect(rows.filter { $0.primary == .logIn }.count == 2)
    }

    @Test func firstRun() throws {
        let (i, _) = try load(.firstRun)
        let st = Presenter.statusLine(i)
        #expect(st.text == "Found 4 accounts using 5 different servers.")
        #expect(st.button == "Use all 5 on every account")
        #expect(st.intent == .useAll)
        #expect(Presenter.serverRows(i).isEmpty)
    }

    @Test func removedOutside() throws {
        let (i, _) = try load(.removedOutside)
        let st = Presenter.statusLine(i)
        #expect(st.text == "linear was removed from work outside the app.")
        #expect(st.button == "Review")
        let r = Presenter.reviewRows(i)
        #expect(r.first?.choices.map(\.title) == ["Add it back", "Leave it off work"])
        #expect(Presenter.serverRows(i).first?.name == "linear") // problems first
        #expect(Presenter.accountRows(i).first { $0.id == "work" }?.note == "Changed outside the app")
        #expect(Presenter.accountStatus(i, slug: "work")?.intent == .review)
        #expect(Presenter.attention(i).accounts == ["work"])
        #expect(Presenter.attention(i).pages == [.servers])
    }

    @Test func editedOutside() throws {
        let (i, _) = try load(.editedOutside)
        #expect(Presenter.statusLine(i).text == "context7 was changed on personal outside the app.")
        #expect(Presenter.reviewRows(i).first?.choices.map(\.title) == ["Use the shared version", "Keep personal's version"])
        #expect(Presenter.serverRows(i).first { $0.name == "context7" }?.detail == "Changed on personal")
    }

    @Test func invalid() throws {
        let (i, _) = try load(.invalid)
        let st = Presenter.statusLine(i)
        #expect(st.text == "broken can't be added. Enter the command that starts the server.", "\(st.text)")
        #expect(st.button == "Edit")
        #expect(Presenter.serverRows(i).first?.name == "broken")
        #expect(Presenter.serverRows(i).first?.detail == "Enter the command that starts the server.")
    }

    @Test func onlyOnOne() throws {
        let (i, _) = try load(.onlyOnOne)
        #expect(Presenter.statusLine(i).text == "foo is only on work.")
        #expect(Presenter.reviewRows(i).first?.choices.map(\.title) == ["Add to all", "Ignore"])
    }

    @Test func missingKey() throws {
        let (i, _) = try load(.missingKey)
        let st = Presenter.statusLine(i)
        #expect(st.text == "context7 needs a key.")
        #expect(st.button == "Add Key")
        #expect(Presenter.serverRows(i).first?.detail == "Needs a key")
    }

    @Test func failedChange() throws {
        let (i, _) = try load(.failedChange)
        let st = Presenter.statusLine(i)
        #expect(st.text == "Couldn't update 2 (personal and work).", "\(st.text)")
        #expect(st.button == "Details" && st.intent == .history)
        #expect(Presenter.accountRows(i).filter { $0.note == "Couldn't update" }.count == 2)
        #expect(Presenter.accountStatus(i, slug: "work") == StatusLine(text: "Couldn't update this account.", button: "Details…", intent: .history, allGood: false))
        #expect(Presenter.attention(i).accounts == ["personal", "work"])
    }

    @Test func openSessionsToast() throws {
        let (i, w) = try load(.openSessions)
        #expect(Presenter.accountRows(i).first { $0.id == "work" }?.openSessions == 1)
        // A change that adds a server everywhere.
        var c = i.catalog!
        Deck.addServer(name: "zoo", def: .stdio("zoo"), catalog: &c)
        let new = DeckInput.report(env: i.env, scan: i.scan, catalog: c, runner: w.runner, secrets: i.secrets, plugins: i.pluginServers)
        var plan = Deck.changePlan(scan: i.scan, old: i.report, new: new, title: "Add zoo")
        let rep = PlanExecutor(env: i.env, runner: w.runner, identities: i.scan.identities).apply(&plan, newCatalog: c)
        #expect(rep.ok)
        #expect(Presenter.doneText(rep, plan: plan, i) == "Updated 4 accounts. Restart 2 open sessions to use it.")
        let after = DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)
        #expect(Presenter.statusLine(after).text == "✓ All 4 accounts have the same 5 servers.")
    }

    @Test func hiddenAccount() throws {
        let (i, _) = try load(.hiddenAccount)
        #expect(!Presenter.accountRows(i).contains { $0.id == "claude-explicit" })
        #expect(i.hiddenCount == 1)
        var shown = i; shown.settings.showHidden = true
        #expect(Presenter.accountRows(shown).contains { $0.name == "Default (separate login)" })
        #expect(Presenter.statusLine(i).allGood)
    }

    @Test func thirtyServers() throws {
        let (i, _) = try load(.thirtyServers)
        #expect(Presenter.serversList(i).shared.count == 30)
        #expect(Presenter.search(i, "tool-1").count == 10)
        #expect(Presenter.serverRows(i, filter: "tool-1").count == 10)
        #expect(Presenter.statusLine(i).text == "✓ All 4 accounts have the same 30 servers.")
    }

    @Test func noEngineWordsAnywhere() throws {
        for s in DemoScenario.allCases {
            let (i, _) = try load(s)
            let names = i.scan.identities.map(\.displayName) + (i.catalog?.servers.values.map(\.name) ?? [])
            for t in allText(i) {
                #expect(Copy.bannedWord(in: t, ignoring: names) == nil, "\(s): \"\(t)\"")
            }
        }
    }

    @Test func onlySomeRoundTrip() throws {
        let (i, _) = try load(.allSame)
        var c = i.catalog!
        let id = c.serverID(named: "linear")!
        let kept = i.keptInStep
        Deck.setAccounts(id, to: ["work"], catalog: &c)
        var j = i; j.catalog = c
        #expect(Presenter.serverRows(j).first { $0.name == "linear" }?.detail == "Only on work")
        Deck.setAccounts(id, to: ["work", "personal"], catalog: &c)
        j.catalog = c
        #expect(Presenter.serverRows(j).first { $0.name == "linear" }?.detail == "On 2 of 4 accounts")
        Deck.setAccounts(id, to: Set(kept), catalog: &c)
        #expect(Deck.accounts(for: id, catalog: c, slugs: kept).count == kept.count)
        #expect(c.profiles.values.allSatisfy { $0.add.isEmpty && $0.remove.isEmpty })
    }

    @Test func copyHelpers() {
        #expect(Copy.bannedWord(in: "Open Ornetic") == nil)
        #expect(Copy.bannedWord(in: "Fix it") == "fix")
        #expect(Copy.bannedWord(in: "Settings") == nil)
        #expect(Copy.bannedWord(in: "Reset") == nil)
        #expect(Copy.bannedWord(in: "the set of servers") == "set")
        #expect(Copy.scrub("Not in the catalog for this profile") == "Not in the server list for this account")
        #expect(Copy.list(["a", "b", "c", "d"]) == "a, b and 2 more")
        #expect(Copy.count(1, "server") == "1 server")
    }

    @Test func openMenu() {
        var s = AppSettings()
        Presenter.remember("/a", in: &s); Presenter.remember("/b", in: &s); Presenter.remember("/a", in: &s)
        #expect(s.recentFolders == ["/a", "/b"])
        let home = URL(fileURLWithPath: "/h")
        #expect(Presenter.lastFolder(s, home: home, exists: { $0 == "/b" }) == "/b")
        #expect(Presenter.lastFolder(s, home: home, exists: { _ in false }) == "/h")
        #expect(Presenter.openMenuItems(s, home: home, exists: { _ in true }).map(\.title).last == "Choose Folder…")
    }

    // MARK: Sidebar

    @Test func sidebarItems() throws {
        #expect(SidebarItem.page(.servers).rawValue == "page.servers")
        #expect(SidebarItem(rawValue: "account.work") == .account("work"))
        #expect(SidebarItem(rawValue: "page.nope") == nil)
        #expect(SidebarItem(rawValue: "account.") == nil)
        let (i, _) = try load(.allSame)
        let first = i.visible.first!.slug
        #expect(Presenter.launchSelection(i, restored: nil) == .account(first))
        #expect(Presenter.launchSelection(i, restored: "page.skills") == .page(.skills))
        #expect(Presenter.launchSelection(i, restored: "page.tools") == .account(first), "a page the window no longer has")
        #expect(Presenter.validSelection(i, .page(.agents)) == .page(.agents))
        #expect(Presenter.validSelection(i, .account("gone")) == .account(first))
        #expect(Presenter.validSelection(i, nil) == .account(first))
        #expect(Presenter.launchSelection(i, restored: "account.gone") == .account(first))
        var j = i; j.settings.lastAccount = "work"
        #expect(Presenter.launchSelection(j, restored: "page.skills") == .account("work"))
        j.settings.lastAccount = "gone"
        #expect(Presenter.launchSelection(j, restored: "account.personal") == .account("personal"))
    }

    @Test func accountStatuses() throws {
        let (i, _) = try load(.allSame)
        #expect(i.visible.allSatisfy { Presenter.accountStatus(i, slug: $0.slug) == nil })
        let (n, _) = try load(.firstRun)
        #expect(Presenter.attention(n).accounts.isEmpty)
    }

    func def(_ json: String) -> JSONValue { try! JSONValue.parse(json) }

    @Test func serverSummaries() {
        let cases: [(String, String?)] = [
            (#"{"type":"http","url":"https://mcp.linear.app/mcp"}"#, "mcp.linear.app"),
            (#"{"type":"http","url":"https://user:hunter2@mcp.example.com/x?key=abc"}"#, "mcp.example.com"),
            (#"{"type":"http","url":"https://${HOST}/mcp"}"#, nil),
            (#"{"type":"sse","url":"not a url"}"#, nil),
            (#"{"command":"/usr/local/bin/my-server","args":["--token","sk-ant-abcdefghijklmnopqrstuvwxyz0123456789"]}"#, "my-server"),
            (#"{"command":"env","args":["API_KEY=abc","node","server.js"]}"#, nil),
            (#"{"command":"API_KEY=abc node"}"#, nil),
            (#"{"command":"npx","args":["-y","@upstash/context7-mcp@latest"]}"#, "@upstash/context7-mcp@latest"),
            (#"{"command":"npx","args":["-y","--api-key=FictionalOpaqueValueForTests0123456789"]}"#, "npx"),
            (#"{"command":"npx","args":["FictionalOpaqueValueForTests0123456789"]}"#, "npx"),
            (#"{"command":"uvx","args":["mcp-server-git","--repository","/Users/me/secret"]}"#, "mcp-server-git"),
            (#"{"command":"npx","args":["${PKG}"]}"#, "npx"),
            (#"{"command":"docker","args":["run","-e","TOKEN=abc","img"]}"#, "docker"),
        ]
        for (json, want) in cases {
            #expect(Presenter.serverSummary(def(json)) == want, "\(json)")
        }
    }

    @Test func problemWording() {
        #expect(Presenter.serverProblem("stdio servers need a command") == "Enter the command that starts the server.")
        #expect(Presenter.serverProblem("http servers need a url") == "Enter the server's URL.")
        #expect(Presenter.serverProblem("unknown type \"x\"") == "Its type isn't one Claude knows. Use a command or a URL.")
        for w in ["definition must be a JSON object", "sse servers can't have a command", "args must be a list", "env must be an object",
                  "headers must be an object", "two headers differ only in letter case", "something else"] {
            let t = Presenter.serverProblem(w)
            #expect(Copy.bannedWord(in: t) == nil, "\(t)")
            #expect(t.hasSuffix("."))
        }
    }

    @Test func shellWords() throws {
        #expect(try ShellWords.split(#"-y "@scope/pkg" 'a b' c\ d"#) == ["-y", "@scope/pkg", "a b", "c d"])
        #expect(try ShellWords.split("  ") == [])
        #expect(try ShellWords.split("''") == [""])
        #expect(throws: ShellWords.Failure.unclosedQuote) { try ShellWords.split("'oops") }
        for words in [["-y", "@upstash/context7-mcp"], ["a b", "it's", "", "$HOME", "${KEY}", "x=1"]] {
            #expect(try ShellWords.split(ShellWords.join(words)) == words)
        }
        #expect(ShellWords.join(["-y", "@scope/pkg@1.2"]) == "-y @scope/pkg@1.2")
    }
}

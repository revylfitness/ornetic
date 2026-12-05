import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// What the pages say where Codex makes a difference, and that a Mac without Codex reads as it always did.
@Suite @MainActor struct CodexPagesTests {
    func world(_ s: DemoScenario) throws -> DemoScenario.World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-codex-pages-\(s.rawValue)-\(UUID().uuidString.prefix(6))")
        return try DemoScenario.build(s, root: root)
    }
    func input(_ w: DemoScenario.World) -> DeckInput {
        DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)
    }
    func input(_ s: DemoScenario) throws -> DeckInput { input(try world(s)) }
    func id(_ name: String, _ i: DeckInput) throws -> String { try #require(Presenter.serverId(named: name, i)) }

    /// Every sentence the Codex parts of the pages can show for this input.
    func codexText(_ i: DeckInput) -> [String] {
        var t = [Presenter.foundFooter(i)]
        let list = Presenter.serversList(i)
        for s in list.found { t.append(Presenter.foundServerFooter(name: s.name, i)) }
        for s in list.shared + list.found {
            if let n = Presenter.codexKeyNote(name: s.name, id: s.serverId, i) { t.append(n) }
            for r in Presenter.serverAccounts(name: s.name, id: s.serverId, i) { t += [r.openTitle, r.state.detail].compactMap { $0 } }
        }
        if let n = Presenter.allAccountsNote(i) { t.append(n) }
        for tool in [Identity.Tool.claude, .codex] { for shared in [true, false] { t.append(Presenter.newAccountText(tool: tool, useShared: shared)) } }
        for a in i.visible {
            t += Presenter.codexAccountNotes(slug: a.slug, i)
            if a.isCodex, let c = Presenter.keepInStepSwitch(slug: a.slug, i).caption { t.append(c) }
        }
        return t
    }

    // MARK: Wording

    @Test func noSignInAnywhere() throws {
        #expect(Copy.bannedWord(in: "Sign in to linear") == "sign in")
        #expect(Copy.bannedWord(in: "Not signed in") == "signed in")
        #expect(Copy.bannedWord(in: "Needs sign-in") == "sign-in")
        #expect(Copy.bannedWord(in: "Codex overrides it") == "overrides")
        for s in DemoScenario.allCases {
            let i = try input(s)
            let names = i.scan.identities.map(\.displayName) + i.scan.identities.map(\.slug)
                + (Presenter.serversList(i).shared + Presenter.serversList(i).found).map(\.name)
                + SharedFiles.items.flatMap { i.shared.entries[$0] ?? [] }
            for t in pagesText(i) + codexText(i) {
                #expect(Copy.bannedWord(in: t, ignoring: names) == nil, "\(s): \"\(t)\"")
                let l = t.lowercased()
                #expect(!l.contains("sign in") && !l.contains("signed in") && !l.contains("sign-in"), "\(s): \"\(t)\"")
            }
        }
    }

    @Test func foundFooterNamesTheRightApp() throws {
        #expect(Presenter.foundFooter(try input(.onlyOnOne)) == "These were added in Claude. Open one to add it to every account.")
        #expect(Presenter.foundFooter(try input(.codex)) == "These were added in Claude or Codex. Open one to add it to every account.")
    }

    @Test func aServerOnlyCodexCanHaveIsOnlyDescribed() throws {
        let i = try input(.codex)
        #expect(Presenter.serversList(i).found.map(\.name) == ["helper", "node_repl"])
        for name in ["helper", "node_repl"] {
            #expect(Presenter.foundDefinition(name, i) == nil, "\(name) is offered to every account")
            #expect(Presenter.foundServerFooter(name: name, i) == "Only Codex has this server. It stays as it is there.")
            // Its page still says what it is, from Codex's own copy, without its settings.
            let d = try #require(Presenter.serverDetails(name: name, id: nil, i))
            #expect(d.label == "Command" && d.signIn == nil && d.keys.isEmpty)
            #expect(!d.value.contains("CODEX_HOME") && !d.value.contains("/work"))
        }
        func caption(_ name: String) -> String? { Presenter.serverSwitch(name: name, id: nil, slug: "codex", i).caption }
        #expect(caption("node_repl") == "Comes with the ChatGPT app")
        #expect(caption("helper") == "Claude can't choose the folder this server runs in.")
    }

    @Test func loginSaysWhichApps() throws {
        let codex = try input(.codex), claude = try input(.allSame)
        #expect(Presenter.serverDetails(name: "linear", id: try id("linear", codex), codex)?.signIn == "In Claude or Codex")
        #expect(Presenter.serverDetails(name: "linear", id: try id("linear", claude), claude)?.signIn == "In Claude")
        #expect(Presenter.serverDetails(name: "filesystem", id: try id("filesystem", codex), codex)?.signIn == nil)
    }

    @Test func aServerCodexSendsAsWrittenCountsAsOnCodex() throws {
        let i = try input(.codex)
        let posthog = try id("posthog", i)
        let s = Presenter.serverSwitch(name: "posthog", id: posthog, slug: "codex", i)
        #expect(s.control == .none("On in Codex"))
        #expect(s.detail == "Codex sends ${POSTHOG_AUTH_HEADER} as written. It doesn't fill it in.")
        #expect(Presenter.serversList(i).shared.first { $0.name == "posthog" }?.note?.text == "Only on Codex")
        #expect(Presenter.serverRows(i).first { $0.name == "posthog" }?.detail == "Only on Codex")
    }

    // MARK: Questions

    @Test func removeServerNamesCodexAndTheChatGPTApp() throws {
        let i = try input(.codex)
        let linear = Presenter.removeServerConfirmation(name: "linear", id: try id("linear", i), i).message
        #expect(linear.hasPrefix("It's removed from every account, including Codex and the ChatGPT app. It's on 5 accounts"))
        #expect(linear.contains("permission rules like mcp__linear__* stop working there."))
        // Only Codex has notion: nothing about Claude's permission rules.
        let notion = Presenter.removeServerConfirmation(name: "notion", id: try id("notion", i), i).message
        #expect(notion == "It's removed from every account, including Codex and the ChatGPT app. It's on Codex. You can undo this.")
        // Codex doesn't have github: it reads as it always did.
        let github = Presenter.removeServerConfirmation(name: "github", id: try id("github", i), i).message
        #expect(github.hasPrefix("It's removed from every account. It's on 4 accounts"))
        let same = try input(.allSame)
        #expect(Presenter.removeServerConfirmation(name: "linear", id: try id("linear", same), same).message.hasPrefix("It's removed from every account. "))
    }

    @Test func replaceWarnsAboutExtraAddressSettingsByNameOnly() throws {
        let w = try world(.codex)
        let file = w.env.defaultCodexHome.appendingPathComponent("config.toml")
        let text = try String(contentsOf: file, encoding: .utf8)
        let changed = text.replacingOccurrences(of: "url = \"https://mcp.linear.app/mcp\"",
                                                with: "url = \"https://mcp.linear.app/mcp?project_ref=demo-ref-123&read_only=true&token=made-up-value-456\"")
        #expect(changed != text)
        try Data(changed.utf8).write(to: file)
        let i = input(w)
        let m = Presenter.replaceServerConfirmation(name: "linear", slug: "codex", i).message
        // Names only: the values in the address never reach the page.
        #expect(m.hasPrefix("Codex's version has extra settings in its address (project_ref, read_only, token). The shared version doesn't, so replacing it may allow more. "))
        for value in ["demo-ref-123", "made-up-value-456", "true"] { #expect(!m.contains(value)) }
        // Claude's accounts never get the warning.
        #expect(!Presenter.replaceServerConfirmation(name: "linear", slug: "work", i).message.contains("extra settings"))
    }

    // MARK: Notes

    @Test func allAccountsNoteOnlyWhenCodexIsKeptInStep() throws {
        #expect(Presenter.allAccountsNote(try input(.codex)) == "All Accounts includes Codex, which the ChatGPT app also uses.")
        #expect(Presenter.allAccountsNote(try input(.allSame)) == nil)
    }

    @Test func codexAccountNotes() throws {
        let i = try input(.codex)
        #expect(Presenter.codexAccountNotes(slug: "codex", i) == [
            "Also used by the ChatGPT app. Changes to shared servers also change Codex in the ChatGPT app.",
            "Projects can add their own servers in Codex.",
        ])
        #expect(Presenter.codexAccountNotes(slug: "work", i).isEmpty)
        #expect(Presenter.keepInStepSwitch(slug: "codex", i).control == .toggle(true, "Gets shared servers. Its own stay as they are.", false))
    }

    @Test func codexKeyNoteOnlyOnceCodexHasAServerWithAKey() throws {
        let i = try input(.codex)
        for name in ["linear", "search", "posthog", "notion"] {
            #expect(Presenter.codexKeyNote(name: name, id: try id(name, i), i) == nil, "\(name)")
        }
    }

    @Test func newAccountTextPerApp() {
        #expect(Presenter.newAccountText(tool: .codex, useShared: true) == "Includes shared servers, instructions and skills. Log in separately after adding the account.")
        #expect(Presenter.newAccountText(tool: .claude, useShared: true).hasPrefix("Includes shared servers, settings, instructions, skills, agents and commands."))
        #expect(Presenter.newAccountText(tool: .codex, useShared: false) == Presenter.newAccountText(tool: .claude, useShared: false))
    }

    @Test func openSaysWhichApp() throws {
        let i = try input(.codex)
        let rows = Presenter.serverAccounts(name: "linear", id: try id("linear", i), i)
        #expect(rows.map(\.id) == ["default", "api", "personal", "work", "codex"])
        #expect(rows.map(\.openTitle) == ["Open Claude", "Open Claude", "Open Claude", "Open Claude", "Open Codex"])
    }

    // MARK: Keep in step

    /// Saved dates keep whole seconds, so two changes in the same second are told apart by the apply time to the
    /// millisecond. A change to the server list alone has nothing in the journal to go by.
    @Test func changesInTheSameSecondKeepTheirOrder() {
        let second = Date(timeIntervalSince1970: 1_800_000_000)
        var older = ChangePlan(title: "Use all on every account", ops: []), newer = ChangePlan(title: "Stop using shared servers on Codex", ops: [])
        older.appliedAt = second; older.appliedMillis = 1_800_000_000_100
        newer.appliedAt = second; newer.appliedMillis = 1_800_000_000_900
        let journal = [JournalEntry(id: "1", ts: second, planId: older.id, opId: "o", identitySlug: "work", kind: .mcpAdd, name: "linear",
                                    argsMasked: "", inverse: nil, status: .done)]
        #expect(DeckInput.newestFirst([older, newer], journal: journal).map(\.title) == [newer.title, older.title])
        // Plans saved before the apply time was kept still go by the journal.
        older.appliedMillis = nil; newer.appliedMillis = nil
        #expect(DeckInput.newestFirst([newer, older], journal: journal).map(\.title) == [older.title, newer.title])
    }

    @Test func keepServersInStepOffWritesNothingAndUndoes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-codex-pages-model-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let m = AppModel(deps: try Deps.demo(.codex, root: root), actions: RecordedActions(chosenFolder: nil))
        m.loadNow()
        func bytes() throws -> [Data] { try (m.input?.scan.identities ?? []).map { try Data(contentsOf: $0.configFile(home: m.env.home)) } }
        let before = try bytes()
        #expect(m.input?.catalog?.profiles["codex"] != nil)

        await m.keepServersInStep("codex", on: false)
        #expect(m.input?.catalog?.profiles["codex"] == nil)
        #expect(try bytes() == before, "turning off shared servers wrote to a file")
        #expect(Presenter.keepInStepSwitch(slug: "codex", try #require(m.input)).control == .toggle(false, "Keeps only its own servers", false))
        #expect(Presenter.allAccountsNote(try #require(m.input)) == nil)
        let plan = try #require(m.lastUndoable)
        #expect(plan.title == "Stop using shared servers on Codex")

        #expect(await m.undo(plan.id) != nil)
        #expect(m.input?.catalog?.profiles["codex"] != nil)
        #expect(try bytes() == before)
    }
}

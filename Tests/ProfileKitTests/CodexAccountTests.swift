import Foundation
import Security
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// Codex accounts: adding the default Codex once, what it keeps in step, creating and removing Codex homes,
/// and the commands, sessions and Keychain checks per app. Everything runs in a made-up home.
@Suite @MainActor struct CodexAccountTests {
    /// The demo's four Claude accounts plus the made-up default Codex home (`DemoCodex`).
    func model(_ scenario: DemoScenario = .allSame, adopt: Bool = true, chosen: URL? = nil) async throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-codex-test-" + UUID().uuidString)
        let deps = try Deps.demo(scenario, root: root)
        try DemoCodex.write(root: root)
        let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: chosen))
        m.loadNow()
        if adopt { await m.adoptCodexIfNeeded() }
        return m
    }
    func toml(_ m: AppModel) -> URL { m.env.home.appendingPathComponent(".codex/config.toml") }
    func mode(_ u: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1 }
    /// Every account file's sha256 and mode.
    func files(_ m: AppModel) throws -> [String: String] {
        var out: [String: String] = [:]
        for i in m.input?.scan.identities ?? [] {
            let f = i.configFile(home: m.env.home)
            out[f.path] = Hashing.sha256Hex(try Data(contentsOf: f)) + " " + String(mode(f), radix: 8)
        }
        return out
    }
    func desired(_ m: AppModel, _ slug: String) -> [String: DesiredServer] { m.input?.report?.desired[slug] ?? [:] }
    func id(_ m: AppModel, _ name: String) throws -> String { try #require(m.input?.catalog?.serverID(named: name)) }
    func codexServers(_ m: AppModel) -> [String: JSONValue] { m.input?.scan.status("codex")?.config.mcpServers ?? [:] }
    func writeClaude(_ m: AppModel, _ slug: String, _ name: String, _ def: JSONValue) throws {
        let file = try #require(m.identity(slug)).configFile(home: m.env.home)
        var obj = try #require(try JSONValue.parse(Data(contentsOf: file)).objectValue)
        var s = obj["mcpServers"]?.objectValue ?? [:]
        s[name] = def
        obj["mcpServers"] = .object(s)
        try FileOps.atomicWrite(JSONValue.object(obj).canonicalData, to: file)
    }
    func http(_ url: String) -> JSONValue { .object(["type": .string("http"), "url": .string(url)]) }
    func stdio(_ command: String) -> JSONValue { .object(["type": .string("stdio"), "command": .string(command), "args": .array([])]) }

    // MARK: Adoption

    @Test func codexAdoptionRunsWithoutStart() async throws {
        let m = try await model(adopt: false)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        #expect(m.input?.settings.codexAdded == false)
        #expect(m.identity("codex")?.isCodex == true)
        let before = try files(m)
        #expect(before[toml(m).path]?.hasSuffix(" 600") == true)
        let count = m.input?.plans.count ?? 0

        await m.adoptCodexIfNeeded()
        #expect(try files(m) == before, "no account file is written, Codex's included")
        let added = m.input?.plans.filter { $0.title == "Add Codex" } ?? []
        #expect(added.count == 1)
        #expect(m.input?.plans.count == count + 1)
        let plan = try #require(added.first)
        #expect(plan.ops.allSatisfy { $0.kind == .track && $0.identitySlug == "codex" })
        #expect(Set(plan.ops.map(\.name)) == ["linear", "notion"])
        #expect(m.input?.settings.codexAdded == true)
        #expect(AppSettings.load(m.env).codexAdded)
        #expect(m.input?.catalog?.profiles["codex"] != nil)

        // Undo takes it back, and it never runs again.
        #expect(await m.undo(plan.id) != nil)
        #expect(try files(m) == before)
        await m.adoptCodexIfNeeded()
        #expect(m.input?.plans.filter { $0.title == "Add Codex" }.count == 1)
    }

    @Test func adoptionKeepsWhatCodexHasAndLeavesTheRestOff() async throws {
        let m = try await model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let mine = desired(m, "codex")
        #expect(mine["linear"] != nil, "the same as the shared one: on")
        #expect(mine["filesystem"] == nil, "a different version: off, and Codex keeps its own")
        #expect(mine["github"] == nil && mine["context7"] == nil, "Codex doesn't have them: off")
        #expect(mine["notion"]?.unsupported == nil && mine["notion"] != nil, "Codex-only and shareable: on for Codex")
        #expect(mine["posthog"]?.unsupported == CodexWords.sentAsWritten(["POSTHOG_AUTH_HEADER"]), "on for Codex, but never written there")
        #expect(mine["node_repl"] == nil && mine["helper"] == nil)
        let c = try #require(m.input?.catalog)
        let names = Set(c.servers.values.map(\.name))
        #expect(names.isSuperset(of: ["notion", "posthog"]))
        #expect(!names.contains("node_repl") && !names.contains("helper"), "ChatGPT-app and untranslatable servers aren't added")
        #expect(m.input?.report?.rows(for: "codex").first { $0.name == "linear" }?.state == .inSync)
    }

    @Test func codexOnlyServersAreOnCodexOnly() async throws {
        let m = try await model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        for slug in ["default", "work", "personal", "api"] {
            #expect(desired(m, slug)["notion"] == nil, "\(slug) doesn't get notion")
            #expect(desired(m, slug)["posthog"] == nil, "\(slug) doesn't get posthog")
        }
        let c = try #require(m.input?.catalog)
        #expect(Deck.accounts(for: try id(m, "notion"), catalog: c, slugs: m.input?.keptInStep ?? []) == ["codex"])
    }

    @Test func differentVersionIsLeftAloneByMakeSameEverywhere() async throws {
        let m = try await model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let before = try Data(contentsOf: toml(m))
        let fs = try id(m, "filesystem")
        await m.makeSameEverywhere(fs)
        #expect(try Data(contentsOf: toml(m)) == before)
        #expect(desired(m, "codex")["filesystem"] == nil)
    }

    @Test func unsupportedIsNeverOfferedInReview() async throws {
        let m = try await model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let input = try #require(m.input)
        let offered = Deck.reviewItems(scan: input.scan, report: input.report, catalog: input.catalog, settings: input.settings)
        for item in offered where item.slugs.contains("codex") {
            #expect(!["node_repl", "helper", "posthog", "filesystem"].contains(item.name), "\(item.name) is offered for Codex")
        }
        let plan = PlanBuilder.makeAllMatch(scan: input.scan, report: try #require(input.report))
        #expect(!plan.ops.contains { $0.identitySlug == "codex" && ["node_repl", "helper", "posthog"].contains($0.name) })
    }

    @Test func chatGPTAppServerUntouchedByRemoveAndTurnOnForAll() async throws {
        let m = try await model(adopt: false)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        // A shared node_repl (Claude's points at its own program).
        #expect(await m.addServers([("node_repl", stdio("node-repl-old"))], accounts: nil))
        await m.adoptCodexIfNeeded()
        let before = try Data(contentsOf: toml(m))
        let nr = try id(m, "node_repl")
        #expect(desired(m, "codex")["node_repl"] == nil, "off for Codex")
        #expect(Presenter.serverSwitch(name: "node_repl", id: nr, slug: "codex", try #require(m.input)).control != .toggle(false, nil, false))

        #expect(await m.changeServer("node_repl", id: nr, slug: "work", on: false))
        #expect(!Presenter.canTurnOnForAll(name: "node_repl", id: nr, try #require(m.input)).contains("codex"))
        #expect(await m.turnOnForAll("node_repl", id: nr))
        #expect(try Data(contentsOf: toml(m)) == before)

        // Even if the list puts it on Codex, nothing is written there, and removing it leaves Codex's alone.
        var c = try #require(m.input?.catalog)
        Deck.include(nr, slug: "codex", catalog: &c)
        await m.change("On for Codex", catalog: c)
        #expect(try Data(contentsOf: toml(m)) == before)
        #expect(await m.deleteServer(nr))
        #expect(try Data(contentsOf: toml(m)) == before)
        #expect(codexServers(m)["node_repl"] != nil)
        #expect(m.input?.scan.status("work")?.config.mcpServers["node_repl"] == nil)
    }

    @Test func sharedDefinitionPrefersClaude() async throws {
        let m = try await model(adopt: false)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let claude = http("https://notion.claude.example/mcp")
        try writeClaude(m, "work", "notion", claude)
        m.loadNow()
        let input = try #require(m.input)
        let found = try #require(Presenter.foundDefinition("notion", input))
        #expect(found.def == claude)
        #expect(found.has == ["work"])
        #expect(found.differs == ["codex"])
        #expect(Presenter.foundDefinition("node_repl", input) == nil, "the ChatGPT app's own server is never offered")
        #expect(Presenter.foundDefinition("helper", input) == nil, "one Claude can't use is never offered")
    }

    @Test func useAllWorksWithoutASharedList() async throws {
        let m = try await model(.firstRun)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        #expect(m.input?.catalog == nil)
        #expect(m.input?.settings.codexAdded == false, "nothing to add Codex to yet")
        let fsBefore = codexServers(m)["filesystem"]
        #expect(fsBefore != nil)
        await m.useAll()
        let c = try #require(m.input?.catalog)
        #expect(c.profiles["codex"] != nil)
        let names = Set(c.servers.values.map(\.name))
        #expect(!names.contains("node_repl") && !names.contains("helper"))
        let after = try String(contentsOf: toml(m), encoding: .utf8)
        for kept in ["[mcp_servers.node_repl]", "[mcp_servers.helper]", "[mcp_servers.posthog]", "${POSTHOG_AUTH_HEADER}"] {
            #expect(after.contains(kept))
        }
        #expect(codexServers(m)["filesystem"] == fsBefore, "a different version isn't replaced without asking")
        await m.adoptCodexIfNeeded()
        #expect(m.input?.plans.contains { $0.title == "Add Codex" } == false)
        #expect(m.input?.settings.codexAdded == true)
    }

    // MARK: Create, add and remove

    @Test func createMakesAPrivateHomeWithTheSharedSetup() async throws {
        let m = try await model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let claudeBefore = try files(m).filter { !$0.key.hasSuffix("config.toml") }
        #expect(m.newFolder(for: "Side Work", tool: .codex) == "~/.codex_side_work")
        #expect(m.newFolder(for: "Side Work") == "~/.claude_side_work")
        try await m.createAccount(name: "Side Work", tool: .codex)
        let i = try #require(m.input?.scan.identities.first { $0.isCodex && !$0.isDefault })
        #expect(i.slug == "codex-side-work")
        #expect(i.dir.lastPathComponent == ".codex_side_work")
        #expect(mode(i.dir) == 0o700)
        let file = i.dir.appendingPathComponent("config.toml")
        #expect(mode(file) == 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("[mcp_servers.linear]"))
        // With the shared setup: its instructions and a link to each shared skill, like a new Claude account.
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: i.dir.path)) == ["config.toml", "AGENTS.md", "skills"])
        #expect(FileOps.readLink(i.dir.appendingPathComponent("AGENTS.md")) == m.env.defaultFolder.appendingPathComponent("CLAUDE.md").path)
        let shared = m.env.defaultFolder.appendingPathComponent("skills")
        #expect(try FileManager.default.contentsOfDirectory(atPath: i.dir.appendingPathComponent("skills").path).sorted() == ["code-review", "release-notes"])
        for n in ["code-review", "release-notes"] {
            #expect(FileOps.readLink(i.dir.appendingPathComponent("skills/\(n)")) == shared.appendingPathComponent(n).path)
        }
        #expect(CodexSkills.record(m.env, slug: i.slug).on)
        #expect(Registry.load(m.env).entries.first { $0.slug == i.slug }?.tool == .codex)
        #expect(try files(m).filter { !$0.key.hasSuffix("config.toml") } == claudeBefore)

        // Without it: servers only.
        try await m.createAccount(name: "Bare", useShared: false, tool: .codex)
        let bare = try #require(m.input?.scan.identities.first { $0.slug == "codex-bare" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: bare.dir.path) == ["config.toml"])
    }

    @Test func addExistingFolderFindsCodex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-codex-test-" + UUID().uuidString)
        let folder = root.appendingPathComponent("elsewhere/codex-home")
        let m = try await model(chosen: folder)
        defer { try? FileManager.default.removeItem(at: m.env.home); try? FileManager.default.removeItem(at: root) }
        try FileOps.ensureDirectory(folder)
        try Data().write(to: folder.appendingPathComponent("config.toml"))
        #expect(try await m.addExistingFolder())
        let e = try #require(Registry.load(m.env).entries.first { $0.path == folder.standardizedFileURL.path })
        #expect(e.tool == .codex)
        #expect(e.slug == "codex-codex-home" || e.slug.hasPrefix("codex-"))
    }

    @Test func removeRefusesWhileCodexIsOpen() throws {
        let h = try TestHome()
        let dir = h.root.appendingPathComponent(".codex_work")
        let i = Identity(slug: "codex-work", dir: dir, isDefault: false, displayName: "work", tool: .codex)
        let plan = ProfileManager.RemovalPlan(folder: nil, keychainService: i.keychainService, keychainItemExists: false,
                                              runningSessions: 2, sharesFolderWith: [], keychainAccount: i.keychainAccount, tool: .codex)
        #expect(ProfileManager.quitFirst(plan) == "Quit the 2 Codex sessions open in it first.")
        var reg = Registry.load(h.env), cat = Catalog()
        #expect(throws: PDError.self) {
            try ProfileManager.remove(i, plan: plan, deleteLogin: false, env: h.env, registry: &reg, catalog: &cat)
        }
        var one = plan; one.runningSessions = 1; one.tool = .claude
        #expect(ProfileManager.quitFirst(one) == "Quit the 1 Claude Code session open in it first.")
    }

    @Test func removalPlanPicksThisHomesLogin() throws {
        let h = try TestHome()
        let dir = h.root.appendingPathComponent(".codex_work")
        try FileOps.ensureDirectory(dir)
        try Data().write(to: dir.appendingPathComponent("config.toml"))
        var reg = Registry.load(h.env)
        let scan = MachineScan.run(h.env, registry: &reg, probes: Probes(keychainItemExists: { _, _ in true }, sessions: { [] }))
        let i = try #require(scan.identities.first { $0.slug == "codex-work" })
        let plan = ProfileManager.removalPlan(i, scan: scan)
        #expect(plan.keychainService == "Codex Auth")
        #expect(plan.keychainAccount == i.keychainAccount)
        #expect(plan.folder == i.dir)
        #expect(plan.sharesFolderWith.isEmpty)
        #expect(plan.tool == .codex)
    }

    // MARK: Machine

    @Test func keychainProbeUsesAccount() throws {
        let h = try TestHome()
        try FileOps.ensureDirectory(h.env.defaultCodexHome)
        try Data().write(to: h.env.defaultCodexHome.appendingPathComponent("config.toml"))
        let expected = "cli|" + String(Hashing.sha256Hex(FileOps.realPath(h.env.defaultCodexHome)).prefix(16))
        var reg = Registry.load(h.env)
        let yes = MachineScan.run(h.env, registry: &reg, probes: Probes(keychainItemExists: { s, a in s == "Codex Auth" && a == expected }, sessions: { [] }))
        #expect(yes.identity("codex")?.keychainAccount == expected)
        #expect(yes.status("codex")?.keychainItem == true)
        let other = MachineScan.run(h.env, registry: &reg, probes: Probes(keychainItemExists: { s, a in s == "Codex Auth" && a != expected }, sessions: { [] }))
        #expect(other.status("codex")?.keychainItem == false, "another home's login doesn't count")

        let q = KeychainProbe.query(service: "Codex Auth", account: expected)
        #expect(q[kSecAttrAccount as String] as? String == expected)
        #expect(q[kSecReturnData as String] == nil, "attributes only, never the secret")
        #expect(KeychainProbe.query(service: "Claude Code-credentials", account: nil)[kSecAttrAccount as String] == nil)
    }

    @Test func codexLoginNeedReadsOnlyTheProvider() throws {
        let h = try TestHome()
        let home = h.env.defaultCodexHome
        try FileOps.ensureDirectory(home)
        let file = home.appendingPathComponent("config.toml")
        func need(_ text: String) throws -> CodexLoginNeed {
            try Data(text.utf8).write(to: file)
            return CodexLoginNeed.read(home: home)
        }
        #expect(try need("") == .needed)
        #expect(try need("model_provider = \"openai\"\n") == .needed)
        #expect(try need("model_provider = \"ollama\"\n") == .notNeeded)
        #expect(try need("profile = \"fast\"\n") == .unknown)
        #expect(try need("this is not toml = = =") == .needed)
        try? FileManager.default.removeItem(at: file)
        #expect(CodexLoginNeed.read(home: home) == .needed)
    }

    @Test func appServerNeverCountedOpen() {
        #expect(SessionProbe.isAppServer(["codex", "app-server"]))
        #expect(SessionProbe.isAppServer(["/x/codex", "--listen", "stdio", "app-server"]))
        #expect(!SessionProbe.isAppServer(["codex"]))
        #expect(!SessionProbe.isAppServer(["codex", "exec", "hello"]))
        #expect(!SessionProbe.isAppServer(["app-server"]), "only the arguments count, not the program")
        #expect(SessionProbe.isCodexExecutable("/s/1.0/codex", standaloneDir: "/s", command: nil))
        #expect(!SessionProbe.isCodexExecutable("/elsewhere/codex", standaloneDir: "/s", command: "/bin/codex"))
    }

    @Test func codexSessionsMatchByCODEX_HOME() throws {
        let h = try TestHome()
        let def = Identity(slug: "codex", dir: h.env.defaultCodexHome, isDefault: true, displayName: "Codex", tool: .codex)
        let work = Identity(slug: "codex-work", dir: h.root.appendingPathComponent(".codex_work"), isDefault: false, displayName: "work", tool: .codex)
        let unset = ClaudeSession(pid: 1, configDir: nil, bundleID: nil, cwd: nil, tool: .codex, codexHome: nil)
        #expect(unset.matches(def) && !unset.matches(work))
        let explicitDefault = ClaudeSession(pid: 2, configDir: nil, bundleID: nil, cwd: nil, tool: .codex, codexHome: h.env.defaultCodexHome.path)
        #expect(explicitDefault.matches(def))
        let inWork = ClaudeSession(pid: 3, configDir: nil, bundleID: nil, cwd: nil, tool: .codex, codexHome: work.dir.path)
        #expect(inWork.matches(work) && !inWork.matches(def))
        let claude = ClaudeSession(pid: 4, configDir: nil, bundleID: nil, cwd: nil)
        #expect(!claude.matches(def), "a Claude session never counts for Codex")
        #expect(!unset.matches(h.defaultIdentity), "nor a Codex session for Claude")
    }

    @Test func demoNeverFindsRealCodexOrChatGPT() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-codex-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        for s in [DemoScenario.allSame, .realClone, .firstRun] {
            let d = try Deps.demo(s, root: root)
            #expect(d.env.codexPathsAreInside(tmp))
            #expect(d.env.codexSystemConfig.resolvingSymlinksInPath().path.hasPrefix(tmp))
            #expect(d.env.grokSystemConfig.resolvingSymlinksInPath().path.hasPrefix(tmp))
            #expect(d.env.defaultCodexHome.resolvingSymlinksInPath().path.hasPrefix(tmp))
            #expect(d.env.defaultGrokHome.resolvingSymlinksInPath().path.hasPrefix(tmp))
            #expect(d.env.codexCommand == nil && d.env.codexService == nil && d.env.chatGPTApp == nil)
            #expect(d.env.grokCommand == nil && d.env.grokApp == nil)
        }
        let demo = try DemoHome.build(root: root)
        #expect(demo.codexPathsAreInside(tmp))
        var real = PDEnvironment(home: root, appSupport: root)
        real.codexSystemConfig = URL(fileURLWithPath: "/etc/codex/config.toml")
        #expect(!real.codexPathsAreInside(tmp), "the real system file is caught")
        var realGrok = PDEnvironment(home: root, appSupport: root)
        realGrok.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        realGrok.grokSystemConfig = URL(fileURLWithPath: "/etc/grok/config.toml")
        #expect(!realGrok.codexPathsAreInside(tmp), "the real Grok system file is caught")
    }

    @Test func settingsSaveAndLoad() throws {
        let h = try TestHome()
        #expect(AppSettings.load(h.env).codexAdded == false)
        #expect(AppSettings.load(h.env).codexCommands == false)
        var s = AppSettings()
        s.codexAdded = true
        s.codexCommands = true
        try s.save(h.env)
        let back = AppSettings.load(h.env)
        #expect(back.codexAdded && back.codexCommands)
        // A settings file from before Codex reads as "not added yet".
        var old = try #require(try JSONValue.parse(Data(contentsOf: h.env.settingsFile)).objectValue)
        old["codexAdded"] = nil; old["codexCommands"] = nil
        try FileOps.atomicWrite(JSONValue.object(old).canonicalData, to: h.env.settingsFile)
        #expect(AppSettings.load(h.env).codexAdded == false)
    }

    // MARK: Commands

    @Test func codexDefaultCommandIsNotClaudeDefault() throws {
        let h = try TestHome()
        let codex = Identity(slug: "codex", dir: h.env.defaultCodexHome, isDefault: true, displayName: "Codex", tool: .codex)
        #expect(Launcher.shimName(codex) == "codex-default")
        #expect(Launcher.shimName(h.defaultIdentity) == "claude-default")
        let work = Identity(slug: "codex-work", dir: h.root.appendingPathComponent(".codex_work"), isDefault: false, displayName: "work", tool: .codex)
        #expect(Launcher.shimName(work) == "codex-work")
        #expect(Slug.make(forFolder: h.env.defaultCodexHome, home: h.root, isDefault: true, tool: .codex) == "codex")
        #expect(Slug.make(forFolder: work.dir, home: h.root, isDefault: false, tool: .codex) == "codex-work")
        // ~/.codex_default would share the default's command, so it gets another name.
        let clash = Slug.make(forFolder: h.root.appendingPathComponent(".codex_default"), home: h.root, isDefault: false, tool: .codex)
        #expect(clash == "codex-default")
        #expect(Slug.unique(clash, taken: Slug.reserved) == "codex-default-2")
        #expect(Slug.reserved.isSuperset(of: ["default", "codex"]))
        #expect(Launcher.shimText(codex, env: h.env).contains("exec 'codex'"))
        #expect(!Launcher.shimText(codex, env: h.env).contains("claude"))
    }

    @Test func installShimsSkipsCodexWhenSwitchOff() throws {
        let h = try TestHome()
        let codex = Identity(slug: "codex", dir: h.env.defaultCodexHome, isDefault: true, displayName: "Codex", tool: .codex)
        let work = Identity(slug: "codex-work", dir: h.root.appendingPathComponent(".codex_work"), isDefault: false, displayName: "work", tool: .codex)
        let all = [h.defaultIdentity, codex, work]
        func present() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: h.env.localBin.path)) ?? []) }
        _ = try Launcher.installShims(all, env: h.env)
        #expect(present() == ["claude-default"])
        _ = try Launcher.installShims(all, env: h.env, tool: .codex)
        #expect(present() == ["claude-default", "codex-default", "codex-work"])
        _ = Launcher.removeShims(env: h.env, tool: .codex)
        #expect(present() == ["claude-default"], "turning Codex's commands off leaves Claude's")
        // A codex-<x> command Ornetic didn't write is never replaced.
        try Data("#!/bin/sh\n".utf8).write(to: h.env.localBin.appendingPathComponent("codex-work"))
        _ = try Launcher.installShims(all, env: h.env, tool: .codex)
        #expect(try String(contentsOf: h.env.localBin.appendingPathComponent("codex-work"), encoding: .utf8) == "#!/bin/sh\n")
    }

    @Test func codexEnvExportsCODEX_HOME() throws {
        let h = try TestHome()
        let codex = Identity(slug: "codex", dir: h.env.defaultCodexHome, isDefault: true, displayName: "Codex", tool: .codex)
        let work = Identity(slug: "codex-work", dir: h.root.appendingPathComponent(".codex_work"), isDefault: false, displayName: "work", tool: .codex)
        let store = MemorySecretStore()
        let r = EnvHelper.environment(for: work, catalog: nil, store: store)
        #expect(r.exports.map(\.0) == ["CODEX_HOME"])
        #expect(r.exports.first?.1 == work.dir.path)
        let text = EnvHelper.shellText(EnvHelper.environment(for: codex, catalog: nil, store: store), identity: codex)
        #expect(text.contains("unset CODEX_HOME"))
        #expect(!text.contains("CLAUDE_CONFIG_DIR"))
        #expect(!EnvHelper.shellText(r, identity: work).contains("CLAUDE_CONFIG_DIR"))
    }

    // MARK: Kept out of Claude's folder pages

    @Test func codexTakesSharedSkillsAndInstructionsOnly() async throws {
        let m = try await model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let input = try #require(m.input)
        let codexHome = m.env.defaultCodexHome
        let skills = codexHome.appendingPathComponent("skills")
        let shared = m.env.defaultFolder.appendingPathComponent("skills")
        for item in ["agents", "commands", "settings.json"] {
            #expect(!Presenter.folderAccounts(item, input).contains { $0.id == "codex" })
            #expect(Presenter.codexFolderAccounts(item, input).isEmpty)
            let s = Presenter.folderSwitch(item, slug: "codex", input)
            #expect(!s.enabled)
            if case .none(let why) = s.control { #expect(why.hasPrefix("Codex doesn't use the shared")) } else { Issue.record("Codex gets a switch for \(item)") }
        }
        #expect(await m.changeShared("agents", slug: "codex", on: true) == false)
        #expect(m.lastError == "Codex doesn't use the shared agents.")
        #expect(!FileOps.entryExists(codexHome.appendingPathComponent("agents")))

        // Skills: listed for Codex, and a change made after looking is refused.
        #expect(Presenter.codexFolderAccounts("skills", input).map(\.id) == ["codex"])
        let seen = try #require(m.seen("skills", slug: "codex"))
        let extra = shared.appendingPathComponent("triage")
        try FileOps.ensureDirectory(extra)
        try Data("# triage\n".utf8).write(to: extra.appendingPathComponent("SKILL.md"))
        #expect(await m.changeShared("skills", slug: "codex", on: true, seen: seen) == false)
        #expect(m.lastError == AppModel.staleMessage)
        #expect(!FileOps.entryExists(skills))
        try FileManager.default.removeItem(at: extra)

        #expect(await m.changeShared("skills", slug: "codex", on: true))
        for n in ["code-review", "release-notes"] { #expect(FileOps.readLink(skills.appendingPathComponent(n)) == shared.appendingPathComponent(n).path) }
        #expect(m.lastMessage?.contains("Added 2 shared skills.") == true)
        #expect(m.lastMessage?.contains(CodexSkills.reloadNote) == true)
        let after = try #require(m.input)
        let row = try #require(Presenter.codexFolderAccounts("skills", after).first)
        if case .toggle(let on, _, _) = row.state.control { #expect(on) } else { Issue.record("no switch") }

        // Instructions: AGENTS.md links to the shared CLAUDE.md.
        #expect(await m.changeShared("CLAUDE.md", slug: "codex", on: true))
        #expect(FileOps.readLink(codexHome.appendingPathComponent("AGENTS.md")) == m.env.defaultFolder.appendingPathComponent("CLAUDE.md").path)
        #expect(!FileOps.entryExists(codexHome.appendingPathComponent("CLAUDE.md")))

        #expect(await m.changeShared("skills", slug: "codex", on: false))
        #expect(m.lastMessage?.hasSuffix("Removed 2 shared skills.") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: skills.path).isEmpty)
    }
}

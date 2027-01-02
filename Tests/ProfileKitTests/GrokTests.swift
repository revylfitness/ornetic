import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

@Suite("Grok Build Core, Backend, Agents, Intake, Login & Presenter")
struct GrokTests {
    func tempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ornetic-grok-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func env(root: URL) throws -> PDEnvironment {
        var e = PDEnvironment(home: root, appSupport: root.appendingPathComponent("AppSupport"),
                              claudePath: URL(fileURLWithPath: "/usr/bin/true"))
        e.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        e.grokSystemConfig = root.appendingPathComponent("etc/grok/config.toml")
        try e.ensureAppDirs()
        return e
    }

    // MARK: - Discovery & Account Maker

    @Test func discoveryAndDetectedKindDistinguishTools() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let e = try env(root: root)

        let defGrok = root.appendingPathComponent(".grok")
        try FileOps.ensureDirectory(defGrok)
        try Data("[compat.claude]\nmcps = true\n".utf8).write(to: defGrok.appendingPathComponent("config.toml"))

        let workGrok = root.appendingPathComponent(".grok_work")
        try FileOps.ensureDirectory(workGrok)
        try Data("agent_123".utf8).write(to: workGrok.appendingPathComponent("agent_id"))

        let customGrok = root.appendingPathComponent("custom-grok-folder")
        try FileOps.ensureDirectory(customGrok)
        try Data("[marketplace]\n".utf8).write(to: customGrok.appendingPathComponent("config.toml"))

        let customCodex = root.appendingPathComponent("custom-codex-folder")
        try FileOps.ensureDirectory(customCodex)
        try Data("model_provider = \"openai\"\n".utf8).write(to: customCodex.appendingPathComponent("config.toml"))

        let neutralToml = root.appendingPathComponent("neutral-folder")
        try FileOps.ensureDirectory(neutralToml)
        try Data("[mcp_servers.a]\nurl = \"https://a.example/mcp\"\n".utf8).write(to: neutralToml.appendingPathComponent("config.toml"))

        #expect(ProfileScanner.detectedKind(ofFolder: customGrok) == .grok)
        #expect(ProfileScanner.detectedKind(ofFolder: customCodex) == .codex)
        #expect(ProfileScanner.detectedKind(ofFolder: neutralToml) == nil)
        #expect(ProfileScanner.kind(ofFolder: neutralToml, fallback: .grok) == .grok)
        #expect(ProfileScanner.kind(ofFolder: neutralToml, fallback: .claude) == .codex)

        var reg = Registry.load(e)
        let scanned = ProfileScanner.scan(e, registry: &reg)
        let groks = scanned.filter(\.isGrok)
        #expect(groks.map(\.slug).sorted() == ["grok", "grok-work"])
        #expect(groks.first(where: { $0.slug == "grok" })?.displayName == "Grok Build")
        #expect(groks.first(where: { $0.slug == "grok-work" })?.displayName == "work")
    }

    @Test func accountMakerSeedsIsolatedCompatWithoutMutatingExisting() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let e = try env(root: root)
        var reg = Registry.load(e)
        var cat = Catalog()

        let made = try GrokAccountMaker.create(name: "sandbox", env: e, registry: &reg, catalog: &cat, keepInStep: false)
        #expect(made.tool == .grok)
        #expect(made.slug == "grok-sandbox")
        let cfg = made.configFile(home: root)
        let doc = try TOMLDocument(data: Data(contentsOf: cfg))
        let compat = GrokCompat.read(from: doc)
        #expect(!compat.claude.mcps && !compat.claude.skills && !compat.claude.agents && !compat.claude.rules && !compat.claude.hooks)
        #expect(!compat.cursor.mcps && !compat.cursor.skills && !compat.cursor.agents && !compat.cursor.rules && !compat.cursor.hooks)
        #expect(!compat.codex.skills && !compat.codex.hooks)
    }

    // MARK: - GrokServer Translation & Validation

    @Test func serverValidationAndRoundTrip() throws {
        #expect(GrokServer.validName("linear"))
        #expect(GrokServer.validName("my_server-1"))
        #expect(!GrokServer.validName(""))
        #expect(!GrokServer.validName("bad.name"))
        #expect(!GrokServer.validName("bad__double"))
        #expect(!GrokServer.validName("trailing_"))
        #expect(!GrokServer.validName("9startsWithDigit"))

        let http: JSONValue = .object([
            "type": "http",
            "url": "https://mcp.linear.app/mcp",
            "headers": .object(["Authorization": "Bearer ${LINEAR_TOKEN}"]),
            "oauth": .object(["clientId": "cid-1", "scopes": .array(["read", "write"])]),
        ])
        let encoded = try GrokServer.fromClaude(name: "linear", http).get()
        let table = Dictionary(uniqueKeysWithValues: encoded)
        #expect(table["url"]?.stringValue == "https://mcp.linear.app/mcp")
        #expect(table["oauth_client_id"]?.stringValue == "cid-1")
        #expect(table["oauth_scopes"]?.arrayValue?.compactMap(\.stringValue) == ["read", "write"])

        let back = try GrokServer.toClaude(name: "linear", table).get()
        #expect(back["type"]?.stringValue == "http")
        #expect(back["url"]?.stringValue == "https://mcp.linear.app/mcp")
        #expect(back["oauth"]?["clientId"]?.stringValue == "cid-1")

        // SSE preserves type = "sse"
        let sse: JSONValue = .object(["type": "sse", "url": "https://mcp.example/sse"])
        let sseEncoded = Dictionary(uniqueKeysWithValues: try GrokServer.fromClaude(name: "sse_srv", sse).get())
        #expect(sseEncoded["type"]?.stringValue == "sse")
        let sseBack = try GrokServer.toClaude(name: "sse_srv", sseEncoded).get()
        #expect(sseBack["type"]?.stringValue == "sse")

        // Reject unsupported cwd, duplicate header casing, cross-transport, ws
        let withCwd: [String: TOMLValue] = ["command": .string("npx"), "cwd": .string("/tmp")]
        if case .failure(GrokUnsupported.folder) = GrokServer.toClaude(name: "a", withCwd) {} else { Issue.record("Expected .folder rejection") }

        let dupHeaders: [String: TOMLValue] = [
            "url": .string("https://a.example/mcp"),
            "headers": .table(["Authorization": .string("a"), "authorization": .string("b")]),
        ]
        if case .failure = GrokServer.toClaude(name: "a", dupHeaders) {} else { Issue.record("Expected duplicate header rejection") }

        let cross: [String: TOMLValue] = ["type": .string("http"), "command": .string("npx")]
        if case .failure = GrokServer.toClaude(name: "a", cross) {} else { Issue.record("Expected cross-transport rejection") }

        let ws: JSONValue = .object(["type": "ws", "url": "wss://a.example"])
        if case .failure(GrokUnsupported.kind) = GrokServer.fromClaude(name: "a", ws) {} else { Issue.record("Expected ws rejection") }
    }

    // MARK: - GrokBackend Byte Preservation, Canonical Hash Undo & EOF Splice

    @Test func backendUndoSurvivesPluginReserializeAndEOFSplice() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let e = try env(root: root)
        let home = root.appendingPathComponent(".grok")
        try FileOps.ensureDirectory(home, mode: 0o700)
        let cfg = home.appendingPathComponent("config.toml")
        // Deliberately omit trailing newline on original file
        let initial = "[mcp_servers.alpha]\nurl = \"https://alpha.example/mcp\""
        try Data(initial.utf8).write(to: cfg)

        let id = Identity(slug: "grok", dir: home, isDefault: true, displayName: "Grok Build", colorIndex: 0, tool: .grok)
        let recorder = RecordingGrokCheck(result: .passed)
        let oldDef: JSONValue = .object(["type": "http", "url": "https://alpha.example/mcp"])
        let newDef: JSONValue = .object(["type": "http", "url": "https://alpha-v2.example/mcp"])

        var plan = ChangePlan(title: "Update alpha", ops: [
            PlanOp(kind: .mcpReplace, identitySlug: "grok", name: "alpha", newDef: newDef, oldDef: oldDef)
        ])
        let exec = PlanExecutor(env: e, runner: DemoClaude(home: root), identities: [id])
        exec.grokCheck = recorder
        let applyReport = exec.apply(&plan)
        #expect(applyReport.ok)
        #expect(recorder.calls.count == 1 && recorder.calls[0].name == "alpha")

        // Simulate `grok plugin install` re-serializing config.toml (changing quote style + appending [plugins])
        let reserialized = """
        [mcp_servers.alpha]
        url = 'https://alpha-v2.example/mcp'

        [plugins]
        enabled = ["demo"]
        """
        try Data(reserialized.utf8).write(to: cfg)

        // Undo MUST still succeed because GrokBackend.Loaded.hashes() uses TOMLCanonical!
        guard var undoPlan = exec.undoPlan(for: plan) else {
            Issue.record("Expected undoPlan for Grok mcpReplace")
            return
        }
        let undoReport = exec.apply(&undoPlan)
        #expect(undoReport.ok)
        let restored = try String(contentsOf: cfg, encoding: .utf8)
        let parsed = try TOMLDocument(data: Data(restored.utf8))
        #expect(parsed.root["mcp_servers"]?.tableValue?["alpha"]?.tableValue?["url"]?.stringValue == "https://alpha.example/mcp")
        #expect(parsed.root["plugins"]?.tableValue?["enabled"]?.arrayValue?.compactMap(\.stringValue) == ["demo"])
    }

    // MARK: - GrokAgents Frontmatter, Collisions & Recovery

    @Test func grokAgentsFrontmatterCollisionsAndRecovery() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let e = try env(root: root)
        let sharedAgents = root.appendingPathComponent(".claude/agents")
        try FileOps.ensureDirectory(sharedAgents)
        // UTF-8 BOM + CRLF + YAML frontmatter with inline # comment
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data("---\r\nname: my-reviewer # trailing comment\r\n---\r\nBody\r\n".utf8))
            .write(to: sharedAgents.appendingPathComponent("reviewer.md"))
        // Built-in collision (`explore`)
        try Data("---\nname: Explore\n---\nBody\n".utf8).write(to: sharedAgents.appendingPathComponent("custom-explore.md"))
        // Uppercase .MD ignored
        try Data("# Ignored\n".utf8).write(to: sharedAgents.appendingPathComponent("UPPER.MD"))
        // Subdirectory ignored
        try FileOps.ensureDirectory(sharedAgents.appendingPathComponent("nested"))
        try Data("# Nested\n".utf8).write(to: sharedAgents.appendingPathComponent("nested/sub.md"))

        let grokHome = root.appendingPathComponent(".grok")
        try FileOps.ensureDirectory(grokHome.appendingPathComponent("agents"))
        try Data("# Own\n".utf8).write(to: grokHome.appendingPathComponent("agents/own.md"))

        let survey = GrokAgents.survey(e, grokHome: grokHome)
        #expect(survey.free.map(\.file) == ["reviewer.md"])
        #expect(survey.free.first?.name == "my-reviewer")
        #expect(survey.alreadyHas.map(\.file) == ["custom-explore.md"])

        let items = GrokAgents.linkItems(survey.free)
        let linkOut = GrokAgents.run(.linkList, items: items, on: true, env: e, slug: "grok", grokHome: grokHome, entry: "e1")
        #expect(linkOut.stopped == nil && linkOut.changed.count == 1)
        #expect(FileOps.isSymlink(grokHome.appendingPathComponent("agents/reviewer.md")))
        #expect(FileOps.exists(grokHome.appendingPathComponent("agents/own.md")))
        let note = GrokAgents.addedNote(added: 1, leftAlone: 1)
        #expect(Copy.bannedWord(in: note) == nil)

        // Second survey recognizes our own symlink as linked (no self-collision!)
        let surveyAfter = GrokAgents.survey(e, grokHome: grokHome)
        #expect(surveyAfter.linked.map(\.file) == ["reviewer.md"])
        #expect(surveyAfter.free.isEmpty)

        let unlinkOut = GrokAgents.run(.unlinkList, items: items, on: false, env: e, slug: "grok", grokHome: grokHome, entry: "e2")
        #expect(unlinkOut.stopped == nil && unlinkOut.changed.count == 1)
        #expect(!FileOps.entryExists(grokHome.appendingPathComponent("agents/reviewer.md")))
        #expect(FileOps.exists(grokHome.appendingPathComponent("agents/own.md")))
    }

    // MARK: - ServerIntake `grok mcp add` & Reserved Keys

    @Test func serverIntakeParsesGrokMcpAddAndReservesKeys() throws {
        let httpCmd = #"grok mcp add -t http -H "Authorization: Bearer secret-demo-token-123456" linear https://mcp.linear.app/mcp"#
        if case .servers(let items) = ServerIntake.read(httpCmd) {
            #expect(items.count == 1)
            #expect(items[0].name == "linear")
            #expect(items[0].def["url"]?.stringValue == "https://mcp.linear.app/mcp")
            #expect(items[0].def["type"]?.stringValue == "http")
        } else {
            Issue.record("Expected ServerIntake to parse grok mcp add http")
        }

        let stdioCmd = #"grok mcp add -e API_KEY=YOUR_API_KEY mytool -- npx -y @demo/mytool"#
        if case .servers(let items) = ServerIntake.read(stdioCmd) {
            #expect(items.count == 1)
            #expect(items[0].name == "mytool")
            #expect(items[0].def["command"]?.stringValue == "npx")
            #expect(items[0].def["args"]?.arrayValue?.compactMap(\.stringValue) == ["-y", "@demo/mytool"])
        } else {
            Issue.record("Expected ServerIntake to parse grok mcp add stdio")
        }

        #expect(ServerIntake.isReserved("GROK_HOME"))
        #expect(ServerIntake.isReserved("XAI_API_KEY"))
        #expect(ServerIntake.isReserved("CODEX_HOME"))
        #expect(!ServerIntake.isReserved("LINEAR_API_KEY"))
    }

    // MARK: - AccountLoginProbe & Policy / Special Settings

    @Test func grokLoginProbeSpecialSettingsAndNoLogin() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent(".grok")
        try FileOps.ensureDirectory(home)

        // Normal config.toml (compat, ui, cli, model, plugins, mcp_servers) is NOT special.
        let normal = Data("""
        model = "grok-code"
        [compat.claude]
        mcps = false
        [ui]
        theme = "dark"
        [mcp_servers.linear]
        url = "https://mcp.linear.app/mcp"
        """.utf8)
        #expect(AccountLoginProbe.grokNamesSpecial(normal) == false)

        // [endpoints] IS special.
        #expect(AccountLoginProbe.grokNamesSpecial(Data("[endpoints]\napi = \"https://proxy.example\"\n".utf8)) == true)

        // [grok_com_config] with base_url IS special.
        #expect(AccountLoginProbe.grokNamesSpecial(Data("[grok_com_config]\nbase_url = \"https://proxy.example\"\n".utf8)) == true)

        // Logged-out Grok account evaluates to `.noLogin` (never `.cantTell`).
        let e = try env(root: root)
        try normal.write(to: home.appendingPathComponent("config.toml"))
        var reg = Registry.load(e)
        _ = ProfileScanner.scan(e, registry: &reg, save: true)
        let realHome = try FileOps.strictRealPath(home)
        let folderID = try FileOps.directoryIdentity(realHome)
        let ref = AccountRef(slug: "grok", tool: .grok, isDefault: true, recordedPath: home.path, realPath: realHome, folder: folderID)
        var deps = AccountLoginProbe.Dependencies.live(e)
        deps.cli = { (_: Identity.Tool) -> URL? in nil }
        let ev = AccountLoginProbe.evidence(ref, deps)
        #expect(ev.keychain == .notThere)
        #expect(ev.file == .notThere)
        #expect(ev.settings == .plain)
    }

    // MARK: - Shims, Adoption, MenuBar, Status & Copy.banned

    @Test func adoptGrokRespectsKeptSeparateAndShimsWork() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let w = try DemoScenario.build(.grok, root: root)
        let input = DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)

        #expect(Presenter.hasGrok(input))
        #expect(!Presenter.grokAccountNotes(slug: "grok", input).isEmpty)
        for note in Presenter.grokAccountNotes(slug: "grok", input) {
            #expect(Copy.bannedWord(in: note) == nil, "Banned word in grokAccountNotes: \(note)")
        }
        let menu = Presenter.menuBar(input)
        #expect(menu.grokRows.count == 1)
        #expect(menu.grokHeading == "Grok Build")
        for line in menu.allText {
            #expect(Copy.bannedWord(in: line) == nil, "Banned word in menu: \(line)")
        }
        let statusText = StatusCommand.render(input, json: false)
        #expect(statusText.contains("Grok Build"))

        // Shims install/remove for .grok
        let grokID = try #require(input.identity("grok"))
        let created = try Launcher.installShims([grokID], env: w.env, tool: .grok)
        #expect(created.count == 1)
        #expect(Launcher.shimName(grokID) == "grok-default")
        #expect(Launcher.shimState(grokID, env: w.env) == .installed)
        let removed = Launcher.removeShims(env: w.env, tool: .grok)
        #expect(removed.count == 1)

        // EnvHelper exports GROK_HOME for non-default and unsets for default
        let nonDef = Identity(slug: "grok-work", dir: root.appendingPathComponent(".grok_work"),
                              isDefault: false, displayName: "work", colorIndex: 1, tool: .grok)
        let envRes = EnvHelper.environment(for: nonDef, catalog: nil, store: MemorySecretStore([:]))
        #expect(envRes.exports.first(where: { $0.0 == "GROK_HOME" })?.1 == nonDef.dir.path)
        let defText = EnvHelper.shellText(EnvHelper.environment(for: grokID, catalog: nil, store: MemorySecretStore([:])), identity: grokID)
        #expect(defText.contains("unset GROK_HOME"))
    }
}

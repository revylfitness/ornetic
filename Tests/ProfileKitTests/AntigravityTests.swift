import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

@Suite struct AntigravityTests {
    func makeTempHome(_ label: String) throws -> (root: URL, env: PDEnvironment) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pd-antigravity-\(label)-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("AppSupport"), claudePath: URL(fileURLWithPath: "/usr/bin/true"))
        env.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = root.appendingPathComponent("etc/grok/config.toml")
        try env.ensureAppDirs()
        return (root, env)
    }

    @Test func scannerDiscoversDefaultAntigravityConfig() throws {
        let (root, env) = try makeTempHome("discover")
        defer { try? FileManager.default.removeItem(at: root) }

        var reg = Registry()
        let before = ProfileScanner.scan(env, registry: &reg, save: false)
        #expect(!before.contains { $0.isAntigravity })

        try FileManager.default.createDirectory(at: env.defaultAntigravityHome, withIntermediateDirectories: true)
        try Data("{\"mcpServers\":{}}\n".utf8).write(to: env.defaultAntigravityHome.appendingPathComponent("mcp_config.json"))

        let after = ProfileScanner.scan(env, registry: &reg, save: false)
        let agy = try #require(after.first { $0.isAntigravity })
        #expect(agy.slug == "antigravity")
        #expect(agy.displayName == "Antigravity")
        #expect(agy.isDefault)
        #expect(agy.configFile(home: env.home).lastPathComponent == "mcp_config.json")
        #expect(ProfileScanner.kind(ofFolder: env.defaultAntigravityHome) == .antigravity)
    }

    @Test func serverTranslationAndUnsupportedTransports() throws {
        let legacy: JSONValue = .object(["serverUrl": .string("https://mcp.example.com/mcp"), "disabled": .bool(false)])
        let claude = AntigravityServer.toClaude(legacy)
        #expect(claude["type"]?.stringValue == "http")
        #expect(claude["url"]?.stringValue == "https://mcp.example.com/mcp")
        #expect(claude["disabled"] == nil)

        let stdio: JSONValue = .object(["type": .string("stdio"), "command": .string("npx"), "args": .array([.string("-y"), .string("pkg")])])
        let agyStdio = try AntigravityServer.fromClaude(stdio).get()
        #expect(agyStdio["command"]?.stringValue == "npx")
        #expect(agyStdio["type"] == nil)
        #expect(Normalizer.equal(try AntigravityServer.compared(stdio).get(), stdio))

        let sse: JSONValue = .object(["type": .string("sse"), "url": .string("https://example.com/sse")])
        if case .failure(let u) = AntigravityServer.fromClaude(sse) {
            #expect(u.reason.contains("SSE"))
            #expect(Copy.bannedWord(in: u.reason) == nil)
        } else {
            Issue.record("Expected SSE to be rejected for Antigravity")
        }

        let ws: JSONValue = .object(["type": .string("ws"), "url": .string("wss://example.com/mcp")])
        if case .failure(let u) = AntigravityServer.fromClaude(ws) {
            #expect(u.reason.contains("WebSocket"))
            #expect(Copy.bannedWord(in: u.reason) == nil)
        } else {
            Issue.record("Expected WebSocket to be rejected for Antigravity")
        }
    }

    @Test func backendAddReplaceRemoveAndUndoPreservesOtherKeys() throws {
        let (root, env) = try makeTempHome("backend")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: env.defaultAntigravityHome, withIntermediateDirectories: true)
        let cfgURL = env.defaultAntigravityHome.appendingPathComponent("mcp_config.json")
        let initial = """
        {
          "customFlag": true,
          "mcpServers": {
            "existing": {
              "command": "node",
              "args": ["server.js"]
            }
          }
        }
        """
        try Data(initial.utf8).write(to: cfgURL)

        let agy = Identity(slug: "antigravity", dir: env.defaultAntigravityHome, isDefault: true, displayName: "Antigravity", tool: .antigravity)
        let executor = PlanExecutor(env: env, runner: DemoClaude(home: env.home), identities: [agy])

        let linearDef: JSONValue = .object(["type": .string("http"), "url": .string("https://mcp.linear.app/mcp")])
        var addPlan = ChangePlan(title: "Add linear to Antigravity", ops: [
            PlanOp(kind: .mcpAdd, identitySlug: "antigravity", name: "linear", catalogId: "s1", newDef: linearDef)
        ])
        let addReport = executor.apply(&addPlan)
        #expect(addReport.ok)

        let rawAfterAdd = try JSONValue.parse(try Data(contentsOf: cfgURL))
        #expect(rawAfterAdd["customFlag"] == .bool(true))
        #expect(rawAfterAdd["mcpServers"]?["existing"]?["command"]?.stringValue == "node")
        #expect(rawAfterAdd["mcpServers"]?["linear"]?["url"]?.stringValue == "https://mcp.linear.app/mcp")

        // Undo removes linear cleanly and preserves existing + customFlag.
        var undoPlan = try #require(executor.undoPlan(for: addPlan))
        let undoReport = executor.apply(&undoPlan)
        #expect(undoReport.ok)

        let rawAfterUndo = try JSONValue.parse(try Data(contentsOf: cfgURL))
        #expect(rawAfterUndo["customFlag"] == .bool(true))
        #expect(rawAfterUndo["mcpServers"]?["existing"]?["command"]?.stringValue == "node")
        #expect(rawAfterUndo["mcpServers"]?["linear"] == nil)
    }

    @Test func pluginsAndSkillsSurvey() throws {
        let (root, env) = try makeTempHome("plugins-skills")
        defer { try? FileManager.default.removeItem(at: root) }

        let agyDir = env.defaultAntigravityHome
        let sharedSkills = env.defaultFolder.appendingPathComponent("skills")
        try FileManager.default.createDirectory(at: sharedSkills.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedSkills.appendingPathComponent("beta"), withIntermediateDirectories: true)
        try Data("---\nname: alpha\n---\nAlpha\n".utf8).write(to: sharedSkills.appendingPathComponent("alpha/SKILL.md"))
        try Data("---\nname: beta\n---\nBeta\n".utf8).write(to: sharedSkills.appendingPathComponent("beta/SKILL.md"))

        // Antigravity plugin providing `beta` skill and `expo` MCP server.
        let expoPlugin = agyDir.appendingPathComponent("plugins/expo")
        try FileManager.default.createDirectory(at: expoPlugin.appendingPathComponent("skills/beta"), withIntermediateDirectories: true)
        try Data("{\"name\":\"expo\",\"displayName\":\"Expo\",\"version\":\"1.13.9\"}\n".utf8)
            .write(to: expoPlugin.appendingPathComponent("plugin.json"))
        try Data("---\nname: beta\n---\nBeta\n".utf8).write(to: expoPlugin.appendingPathComponent("skills/beta/SKILL.md"))
        try Data("{\"mcpServers\":{\"expo\":{\"url\":\"https://mcp.expo.dev/mcp\"}}}\n".utf8)
            .write(to: expoPlugin.appendingPathComponent("mcp_config.json"))

        let report = AntigravityPlugins.read(folder: agyDir)
        #expect(report.plugins.count == 1)
        #expect(report.plugins[0].displayName == "Expo")
        #expect(report.plugins[0].skillCount == 1)
        #expect(report.plugins[0].mcpServerCount == 1)
        #expect(Copy.bannedWord(in: report.plugins[0].detail) == nil)
        #expect(report.pluginServers.map(\.namespacedName) == ["plugin:expo:expo"])

        let agy = Identity(slug: "antigravity", dir: agyDir, isDefault: true, displayName: "Antigravity", tool: .antigravity)
        #expect(PluginInventory.read(identity: agy).pluginServers.map(\.namespacedName) == ["plugin:expo:expo"])

        // `beta` is already in a plugin, so only `alpha` is free to link.
        let survey = CodexSkills.survey(env, codexHome: agyDir, tool: .antigravity)
        #expect(survey.free.map(\.name) == ["alpha"])
        #expect(survey.alreadyHas.map(\.name) == ["beta"])

        // Link via PlanExecutor and verify symlink creation + undo.
        let executor = PlanExecutor(env: env, runner: DemoClaude(home: env.home), identities: [agy])
        var op = PlanOp(kind: .linkList, identitySlug: "antigravity", name: "skills", argument: "on")
        op.linkItems = CodexSkills.linkItems(survey.free)
        var plan = ChangePlan(title: "Share skills with Antigravity", ops: [op])
        let res = executor.apply(&plan)
        #expect(res.ok)
        #expect(FileOps.isSymlink(agyDir.appendingPathComponent("skills/alpha")))
        #expect(CodexSkills.record(env, slug: "antigravity", tool: .antigravity).on)

        var undo = try #require(executor.undoPlan(for: plan))
        #expect(executor.apply(&undo).ok)
        #expect(!FileOps.entryExists(agyDir.appendingPathComponent("skills/alpha")))
        #expect(!CodexSkills.record(env, slug: "antigravity", tool: .antigravity).on)
    }

    @Test @MainActor func presenterMenuBarAndStatusIncludeAntigravityWithCleanCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-antigravity-ui-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }

        let w = try DemoScenario.build(.codex, root: root)
        let agyDir = w.env.defaultAntigravityHome
        try FileManager.default.createDirectory(at: agyDir.appendingPathComponent("plugins/claude"), withIntermediateDirectories: true)
        try Data("{\"mcpServers\":{\"playwright\":{\"command\":\"npx\",\"args\":[\"-y\",\"@playwright/mcp\"]}}}\n".utf8)
            .write(to: agyDir.appendingPathComponent("mcp_config.json"))
        try Data("{\"name\":\"claude\",\"displayName\":\"Claude Code sync\",\"version\":\"1.0.0\"}\n".utf8)
            .write(to: agyDir.appendingPathComponent("plugins/claude/plugin.json"))
        try Data("{\"mcpServers\":{\"linear\":{\"url\":\"https://mcp.linear.app/mcp\"}}}\n".utf8)
            .write(to: agyDir.appendingPathComponent("plugins/claude/mcp_config.json"))

        let i = DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)
        #expect(Presenter.hasAntigravity(i))
        #expect(Presenter.claudeAccountsHeading(i) == "Claude Code")
        #expect(i.visible.last?.slug == "antigravity")
        #expect(i.antigravityPlugins["antigravity"]?.count == 1)

        // A shared server provided by an Antigravity plugin shows its plugin instead of "Not on Antigravity".
        let linearId = try #require(Presenter.serverId(named: "linear", i))
        let agyLinear = Presenter.serverSwitch(name: "linear", id: linearId, slug: "antigravity", i)
        #expect(agyLinear.caption == "From claude plugin")
        #expect(Presenter.rowNote(name: "linear", id: linearId, i)?.text != "Not on Antigravity")

        let menu = Presenter.menuBar(i)
        #expect(menu.antigravityRows.map(\.id) == ["antigravity"])
        #expect(menu.render().contains("Antigravity"))

        let statusText = StatusCommand.render(i, json: false)
        #expect(statusText.contains("\nAntigravity\n"))

        let names = i.scan.identities.map(\.displayName) + i.scan.identities.map(\.slug)
            + (Presenter.serversList(i).shared + Presenter.serversList(i).found).map(\.name)
            + SharedFiles.items.flatMap { i.shared.entries[$0] ?? [] }
            + (i.antigravityPlugins["antigravity"]?.map(\.displayName) ?? [])
        let copy = menu.allText
            + Presenter.antigravityAccountNotes(slug: "antigravity", i)
            + [Presenter.foundFooter(i), Presenter.newAccountText(tool: .antigravity, useShared: true)]
            + (i.antigravityPlugins["antigravity"]?.map(\.detail) ?? [])
            + Presenter.antigravityFolderAccounts("skills", i).compactMap(\.state.caption)
        for line in copy {
            #expect(Copy.bannedWord(in: line, ignoring: names) == nil, "Banned word in: \(line)")
        }
    }
}

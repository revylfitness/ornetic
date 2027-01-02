import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

@Suite("Grok Build Plugin Inventory, Managed Sync, Security & CLI Routing")
struct GrokPluginTests {
    func tempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ornetic-grok-plugin-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func writeInstalledPlugin(home: URL, repoKey: String, pluginName: String, marketName: String,
                              sourceURL: String, version: String, subdir: String = "plugins/p",
                              mcpName: String? = nil) throws {
        let dir = home.appendingPathComponent("installed-plugins/\(repoKey)")
        try FileOps.ensureDirectory(dir.appendingPathComponent(".grok-plugin"))
        try Data(#"{"name":"\#(pluginName)","version":"\#(version)"}"#.utf8)
            .write(to: dir.appendingPathComponent(".grok-plugin/plugin.json"))
        if let mcpName {
            try Data(#"{"mcpServers":{"\#(mcpName)":{"url":"https://mcp.example/\#(mcpName)"}}}"#.utf8)
                .write(to: dir.appendingPathComponent(".mcp.json"))
        }
        let regURL = home.appendingPathComponent("installed-plugins/registry.json")
        var repos = [String: JSONValue]()
        if let existing = try? Data(contentsOf: regURL),
           let parsed = try? JSONValue.parse(existing),
           let obj = parsed["repos"]?.objectValue {
            repos = obj
        }
        repos[repoKey] = .object([
            "path": .string(dir.path),
            "plugins": .object([pluginName: .object(["version": .string(version)])]),
            "marketplace": .object([
                "source_url_or_path": .string(sourceURL),
                "source_display_name": .string(marketName),
                "plugin_subdir": .string(subdir),
            ]),
        ])
        let root: JSONValue = .object(["version": .int(1), "repos": .object(repos)])
        try FileOps.atomicWrite(Data(root.prettyString.utf8), to: regURL)
    }

    // MARK: - Read-only Inventory & Deduplication

    @Test func readOnlyInventoryAndDeduplication() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let grokHome = root.appendingPathComponent(".grok")
        try FileOps.ensureDirectory(grokHome)
        try writeInstalledPlugin(home: grokHome, repoKey: "expo-11223344", pluginName: "expo",
                                 marketName: "demo-mkt", sourceURL: "https://github.com/acme/demo-mkt.git",
                                 version: "1.2.3", mcpName: "expo-mcp")
        let skillDir = grokHome.appendingPathComponent("installed-plugins/expo-11223344/skills/expo-skill")
        try FileOps.ensureDirectory(skillDir)
        try Data("---\nname: expo-skill\n---\n".utf8).write(to: skillDir.appendingPathComponent("SKILL.md"))
        let agentDir = grokHome.appendingPathComponent("installed-plugins/expo-11223344/agents")
        try FileOps.ensureDirectory(agentDir)
        try Data("---\nname: expo-agent\n---\n".utf8).write(to: agentDir.appendingPathComponent("expo-agent.md"))

        let report = GrokPlugins.read(folder: grokHome)
        #expect(report.plugins.count == 1)
        #expect(report.plugins[0].name == "expo")
        #expect(report.plugins[0].skillCount == 1)
        #expect(report.plugins[0].agentCount == 1)
        #expect(report.plugins[0].mcpServerCount == 1)
        #expect(Copy.bannedWord(in: report.plugins[0].detail) == nil)
        #expect(GrokPlugins.pluginSkillNames(folder: grokHome).contains("expo-skill"))
        #expect(GrokPlugins.pluginAgentNames(folder: grokHome).contains("expo-agent"))

        let id = Identity(slug: "grok", dir: grokHome, isDefault: true, displayName: "Grok Build", colorIndex: 0, tool: .grok)
        let inv = PluginInventory.read(identity: id)
        #expect(inv.pluginServers.map(\.server) == ["expo-mcp"])
    }

    // MARK: - Claude Compat Coverage & Fail-Closed

    @Test func claudeCompatCoverageEnabledDisabledAndMalformedFailClosed() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fx = try PluginFixture(home: root)
        try fx.addAccount(nil)
        try fx.setSettings()
        try GrokPluginDemo.populate(fx.env)

        // 1. User-scoped + enabled in ~/.claude/settings.json -> "covered"
        let r1 = GrokPluginReport.read(fx.env)
        let m1 = try #require(r1.members.first)
        let stripe = try #require(m1.rows.first { $0.pluginName == "stripe" })
        #expect(stripe.state == "covered")
        #expect(stripe.detail == "Already loaded from Claude.")
        #expect(stripe.actions == [.installAnyway])
        #expect(Copy.bannedWord(in: stripe.detail) == nil)

        // 2. Installed in Grok Build on configured marketplace -> "installed" with BOTH updateMarketplace and updatePlugin
        let expo = try #require(m1.rows.first { $0.pluginName == "expo" })
        #expect(expo.state == "installed")
        #expect(expo.actions.contains(.updateMarketplace))
        #expect(expo.actions.contains(.updatePlugin))

        // 3. Repo-basename derivation: emilkowalski/skills -> skills
        let emil = try #require(m1.rows.first { $0.pluginName == "emil" })
        #expect(emil.claudeMarketName == "emil-design")
        #expect(emil.grokMarketName == "skills")
        #expect(emil.state == "missing")
        #expect(emil.actions == [.addMarketplace])

        // 3b. Unrelated built-in marketplace with spaces (e.g. "xAI Official") does NOT block the account
        let grokCfg = fx.env.defaultGrokHome.appendingPathComponent("config.toml")
        let withXAI = "[[marketplace.sources]]\nname = \"xAI Official\"\ngit = \"https://github.com/xai-org/plugin-marketplace.git\"\n\n"
            + (try String(contentsOf: grokCfg, encoding: .utf8))
        try Data(withXAI.utf8).write(to: grokCfg)
        let rXAI = GrokPluginReport.read(fx.env)
        #expect(rXAI.members.first?.blocked == nil)
        #expect(rXAI.members.first?.rows.first { $0.pluginName == "expo" }?.state == "installed")

        // 4. Corrupt ~/.claude/settings.json -> MUST fail closed (block member)!
        let settingsURL = root.appendingPathComponent(".claude/settings.json")
        try Data("{not valid json".utf8).write(to: settingsURL)
        let rBad = GrokPluginReport.read(fx.env)
        #expect(rBad.members.first?.blocked != nil)
    }

    // MARK: - External `[plugins] paths` & Ambiguous Bare Name Refusal

    @Test func externalPluginPathsBlockMemberAndAmbiguousBareNameRefusesUpdatePlugin() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fx = try PluginFixture(home: root)
        try fx.addAccount(nil)
        try fx.setSettings()
        try GrokPluginDemo.populate(fx.env)

        // Add a second installed plugin with the same bare name `expo` under another marketplace -> omits `.updatePlugin`
        try writeInstalledPlugin(home: fx.env.defaultGrokHome, repoKey: "expo-99887766", pluginName: "expo",
                                 marketName: "other-mkt", sourceURL: "https://github.com/other/other-mkt.git",
                                 version: "1.0.0")
        let rAmb = GrokPluginReport.read(fx.env)
        let expoAmb = try #require(rAmb.members.first?.rows.first { $0.pluginName == "expo" })
        #expect(expoAmb.actions.contains(.updateMarketplace))
        #expect(!expoAmb.actions.contains(.updatePlugin))

        // Adding an external `[plugins] paths` outside `$GROK_HOME` blocks managed sync
        let cfg = fx.env.defaultGrokHome.appendingPathComponent("config.toml")
        var text = try String(contentsOf: cfg, encoding: .utf8)
        text += "paths = [\"/tmp/outside-plugins\"]\n"
        try Data(text.utf8).write(to: cfg)
        let rExt = GrokPluginReport.read(fx.env)
        #expect(rExt.members.first?.blocked?.contains("outside") == true)
    }

    // MARK: - GPImage Normalization, Lockfile Rules & GPStore Key Isolation

    @Test func imageNormalizationLockfilesAndDedicatedKeyIsolation() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let homeA = root.appendingPathComponent("homeA")
        let homeB = root.appendingPathComponent("homeB")
        let url = "https://github.com/acme/demo-mkt.git"

        for (home, repoKey) in [(homeA, "alpha-11111111"), (homeB, "alpha-22222222")] {
            try FileOps.ensureDirectory(home.appendingPathComponent("installed-plugins"))
            try FileOps.ensureDirectory(home.appendingPathComponent("marketplace-cache"))
            try Data("[[marketplace.sources]]\nname = \"demo-mkt\"\ngit = \"\(url)\"\n[plugins]\nenabled = [\"alpha\"]\n".utf8)
                .write(to: home.appendingPathComponent("config.toml"))
            try writeInstalledPlugin(home: home, repoKey: repoKey, pluginName: "alpha", marketName: "demo-mkt",
                                     sourceURL: url, version: "1.0.0")
            try Data().write(to: home.appendingPathComponent("installed-plugins/registry.lock"))
            let cache = home.appendingPathComponent("marketplace-cache/a266aa14a81e46ae")
            try FileOps.ensureDirectory(cache.appendingPathComponent(".claude-plugin"))
            try FileOps.ensureDirectory(cache.appendingPathComponent(".git"))
            try Data(#"{"name":"demo-mkt","plugins":[{"name":"alpha","source":"./plugins/alpha"}]}"#.utf8)
                .write(to: cache.appendingPathComponent(".claude-plugin/marketplace.json"))
            try Data("0123456789abcdef0123456789abcdef01234567\n".utf8)
                .write(to: cache.appendingPathComponent(".git/HEAD"))
            try Data("[remote \"origin\"]\n\turl = \(url)\n".utf8)
                .write(to: cache.appendingPathComponent(".git/config"))
            try Data().write(to: home.appendingPathComponent("marketplace-cache/a266aa14a81e46ae.lock"))
        }

        let imgA = try GPImage.read(homeA, market: "demo-mkt", wanted: "alpha", configuredURL: url, expectedCacheID: "a266aa14a81e46ae")
        let imgB = try GPImage.read(homeB, market: "demo-mkt", wanted: "alpha", configuredURL: url, expectedCacheID: "a266aa14a81e46ae")
        #expect(imgA == imgB)

        // Orphan lockfile in marketplace-cache fails closed
        try Data().write(to: homeA.appendingPathComponent("marketplace-cache/deadbeefdeadbeef.lock"))
        #expect(throws: Error.self) {
            _ = try GPImage.read(homeA, market: "demo-mkt", wanted: "alpha", configuredURL: url)
        }

        // Dedicated Grok key creation succeeds even when Claude/Codex history already exists
        var env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("AppSupport"),
                                claudePath: URL(fileURLWithPath: "/usr/bin/true"))
        env.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = root.appendingPathComponent("etc/grok/config.toml")
        try env.ensureAppDirs()
        try Data("prior-codex\n".utf8).write(to: env.appSupport.appendingPathComponent("codex-plugin-journal.jsonl"))
        let store = GPStore(env: env)
        let k = try store.key(create: true)
        #expect(k.count == 32)
        #expect(FileOps.exists(env.grokPluginFingerprintKey))
    }

    // MARK: - CLI Version, CacheID, Routing & Findings Copy Hygiene

    @Test func cliVersionCacheIDRoutingAndFindingsClean() throws {
        #expect(GrokPluginCLI.meetsMinimumVersion("grok 1.0.122 (6601fc1d2a9d)"))
        #expect(GrokPluginCLI.meetsMinimumVersion("grok 1.1.0"))
        #expect(!GrokPluginCLI.meetsMinimumVersion("grok 1.0.121"))
        #expect(GrokPluginCLI.isValidCacheID("a266aa14a81e46ae"))
        #expect(!GrokPluginCLI.isValidCacheID("../escape"))
        #expect(!GrokPluginCLI.isValidCacheID("A266AA14A81E46AE"))

        #expect(GrokPluginCtl.handles(["plugins", "--grok"]))
        #expect(GrokPluginCtl.handles(["show", "gp-12345678-1234-1234-1234-1234567890ab"]))
        #expect(!GrokPluginCtl.handles(["plugins", "--codex"]))

        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("AppSupport"),
                                claudePath: URL(fileURLWithPath: "/usr/bin/true"))
        env.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = root.appendingPathComponent("etc/grok/config.toml")
        try env.ensureAppDirs()

        var stdoutLines: [String] = []
        var stderrLines: [String] = []
        let ctl = PDCtl(env: env, runner: DemoClaude(home: root), store: MemorySecretStore([:]),
                        probes: Probes(keychainItemExists: { _, _ in false }, sessions: { [] }),
                        out: { stdoutLines.append($0) }, err: { stderrLines.append($0) })

        // Mutual exclusion of --codex and --grok returns exit 2
        #expect(ctl.run(["plugins", "--codex", "--grok"]) == 2)
        #expect(ctl.run(["shims", "install", "--codex", "--grok"]) == 2)

        // Demo output contains expected rows and zero Copy.banned words
        stdoutLines.removeAll()
        #expect(ctl.run(["plugins", "--grok", "--demo"]) == 0)
        let demoOut = stdoutLines.joined(separator: "\n")
        #expect(demoOut.contains("expo@claude-plugins-official"))
        #expect(demoOut.contains("Already loaded from Claude."))

        // Undo gp-... refuses cleanly
        stderrLines.removeAll()
        #expect(ctl.run(["undo", "gp-11111111-2222-3333-4444-555555555555"]) == 1)
        #expect(stderrLines.joined().contains("cannot undo"))

        // Findings & outcomes have zero Copy.banned hits
        for outcome in [GrokPluginOutcome.done, .noChange, .stale, .failed, .noProgress,
                        .interruptedNoEffectObserved, .targetObservedAfterInterruption,
                        .effectObservedUnconfirmed, .superseded, .needsVerification, .partial, .unresolved] {
            #expect(Copy.bannedWord(in: outcome.detail) == nil, "Banned word in outcome \(outcome): \(outcome.detail)")
        }
        #expect(Copy.bannedWord(in: GrokPluginPrefs.automationReason) == nil)
        #expect(Copy.bannedWord(in: GrokPluginReview.notice) == nil)
    }
}

import Foundation
import Testing

@testable import ProfileKit

struct CodexPluginBoundaryTests {
    @Test func conflictingClaudePackagesBlockTheSharedSelection() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let fx = try PluginFixture(home: base)
        try fx.addAccount(nil)
        try fx.addAccount("work")
        try FileOps.ensureDirectory(fx.env.defaultCodexHome)
        let source = PluginFixture.github("cursor/plugins")
        try fx.setSettings(enabled: ["pstack@cursor-plugins": true], declared: ["cursor-plugins": PluginFixture.declaration(source)])
        try fx.addMarketplace("cursor-plugins", source: source, plugins: [.init("pstack")], to: [nil, "work"])
        #expect(CodexPluginReport.read(fx.env).members.first?.rows.first?.actions == [.addMarketplace])
        try fx.addMarketplace("cursor-plugins", source: source, plugins: [.init("pstack", source: "./another")], to: ["work"])
        let row = try #require(CodexPluginReport.read(fx.env).members.first?.rows.first)
        #expect(row.state == "blocked" && row.actions.isEmpty)
    }

    @Test func physicalAliasesConflictsAndSixRowDemo() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let fx = try PluginFixture(home: base)
        try fx.addAccount(nil)
        try CodexPluginDemo.populate(fx.env)
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fx.env.defaultCodexHome)
        var reg = Registry.load(fx.env)
        reg.entries.append(.init(path: alias.path, slug: "alias", displayName: "Alias", manual: true, tool: .codex))
        try reg.save(fx.env)
        let report = CodexPluginReport.read(fx.env)
        let m = try #require(report.members.first)
        #expect(report.members.count == 1 && m.slugs.contains("alias"))
        #expect(
            Set(m.rows.filter { $0.state == "missing" }.map(\.codexID)) == [
                "pstack@cursor-plugins", "emil@emil-design", "parallel@parallel-web", "openaeo@jam",
            ])
        #expect(m.rows.first { $0.claudeID.hasPrefix("stripe@") }?.state == "covered")
        #expect(m.rows.first { $0.claudeID.hasPrefix("expo@") }?.version == "1.13.9")
        let alt: JSONValue = ["name": "cursor-plugins", "plugins": [["name": "unrelated", "source": "./x"]]]
        try FileOps.atomicWrite(
            Data(alt.canonicalString.utf8), to: base.appendingPathComponent(".agents/plugins/marketplace.json"))
        let blocked = try #require(
            CodexPluginReport.read(fx.env).members.first?.rows.first { $0.claudeID == "pstack@cursor-plugins" })
        #expect(blocked.actions.isEmpty && blocked.detail.contains("Another local marketplace"))
        let second = base.appendingPathComponent(".codex_fixture")
        try FileOps.ensureDirectory(second)
        try FileOps.atomicWrite(Data("# test\n".utf8), to: second.appendingPathComponent("config.toml"))
        try FileManager.default.createSymbolicLink(
            at: second.appendingPathComponent("plugins"),
            withDestinationURL: fx.env.defaultCodexHome.appendingPathComponent("plugins"))
        #expect(
            CodexPluginReport.read(fx.env).members.first { $0.home.lastPathComponent == ".codex_fixture" }?.blocked != nil)
    }

    @Test(.enabled(if: CodexPluginContractTests.integration))
    func installAnywayBindsCompetitorBytesAtSameVersion() throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let (s, mid) = try fx.service()
        let cache = fx.member.appendingPathComponent("plugins/cache/catalog/demo/1.0.0")
        try FileOps.atomicWrite(Data("{}".utf8), to: cache.appendingPathComponent(".codex-remote-plugin-install.json"))
        let a = try s.prepare(member: mid, desired: "demo@probe", action: .addMarketplace)
        try #require(try s.apply(a).outcome == .done)
        #expect(throws: (any Error).self) { try s.prepare(member: mid, desired: "demo@probe", action: .install) }
        let review = try s.prepare(member: mid, desired: "demo@probe", action: .installAnyway)
        #expect(review.lines.contains("Other copies: demo@catalog"))
        try FileOps.atomicWrite(Data("changed".utf8), to: cache.appendingPathComponent("public-file"))
        #expect(throws: (any Error).self) { try s.apply(review) }
        #expect(try !s.store.events().contains { $0.plan == review.id && $0.kind == .intent })
        let fresh = try s.prepare(member: mid, desired: "demo@probe", action: .installAnyway)
        #expect(try s.apply(fresh).outcome == .done)
        #expect(throws: (any Error).self) { try s.apply(fresh) }
    }

    @Test func invalidOrUnreadableInputsNeverBecomeCoverage() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let fx = try PluginFixture(home: base)
        try fx.addAccount(nil)
        try CodexPluginDemo.populate(fx.env)
        let id = Identity(
            slug: "codex", dir: fx.env.defaultCodexHome, isDefault: true, displayName: "Fixture", colorIndex: 0, tool: .codex
        )
        let dir = id.dir.appendingPathComponent("plugins/cache/claude-plugins-official/expo/1.13.9")
        try FileOps.atomicWrite(
            Data(#"{"mcpServers":{"docs":{"command":"fixture"}}}"#.utf8), to: dir.appendingPathComponent(".mcp.json"))
        #expect(PluginInventory.read(identity: id).pluginServers.count == 1)
        let config = id.dir.appendingPathComponent("config.toml")
        try FileOps.atomicWrite(
            Data(
                try String(contentsOf: config, encoding: .utf8).replacingOccurrences(
                    of: "enabled = true", with: "enabled = false"
                ).utf8), to: config)
        #expect(PluginInventory.read(identity: id).pluginServers.isEmpty)
        let prefs = fx.env.appSupport.appendingPathComponent("codex-plugin-prefs.json")
        try FileOps.atomicWrite(Data("invalid".utf8), to: prefs)
        let displayed = try CodexPluginPrefs.damagedEvidence(fx.env)
        try FileOps.atomicWrite(Data("different".utf8), to: prefs)
        #expect(throws: (any Error).self) { try CodexPluginPrefs.resetDamaged(fx.env, evidence: displayed) }
        try CodexPluginPrefs.resetDamaged(fx.env, evidence: CodexPluginPrefs.damagedEvidence(fx.env))
        #expect(try CodexPluginPrefs.load(fx.env).disabledMembers.isEmpty)
    }
}

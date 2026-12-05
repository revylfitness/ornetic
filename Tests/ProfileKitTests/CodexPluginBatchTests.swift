import Foundation
import Testing

@testable import ProfileKit

struct CodexPluginBatchTests {
    @Test(.enabled(if: CodexPluginContractTests.integration), arguments: [false, true])
    func resumeAfterFirstInstall(serverChanged: Bool) throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let m: JSONValue = [
            "name": "probe", "owner": ["name": "Fixture"],
            "plugins": [["name": "demo", "source": "./pkg"], ["name": "sibling", "source": "./other"]],
        ]
        try FileOps.atomicWrite(
            Data(m.canonicalString.utf8), to: fx.repo.appendingPathComponent(".claude-plugin/marketplace.json"))
        try FileOps.atomicWrite(
            Data(#"{"name":"sibling","version":"1.2.3","description":"Fixture"}"#.utf8),
            to: fx.repo.appendingPathComponent("other/.claude-plugin/plugin.json"))
        try FileOps.atomicWrite(Data("fixture".utf8), to: fx.repo.appendingPathComponent("other/skills/sibling/SKILL.md"))
        try fx.git(["add", "--all"])
        try fx.git(["commit", "-qm", "include second plugin"])
        let (s, member) = try fx.service()
        let claude = try PluginFixture(home: fx.env.home)
        let source = PluginFixture.github("ornetic-fixture/probe")
        try claude.setSettings(
            enabled: ["demo@probe": true, "sibling@probe": true], declared: ["probe": PluginFixture.declaration(source)])
        let add = try s.prepare(member: member, desired: "demo@probe", action: .addMarketplace)
        try #require(try s.apply(add).outcome == .done)
        let rows = try s.prepareInstalls(member: member, desired: ["demo@probe", "sibling@probe"])
        #expect(rows.count == 2)
        let id = rows[1].id
        #expect(throws: (any Error).self) { try s.apply(rows[1]) }
        #expect(try s.apply(rows[0]).outcome == .done)
        if serverChanged {
            let file = fx.member.appendingPathComponent("config.toml")
            let c = try Data(contentsOf: file)
            try FileOps.atomicWrite(c + Data("\n[mcp_servers.extra]\ncommand = \"test\"\n".utf8), to: file)
            #expect(throws: (any Error).self) { try s.pendingReviews(id) }
            #expect(try s.apply(rows[1]).outcome == .stale)
            #expect(try CPConfig(fx.member).plugins["sibling@probe"] == nil)
        } else {
            let pending = try s.pendingReviews(id)
            #expect(pending.map(\.id) == [id])
            try #require(try s.apply(pending[0]).outcome == .done)
            #expect(try s.pendingReviews(id).isEmpty)
        }
        #expect(try s.store.events().filter { $0.kind == .intent && $0.plan == rows[0].id }.count == 1)
    }
}

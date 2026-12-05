import Foundation
import Testing

@testable import ProfileKit

struct CodexPluginRecoveryContractTests {
    @Test(.enabled(if: CodexPluginContractTests.integration), arguments: ["gone", "replaced", "replaced after return"])
    func receiptStaysWithTheReviewedDirectory(_ timing: String) throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        var (s, mid) = try fx.service()
        let add = try s.prepare(member: mid, desired: "demo@probe", action: .addMarketplace)
        try #require(try s.apply(add).outcome == .done)
        let plan = try s.prepare(member: mid, desired: "demo@probe", action: .install)
        let home = fx.member, old = fx.root.appendingPathComponent("previous-member")
        let changeFolder: @Sendable () throws -> Void = {
            try FileManager.default.moveItem(at: home, to: old)
            if timing != "gone" { try FileManager.default.copyItem(at: old, to: home) }
        }
        let result: CodexPluginReceipt
        if timing == "replaced after return" {
            s.fixtureAfterReturn = changeFolder
            result = try s.apply(plan)
        } else {
            try s.store.append(.init(kind: .intent, plan: plan.id, member: mid, market: "probe"))
            try changeFolder()
            try FileManager.default.removeItem(at: try fx.runner().binary)
            #expect(CodexPluginReport.read(fx.env).unavailablePendingMembers == [mid])
            result = try #require(try s.recover().first)
        }
        #expect(result.id == plan.id && result.member == mid)
        #expect(result.outcome == (timing == "gone" ? .unresolved : .partial))
        #expect(result.accountIssue == (timing == "gone" ? .unavailable : .changed))
        #expect(result.observations == ["demo@probe": "not verified"])
        #expect(try s.recover().isEmpty)
        let report = CodexPluginReport.read(fx.env)
        #expect(report.unavailablePendingMembers.isEmpty && report.unavailableIncidents == [result])
        #expect(try s.incidents(member: mid) == [result])
        if timing == "gone" {
            #expect(report.members.isEmpty && !FileOps.entryExists(home))
        } else {
            let replacement = try #require(report.members.first)
            #expect(replacement.id != mid && replacement.incidents.isEmpty && replacement.receipts.isEmpty)
            #expect(try CPFiles.tree(home) == CPFiles.tree(old))
        }
    }

    @Test(.enabled(if: CodexPluginContractTests.integration), arguments: ["return", "interruption", "partial"])
    func changedBetweenCommandAndReadback(_ timing: String) throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        func release(_ core: String, _ side: String) throws {
            let market: JSONValue = [
                "name": "probe", "owner": ["name": "Fixture"],
                "plugins": [["name": "demo", "source": "./pkg"], ["name": "side", "source": "./sibling"]],
            ]
            try FileOps.atomicWrite(
                Data(market.canonicalString.utf8), to: fx.repo.appendingPathComponent(".claude-plugin/marketplace.json"))
            for (n, dir, v) in [("demo", "pkg", core), ("side", "sibling", side)] {
                let m: JSONValue = ["name": .string(n), "version": .string(v), "description": "Fixture"]
                try FileOps.atomicWrite(
                    Data(m.canonicalString.utf8), to: fx.repo.appendingPathComponent(dir + "/.claude-plugin/plugin.json"))
                try FileOps.atomicWrite(Data(v.utf8), to: fx.repo.appendingPathComponent(dir + "/skills/check/SKILL.md"))
            }
            try fx.git(["add", "--all"])
            try fx.git(["commit", "-qm", core + "-" + side])
        }
        try release("1.0.0", "1.0.0")
        var (s, mid) = try fx.service()
        let reg = try s.prepare(member: mid, desired: "demo@probe", action: .addMarketplace)
        try #require(try s.apply(reg).outcome == .done)
        let install = try s.prepare(member: mid, desired: "demo@probe", action: .install)
        try #require(try s.apply(install).outcome == .done)
        let native = try fx.runner()
        let remote = try CPRemote(fx.url)
        let member = fx.member
        let origins = [fx.url: fx.repo]
        let side = CodexPluginCLI.Operation(action: .install, market: "probe", plugin: "side", remote: remote)
        try #require(try native.mutation(side, home: member, mirrors: origins, shadow: false).ok)
        let conf = member.appendingPathComponent("config.toml")
        let v = try String(contentsOf: conf, encoding: .utf8)
        try FileOps.atomicWrite(
            Data(
                v.replacingOccurrences(
                    of: "[plugins.\"side@probe\"]\nenabled = true", with: "[plugins.\"side@probe\"]\nenabled = false"
                ).utf8), to: conf)
        let a = try #require(try CodexPluginReport.installedDir(member, id: PluginID("side@probe")!))
        let copy = fx.stage.appendingPathComponent("old-side")
        try FileManager.default.copyItem(at: a, to: copy)
        try release("2.0.0", "2.0.0")
        let b = try s.prepare(member: mid, desired: "demo@probe", action: .updateMarketplace)
        #expect(b.lines.contains { $0.contains("side@probe") && $0.contains("stays off") && $0.contains("Codex only") })
        try release("3.0.0", "1.0.0")
        let c = try s.prepare(member: mid, desired: "demo@probe", action: .updateMarketplace)
        let op = CodexPluginCLI.Operation(action: .updateMarketplace, market: "probe", plugin: "demo", remote: remote)
        if timing == "interruption" {
            // The durable intent exists but no command response was recorded.
            try s.store.append(.init(kind: .intent, plan: b.id, member: mid, market: "probe"))
            try #require(try native.mutation(op, home: member, mirrors: origins, shadow: false).ok)
            try FileManager.default.removeItem(at: native.binary)
            let result = try s.recover()
            #expect(result.map(\.outcome) == [.superseded])
            #expect(try s.recover().isEmpty)
        } else {
            if timing == "return" {
                s.fixtureAfterReturn = {
                    let nativeResult = try native.mutation(op, home: member, mirrors: origins, shadow: false)
                    try cpRequire(nativeResult.ok, "Independent fixture refresh failed.")
                }
            } else {
                s.fixtureAfterReturn = {
                    // The ordinary CLI partial is exercised independently by codex-plugin-contract.py.
                    // Here force its exact on-disk shape at a deterministic point in this runner.
                    let parent = a.deletingLastPathComponent()
                    let newer = parent.appendingPathComponent("2.0.0")
                    try FileManager.default.removeItem(at: newer)
                    try FileManager.default.copyItem(at: copy, to: a)
                }
            }
            let observed = try s.apply(b)
            #expect(observed.outcome == (timing == "return" ? .superseded : .partial))
            #expect(observed.observations["side@probe"]?.hasPrefix("off · 1.0.0") == true)
            if timing == "partial" {
                try #require(try native.mutation(op, home: member, mirrors: origins, shadow: false).ok)
                #expect(try s.incidents(member: mid).map(\.id) == [b.id])
                #expect(throws: (any Error).self) { try s.apply(c) }
            } else {
                #expect(try s.incidents(member: mid).isEmpty)
            }
            #expect(try s.recover().isEmpty)
        }
    }

    @Test(.enabled(if: CodexPluginContractTests.integration))
    func staleOrDamagedInputsNeverSpawn() throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let (s, mid) = try fx.service()
        let a = try s.prepare(member: mid, desired: "demo@probe", action: .addMarketplace)
        let cli = try s.launcher(a.id)
        let paths = try s.mirrorPaths(a.plan, cli)
        try FileManager.default.removeItem(at: try #require(paths.values.first))
        let before = try CPFiles.tree(fx.member)
        #expect(throws: (any Error).self) { try s.apply(a) }
        #expect(try s.store.events().isEmpty)
        #expect(try CPFiles.tree(fx.member) == before)
        let fresh = try s.prepare(member: mid, desired: "demo@probe", action: .addMarketplace)
        try FileOps.atomicWrite(Data("model = \"other\"\n".utf8), to: fx.member.appendingPathComponent("config.toml"))
        #expect(try s.apply(fresh).outcome == .stale)
        #expect(try !s.store.events().contains { $0.kind == .intent })
        #expect(try s.incidents(member: mid).isEmpty)
    }
}

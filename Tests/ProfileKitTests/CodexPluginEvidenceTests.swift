import Foundation
import Testing

@testable import ProfileKit

struct CodexPluginEvidenceTests {
    func image(_ head: String, core: String, off: String) -> CPImage {
        .init(
            head: head, checkout: head, sources: [:],
            files: [
                "main@market": .init(on: true, version: core, digest: core),
                "off@market": .init(on: false, version: off, digest: off),
            ])
    }
    @Test func evidenceAfterReturnAndInterruption() {
        let a = CPEvidence(config: "settings", image: image("A", core: "1", off: "1"))
        let b = CPEvidence(config: a.config, image: image("B", core: "2", off: "2"))
        let mixed = CPEvidence(config: a.config, image: image("B", core: "2", off: "1"))
        let c = CPEvidence(config: a.config, image: image("C", core: "3", off: "1"))
        for interruption in [true, false] {
            let response = interruption ? nil : "ok"
            func outcome(_ seen: CPEvidence, _ independent: CPImage? = nil, ref: String? = nil) -> CodexPluginOutcome {
                CPClassify.outcome(
                    before: a, target: b, observed: seen, response: response, interrupted: interruption, ref: ref,
                    coherent: independent)
            }
            #expect(outcome(mixed) == .partial)
            #expect(outcome(c, c.image) == .superseded)
            #expect(outcome(c) == .needsVerification)
            #expect(outcome(c, c.image, ref: String(repeating: "a", count: 40)) == .partial)
            #expect(outcome(.init(config: "trust changed", image: b.image)) == .partial)
            #expect(outcome(b) == (interruption ? .targetObservedAfterInterruption : .done))
            #expect(outcome(a) == (interruption ? .interruptedNoEffectObserved : .noProgress))
        }
        #expect(
            CPClassify.outcome(before: a, target: b, observed: b, response: "wrong", interrupted: false, ref: nil)
                == .partial)
        #expect(
            CPClassify.outcome(before: a, target: b, observed: b, response: "unknown", interrupted: false, ref: nil)
                == .effectObservedUnconfirmed)
    }

    @Test func acknowledgmentBindsMemberIDsAndEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("support"))
        let s = CodexPluginService(env: env)
        _ = try s.store.key(create: true)
        func incident(_ member: String) throws -> CodexPluginReceipt {
            let id = "cp-" + UUID().uuidString.lowercased()
            let r = CodexPluginReceipt(
                id: id, member: member, market: "m", at: Date(), outcome: .partial, observations: ["x@m": "off · 1"])
            try s.store.append(.init(kind: .result, plan: id, member: member, market: "m", receipt: r))
            return r
        }
        let x = try incident("one")
        let y = try incident("one")
        let other = try incident("two")
        let displayed = try s.incidents(member: "one")
        #expect(displayed == [x, y])
        let z = try incident("one")
        let altered = CodexPluginReceipt(
            id: x.id, member: x.member, market: x.market, at: x.at, outcome: x.outcome, observations: [:])
        #expect(throws: (any Error).self) { try s.acknowledge(member: "one", displayed: [altered]) }
        #expect(throws: (any Error).self) { try s.acknowledge(member: "two", displayed: [x]) }
        try s.acknowledge(member: "one", displayed: [x])
        #expect(try s.incidents(member: "one") == [y, z])
        #expect(try s.incidents(member: "two") == [other])
        #expect(!FileOps.entryExists(env.pluginJournalFile))
        try FileOps.appendLine(Data("not a receipt".utf8), to: s.store.journal)
        #expect(throws: (any Error).self) { try s.store.gate(member: "another", market: "m") }
    }

    @Test func completeJournalLinesCannotEraseAnIncident() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CPStore(env: .init(home: root, appSupport: root.appendingPathComponent("support")))
        _ = try store.key(create: true)
        let plan = "cp-" + UUID().uuidString.lowercased()
        let receipt = CodexPluginReceipt(id: plan, member: "one", market: "m", at: Date(), outcome: .partial, observations: [:])
        try store.append(.init(kind: .intent, plan: plan, member: "one", market: "m"))
        try store.append(.init(kind: .response, plan: plan, member: "one", market: "m", response: "wrong"))
        try store.append(.init(kind: .result, plan: plan, member: "one", market: "m", receipt: receipt))
        let full = try CPFiles.data(store.journal)
        func removeLastLines(_ count: Int) throws {
            let kept = try CPFiles.data(store.journal).split(separator: 10).dropLast(count).reduce(into: Data()) {
                $0.append(contentsOf: $1)
                $0.append(10)
            }
            try FileOps.atomicWrite(kept, to: store.journal)
        }
        // This also models a crash after persisting the write-ahead tip but before appending its line.
        try removeLastLines(1)
        #expect(try CPStore.activeIncidents(store.events(), member: "one") == [receipt])
        #expect(throws: (any Error).self) { try store.gate(member: "one", market: "m") }
        let later = CPEvent(kind: .intent, plan: "next", member: "two", market: "m")
        try store.append(later)
        #expect(try CPFiles.data(store.journal).starts(with: full))
        // The tip cannot bridge a larger gap. All members' writers stop.
        try removeLastLines(2)
        #expect(throws: (any Error).self) { try store.gate(member: "three", market: "m") }
        #expect(throws: (any Error).self) { try store.append(later) }
    }

    @Test func passiveCLIRequiresNoProcessAndRejectsPipedConsent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fx = try PluginFixture(home: dir)
        try fx.addAccount(nil)
        try FileOps.ensureDirectory(fx.env.defaultCodexHome)
        let source = PluginFixture.github("emilkowalski/skills")
        try fx.setSettings(enabled: ["emil@emil": true], declared: ["emil": PluginFixture.declaration(source)])
        try fx.addMarketplace("emil", source: source, plugins: [.init("emil", version: nil)], to: [nil])
        let marker = dir.appendingPathComponent("spawned")
        var env = fx.env
        env.codexCommand = dir.appendingPathComponent("must-not-run")
        try FileOps.atomicWrite(
            Data(("#!/bin/sh\necho no > '" + marker.path + "'\n").utf8), to: env.codexCommand!, mode: 0o700)
        let prefs = env.appSupport.appendingPathComponent("codex-plugin-prefs.json")
        try FileOps.atomicWrite(
            Data(#"{"version":1,"autoInstall":true,"autoUpdate":true,"disabledMembers":[],"follows":{},"skips":{}}"#.utf8),
            to: prefs)
        var log = ""
        let ctl = CodexPluginCtl(env: env, out: { log += $0 }, err: { log += $0 }, read: { "YES" })
        let before = try CPFiles.tree(env.defaultCodexHome)
        #expect(ctl.run(["plugins", "--codex", "--json"]) == 0)
        let json = try JSONValue.parse(log)
        #expect(json["autoUpdateConfigured"]?.boolValue == true && json["autoUpdateAvailable"]?.boolValue == false)
        #expect(json["members"]?.arrayValue?.first?["rows"]?.arrayValue?.first?["state"]?.stringValue == "missing")
        #expect(ctl.run(["plan", "plugins", "--codex", "--save"]) == 2)
        #expect(ctl.run(["apply", "cp-" + UUID().uuidString.lowercased(), "--yes"]) == 1)
        #expect(!FileOps.entryExists(marker))
        #expect(!FileOps.entryExists(CPStore(env: env).plans))
        #expect(try CPFiles.tree(env.defaultCodexHome) == before)
    }
}

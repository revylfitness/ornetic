import Foundation
import Testing
@testable import ProfileKit

/// Runs the real `claude` binary, only ever against a throwaway HOME and CLAUDE_CONFIG_DIRs.
/// Opt in with PD_INTEGRATION=1 (scripts/test.sh --integration).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PD_INTEGRATION"] == "1"), .serialized)
struct IntegrationTests {
    func realEnv() throws -> (TestHome, PDEnvironment, ClaudeCLI) {
        let h = try TestHome()
        let found = try #require(ClaudeLocator.locate(home: URL(fileURLWithPath: NSHomeDirectory())), "claude not found")
        var env = h.env
        env.claudePath = found.claude
        env.childPATH = found.path
        // Every target lives under the temp root; the default target's HOME is the temp root too.
        #expect(env.home.path.hasPrefix(FileManager.default.temporaryDirectory.path) || env.home.path.contains("/pd-test-"))
        return (h, env, ClaudeCLI(env: env))
    }

    @Test func canonicalFormMatchesWhatClaudeStores() throws {
        let (_, env, cli) = try realEnv()
        let canon = Canonicalizer(runner: cli, env: env)
        let out = canon.canonicalize([.stdio("npx", args: ["-y", "pkg"], env: ["K": "${K}"]), .http("https://example.com/mcp", headers: ["Authorization": "Bearer ${T}"]), ["type": "stdio"]])
        let stdio = try out[0].get()
        #expect(stdio["command"] == "npx")
        #expect(stdio["env"]?["K"] == "${K}")
        let http = try out[1].get()
        #expect(http["url"] == "https://example.com/mcp")
        if case .success = out[2] { Issue.record("claude accepted a definition with no command") }
    }

    @Test func applyAndUndoAgainstRealCLI() throws {
        let (h, env, cli) = try realEnv()
        let p = try h.makeProfile("itest", servers: ["keep": .stdio("echo", args: ["keep"])])
        let ex = PlanExecutor(env: env, runner: cli, identities: [p])
        let def: JSONValue = .stdio("echo", args: ["hi"], env: ["TOKEN": "${PD_ITEST_TOKEN}"])
        var plan = ChangePlan(title: "itest", ops: [
            PlanOp(kind: .mcpAdd, identitySlug: p.slug, name: "added", catalogId: "c1", newDef: def),
            PlanOp(kind: .mcpReplace, identitySlug: p.slug, name: "keep", catalogId: "c2", newDef: .stdio("echo", args: ["changed"]), oldDef: .stdio("echo", args: ["keep"])),
        ])
        let r = ex.apply(&plan)
        #expect(r.ok, "\(r.failures)")
        #expect(h.servers(p)["added"] != nil)
        #expect(h.servers(p)["keep"]?["args"] == ["changed"])
        // Account data and other keys survive.
        var undo = try #require(ex.undoPlan(for: plan))
        let u = ex.apply(&undo)
        #expect(u.ok, "\(u.failures)")
        #expect(h.servers(p)["added"] == nil)
        #expect(h.servers(p)["keep"]?["args"] == ["keep"])
    }

    @Test func defaultTargetUsesTempHome() throws {
        let (h, env, cli) = try realEnv()
        let d = try h.makeProfile(nil)
        let ex = PlanExecutor(env: env, runner: cli, identities: [d])
        var plan = ChangePlan(title: "itest", ops: [PlanOp(kind: .mcpAdd, identitySlug: "default", name: "pd-itest", catalogId: "c", newDef: .stdio("echo"))])
        let r = ex.apply(&plan)
        #expect(r.ok, "\(r.failures)")
        #expect(h.servers(d)["pd-itest"] != nil)
        // The real ~/.claude.json was not touched.
        let real = ClaudeConfig.read(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude.json"))
        #expect(real.mcpServers["pd-itest"] == nil)
    }

    @Test func refusesToCreateMissingConfig() throws {
        let (h, _, cli) = try realEnv()
        let ghost = h.root.appendingPathComponent(".claude_ghost")
        #expect(throws: PDError.self) { try cli.run(["mcp", "add-json", "x", "{\"command\":\"echo\"}", "-s", "user"], target: .dir(ghost)) }
        #expect(!FileManager.default.fileExists(atPath: ghost.path))
    }
}

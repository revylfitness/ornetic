import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// `pdctl remove-server` with a Codex account: what it lists, and that Codex's file loses only that server's table.
@Suite @MainActor struct RemoveServerCommandTests {
    let codex = CodexAccountTests()

    func run(_ m: AppModel, _ args: [String]) async -> (code: Int32, out: [String], err: [String]) {
        var out: [String] = [], err: [String] = []
        let code = await RemoveServerCommand.run(args, model: m, out: { out.append($0) }, err: { err.append($0) })
        return (code, out, err)
    }

    func text(_ u: URL) throws -> String { String(decoding: try Data(contentsOf: u), as: UTF8.self) }

    @Test func aSharedServerComesOffCodexToo() async throws {
        let m = try await codex.model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let toml = codex.toml(m)
        let before = try text(toml)

        let preview = await run(m, ["linear"])
        #expect(preview.code == 0)
        #expect(preview.out.first == "Delete linear:")
        #expect(preview.out.contains("  • remove it from Codex"))
        #expect(preview.out.contains("  • remove it from Default"))
        #expect(preview.out.last == "\nNothing changed. Add --yes to do it.")
        #expect(try text(toml) == before)

        let r = await run(m, ["linear", "--yes"])
        #expect(r.code == 0, "\(r.err)")
        let after = try text(toml)
        #expect(codex.codexServers(m)["linear"] == nil)
        #expect(Set(codex.codexServers(m).keys) == ["filesystem", "node_repl", "posthog", "notion", "helper"])
        // Only lines of linear's own table went; nothing was added or moved.
        let was = before.components(separatedBy: "\n"), now = after.components(separatedBy: "\n")
        let diff = now.difference(from: was)
        #expect(diff.insertions.isEmpty)
        var linear: Set<String> = []
        var inLinear = false
        for l in was {
            if l.hasPrefix("[") { inLinear = l.hasPrefix("[mcp_servers.linear") }
            if inLinear { linear.insert(l) }
        }
        for case .remove(_, let line, _) in diff.removals { #expect(line.isEmpty || linear.contains(line), "removed \(line)") }
        #expect(!diff.removals.isEmpty)
    }

    @Test func aCodexOnlyServerListsOnlyCodex() async throws {
        let m = try await codex.model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let claudeFiles = try codex.files(m).filter { !$0.key.hasSuffix("config.toml") }

        let r = await run(m, ["notion", "--yes"])
        #expect(r.code == 0, "\(r.err)")
        let removes = r.out.filter { $0.hasPrefix("  • remove it from") }
        #expect(removes == ["  • remove it from Codex"])
        #expect(codex.codexServers(m)["notion"] == nil)
        #expect(try codex.files(m).filter { !$0.key.hasSuffix("config.toml") } == claudeFiles)
    }

    @Test func theChatGPTAppsServerStaysOnCodex() async throws {
        let m = try await codex.model(adopt: false)
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        #expect(await m.addServers([("node_repl", codex.stdio("node-repl-old"))], accounts: nil))
        await m.adoptCodexIfNeeded()
        let toml = codex.toml(m)
        let before = try Data(contentsOf: toml)

        let r = await run(m, ["node_repl", "--yes"])
        #expect(r.code == 0, "\(r.err)")
        #expect(!r.out.contains { $0.contains("Codex") })
        #expect(try Data(contentsOf: toml) == before)
        #expect(codex.codexServers(m)["node_repl"] != nil)
    }

    @Test func aRenamedCodexAccountIsNamedAsCodexs() async throws {
        let m = try await codex.model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        await m.rename("codex", to: "home", color: nil)
        let r = await run(m, ["linear"])
        #expect(r.out.contains("  • remove it from home (Codex)"))
        #expect(RemoveServerCommand.accountName("work", m.input) == m.input?.name("work"))
    }

    @Test func anUnknownServerChangesNothing() async throws {
        let m = try await codex.model()
        defer { try? FileManager.default.removeItem(at: m.env.home) }
        let before = try codex.files(m)
        let r = await run(m, ["nope", "--yes"])
        #expect(r.code == 1)
        #expect(r.err == ["nope isn't in the server list."])
        #expect(try codex.files(m) == before)
        #expect(await run(m, ["--yes"]).code == 2)
    }
}

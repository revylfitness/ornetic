import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// `pdctl status`: Codex accounts are listed apart from Claude's, as in the app, and the JSON says which app each is.
@Suite struct StatusCommandTests {
    func input(_ s: DemoScenario) throws -> DeckInput {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-status-test-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let w = try DemoScenario.build(s, root: root)
        return DeckInput.load(env: w.env, runner: w.runner, store: MemorySecretStore(w.secrets), probes: w.probes)
    }

    func render(_ s: DemoScenario, json: Bool) throws -> String { StatusCommand.render(try input(s), json: json) }

    @Test func codexAccountsAreUnderTheirOwnHeading() throws {
        let lines = try render(.codex, json: false).components(separatedBy: "\n")
        let claude = try #require(lines.firstIndex(of: "Claude Code"))
        let codex = try #require(lines.firstIndex(of: "Codex"))
        let servers = try #require(lines.firstIndex(of: "Servers"))
        #expect(claude < codex && codex < servers)
        #expect(!lines.contains("Accounts"))
        let claudeRows = lines[(claude + 1)..<codex].filter { !$0.isEmpty }
        let codexRows = lines[(codex + 1)..<servers].filter { !$0.isEmpty }
        #expect(claudeRows.count == 4)
        #expect(!claudeRows.contains { $0.contains("Codex") })
        #expect(codexRows.count == 1)
        #expect(codexRows.first?.hasPrefix("  Codex") == true && codexRows.first?.contains("Logged in") == true)
        #expect(lines.contains { $0.contains("notion") && $0.contains("Only on Codex") })
        #expect(!lines.contains { $0.hasSuffix(" ") })
    }

    @Test func withoutCodexThereIsNoCodexHeading() throws {
        let lines = try render(.realClone, json: false).components(separatedBy: "\n")
        #expect(lines.contains("Accounts"))
        #expect(!lines.contains("Claude Code"))
        #expect(!lines.contains("Codex"))
    }

    /// Both groups are named after their app only when a Codex account is shown; a hidden one doesn't count.
    @Test func theClaudeHeadingNamesTheAppOnlyBesideCodex() throws {
        var i = try input(.codex)
        #expect(Presenter.claudeAccountsHeading(i) == "Claude Code")
        #expect(Presenter.codexAccountsHeading == "Codex")
        i.settings.hiddenAccounts.append("codex")
        #expect(Presenter.claudeAccountsHeading(i) == "Accounts")
        #expect(StatusCommand.render(i, json: false).components(separatedBy: "\n").contains("Accounts"))
        #expect(Presenter.claudeAccountsHeading(try input(.realClone)) == "Accounts")
    }

    @Test func theJSONSaysWhichAppEachAccountIsFor() throws {
        let text = try render(.codex, json: true)
        let o = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let accounts = try #require(o["accounts"] as? [[String: Any]])
        let tools = Dictionary(uniqueKeysWithValues: accounts.map { ($0["name"] as? String ?? "", $0["tool"] as? String ?? "") })
        #expect(tools["Codex"] == "codex")
        #expect(tools["Default"] == "claude")
        #expect(accounts.allSatisfy { ($0["tool"] as? String).map(["claude", "codex"].contains) == true })
    }
}

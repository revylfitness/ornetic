import Foundation
import Testing
@testable import ProfileKit

@Suite struct JSONTests {
    @Test func roundTripKeepsTypes() throws {
        let v = try JSONValue.parse(#"{"a":1,"b":1.5,"c":"x","d":[true,null],"e":{}}"#)
        #expect(v["a"] == .int(1))
        #expect(v["c"]?.stringValue == "x")
        #expect(try JSONValue.parse(v.canonicalString) == v)
    }

    @Test func canonicalStringIsKeyOrderIndependent() throws {
        let a = try JSONValue.parse(#"{"b":1,"a":{"y":2,"x":1}}"#)
        let b = try JSONValue.parse(#"{"a":{"x":1,"y":2},"b":1}"#)
        #expect(a.canonicalString == b.canonicalString)
        #expect(a.sha256 == b.sha256)
    }

    @Test func pointerSetGetUnsetWithEscapes() throws {
        var v: JSONValue = ["env": ["A/B": "1"]]
        #expect(try JSONPointer.get(v, "/env/A~1B") == "1")
        v = try JSONPointer.set(v, "/env/C~0D", to: "2")
        #expect(v["env"]?["C~D"] == "2")
        v = try JSONPointer.set(v, "/env/A~1B", to: nil)
        #expect(v["env"]?["A/B"] == nil)
        v = try JSONPointer.set(v, "/headers/X", to: "y")
        #expect(v["headers"]?["X"] == "y")
    }
}

@Suite struct NormalizerTests {
    @Test func missingTypeEqualsStdio() {
        #expect(Normalizer.equal(.stdio("npx"), ["type": "stdio", "command": "npx"]))
    }

    @Test func emptyArgsAndEnvIgnored() {
        #expect(Normalizer.equal(["command": "x", "args": [], "env": [:]], ["command": "x"]))
    }

    @Test func headerNamesCaseInsensitive() {
        #expect(Normalizer.equal(.http("https://a", headers: ["Authorization": "t"]), .http("https://a", headers: ["authorization": "t"])))
    }

    @Test func streamableHttpIsHttp() {
        #expect(Normalizer.equal(["type": "streamable-http", "url": "https://a"], .http("https://a")))
    }

    @Test func differencesNameInlineVsVariable() {
        let d = Normalizer.differences(.stdio("x", env: ["K": "abc"]), .stdio("x", env: ["K": "${K}"]))
        #expect(d == ["env.K: inline vs variable"])
    }

    @Test func differentArgsDiffer() {
        #expect(!Normalizer.equal(.stdio("x", args: ["a"]), .stdio("x", args: ["b"])))
    }
}

@Suite struct SlugTests {
    @Test func folderSlugs() {
        let home = URL(fileURLWithPath: "/Users/t")
        #expect(Slug.make(forFolder: home.appendingPathComponent(".claude"), home: home, isDefault: true) == "default")
        #expect(Slug.make(forFolder: home.appendingPathComponent(".claude"), home: home, isDefault: false) == "claude-explicit")
        #expect(Slug.make(forFolder: home.appendingPathComponent(".claude_personal_home"), home: home, isDefault: false) == "personal-home")
        #expect(Slug.make(forFolder: home.appendingPathComponent(".claude-work"), home: home, isDefault: false) == "work")
        #expect(Slug.make(forFolder: home.appendingPathComponent(".claude_2"), home: home, isDefault: false) == "2")
    }

    @Test func sanitizeAndUnique() {
        #expect(Slug.sanitize("My Work!") == "my-work")
        #expect(Slug.unique("work", taken: ["work"]) != "work")
        #expect(Slug.unique("work", taken: []) == "work")
    }
}

@Suite struct ProcArgsTests {
    @Test func parsesArgvAndEnv() {
        var bytes: [UInt8] = [2, 0, 0, 0]
        bytes += Array("/path/claude".utf8) + [0, 0, 0]
        bytes += Array("claude".utf8) + [0] + Array("--resume".utf8) + [0]
        bytes += Array("CLAUDE_CONFIG_DIR=/Users/t/.claude_2".utf8) + [0] + Array("PD_SPIKE=1".utf8) + [0] + Array("EQ=a=b".utf8) + [0, 0]
        let r = SessionProbe.parseProcArgs(bytes)
        #expect(r?.args == ["claude", "--resume"])
        #expect(r?.env["CLAUDE_CONFIG_DIR"] == "/Users/t/.claude_2")
        #expect(r?.env["PD_SPIKE"] == "1")
        #expect(r?.env["EQ"] == "a=b")
    }

    @Test func rejectsShortInput() {
        #expect(SessionProbe.parseProcArgs([1, 0]) == nil)
    }
}

@Suite struct MaskingTests {
    @Test func masksSecretsButNotVariables() {
        let masked = Masking.mask(.stdio("x", env: ["TOKEN": "sk-abcdefghijklmnopqrstuvwxyz0123", "REF": "${TOKEN}"]))
        let s = masked.canonicalString
        #expect(!s.contains("abcdefghijklmnop"))
        #expect(s.contains("${TOKEN}"))
    }
}

@Suite struct ReaderTests {
    @Test func configReaderStates() throws {
        let h = try TestHome()
        let url = h.root.appendingPathComponent("c.json")
        #expect(ClaudeConfig.read(url).status == .missing)
        try Data("{not json".utf8).write(to: url)
        if case .unreadable = ClaudeConfig.read(url).status {} else { Issue.record("expected unreadable") }
        try h.writeJSON(["mcpServers": ["a": .stdio("x")], "oauthAccount": ["emailAddress": "a@b.c"],
                         "claudeAiMcpEverConnected": ["Gmail"], "mcpNeedsAuthNoticed": ["a"]], to: url)
        let c = ClaudeConfig.read(url)
        #expect(c.status == .ok)
        #expect(c.mcpServers.keys.sorted() == ["a"])
        #expect(c.account?.email == "a@b.c")
        #expect(c.connectorsEverConnected == ["Gmail"])
        #expect(c.needsAuth == ["a"])
    }

    @Test func settingsAuthKinds() throws {
        let h = try TestHome()
        let url = h.root.appendingPathComponent("s.json")
        try h.writeJSON(["env": ["ANTHROPIC_AUTH_TOKEN": "t", "ANTHROPIC_BASE_URL": "https://proxy"]], to: url)
        var s = SettingsInfo.read(url)
        #expect(s.usesAPIKey && s.customBaseURL)
        try h.writeJSON(["apiKeyHelper": "/bin/echo"], to: url)
        s = SettingsInfo.read(url)
        #expect(s.usesAPIKey && !s.customBaseURL)
        try h.writeJSON(["enabledPlugins": ["a@m": true, "b@m": false]], to: url)
        s = SettingsInfo.read(url)
        #expect(!s.usesAPIKey)
        #expect(s.enabledPlugins["a@m"] == true)
    }
}

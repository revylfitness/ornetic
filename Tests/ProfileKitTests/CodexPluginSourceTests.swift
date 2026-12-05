import Darwin
import Foundation
import Testing

@testable import ProfileKit

struct CodexPluginSourceTests {
    @Test(.enabled(if: CodexPluginContractTests.integration), arguments: ["root", "typed", "external", "moved"])
    func frozenLayouts(_ shape: String) throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let external = "https://github.com/ornetic-fixture/external.git"
        let ext = fx.stage.appendingPathComponent("external")
        try FileOps.ensureDirectory(ext)
        func write(_ u: URL, _ s: String) throws {
            try FileOps.ensureDirectory(u.deletingLastPathComponent())
            try Data(s.utf8).write(to: u)
        }
        func git(_ args: [String], _ dir: URL) throws -> String {
            let env = [
                "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ALLOW_PROTOCOL": "file",
                "HOME": fx.root.path, "PATH": "/usr/bin:/bin",
            ]
            let r = try Subprocess.run(
                "/usr/bin/git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid"] + args,
                environment: env, cwd: dir.path)
            try cpRequire(r.ok, "Fixture git failed.")
            return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git(["init", "-qb", "main"], ext)
        func release(_ tag: String) throws {
            let subpath = tag == "first" ? "harness/first" : "harness/second"
            let package = shape == "external" ? ext.appendingPathComponent("tools/demo")
                : shape == "moved" ? fx.repo.appendingPathComponent(subpath) : fx.repo
            let version = shape == "root" ? "" : ",\"version\":\"1.0.0\""
            try write(
                package.appendingPathComponent(".codex-plugin/plugin.json"),
                "{\"name\":\"demo\"\(version),\"description\":\"fixture\"}")
            try write(
                package.appendingPathComponent("skills/demo/SKILL.md"), "---\nname: demo\ndescription: Fixture\n---\n" + tag)
            let executable = package.appendingPathComponent("tools/check")
            try write(executable, "#!/bin/sh\n# inert fixture " + tag + "\n")
            chmod(executable.path, 0o755)
            let link = package.appendingPathComponent("tools/alias")
            if !FileOps.entryExists(link) {
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "check")
            }
            try write(package.appendingPathComponent("agents/first.md"), "ignored")
            try write(package.appendingPathComponent("agents/second.md"), "ignored")
            try write(
                package.appendingPathComponent("hooks/hooks.json"),
                #"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo reviewed"}]}]}}"#)
            try write(
                package.appendingPathComponent(".mcp.json"),
                #"{"mcpServers":{"demo":{"command":"fixture-server","args":["--demo"]},"docs":{"type":"sse","url":"https://docs.example.invalid:8443/v1%2Fdocs"}}}"#)
            let entry: JSONValue
            if shape == "external" {
                _ = try git(["add", "--all"], ext)
                _ = try git(["commit", "-qm", tag], ext)
                let pin = try git(["rev-parse", "HEAD"], ext)
                entry = [
                    "source": "git-subdir", "url": .string(external), "ref": "main", "sha": .string(pin),
                    "path": "tools/demo",
                ]
            } else if shape == "moved" {
                entry = .string("./" + subpath)
            } else {
                entry = shape == "root" ? .string("./") : ["source": "local", "path": "./"]
            }
            let m: JSONValue = [
                "name": "probe", "owner": ["name": "Fixture"], "plugins": [["name": "demo", "source": entry]],
            ]
            try write(fx.repo.appendingPathComponent(".agents/plugins/marketplace.json"), m.canonicalString)
            try fx.git(["add", "--all"])
            try fx.git(["commit", "-qm", tag])
        }
        try release("first")
        var (s, member) = try fx.service()
        s.fixture[external] = ext
        let a = try s.prepare(member: member, desired: "demo@probe", action: .addMarketplace)
        try #require(try s.apply(a).outcome == .done)
        let b = try s.prepare(member: member, desired: "demo@probe", action: .install)
        #expect(b.lines.contains { $0.contains("2 Claude agents") })
        #expect(b.lines.contains { $0.contains("echo reviewed") })
        #expect(b.lines.contains { $0.contains("fixture-server") })
        #expect(b.lines.contains("MCP: docs: sse · https://docs.example.invalid:8443/v1%2Fdocs"))
        let installedResult = try s.apply(b)
        try #require(installedResult.outcome == .done)
        let installed = try #require(try CodexPluginReport.installedDir(fx.member, id: PluginID("demo@probe")!))
        #expect(FileManager.default.isExecutableFile(atPath: installed.appendingPathComponent("tools/check").path))
        if shape == "root" { #expect(installed.lastPathComponent == "local") }
        try release("second")
        let c = try s.prepare(member: member, desired: "demo@probe", action: .updateMarketplace)
        #expect(c.lines.contains { $0.contains("contents changed at the same version") })
        if shape == "external" {
            let old = try #require(c.plan.before.image.sources["demo"]?.sha)
            let new = try #require(c.plan.after.image.sources["demo"]?.sha)
            #expect(old != new && c.lines.contains { $0.contains(old) && $0.contains(new) && $0.contains(external) })
        } else if shape == "moved" {
            #expect(c.lines.contains("Package source: ./harness/first → ./harness/second"))
        }
        try release("third")
        let result = try s.apply(c)
        #expect(result.outcome == .done)
        #expect(
            try String(contentsOf: installed.appendingPathComponent("skills/demo/SKILL.md"), encoding: .utf8).hasSuffix(
                "second"))
    }

    @Test(.enabled(if: CodexPluginContractTests.integration))
    func permissionsHoldByPhase() throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let cli = try fx.runner()
        let secret = fx.member.appendingPathComponent("unrelated")
        try Data("synthetic\n".utf8).write(to: secret)
        let config = fx.member.appendingPathComponent("config.toml")
        try Data("# fixture\n".utf8).write(to: config)
        let before = try CPFiles.tree(fx.member)
        func shell(_ script: String, _ path: URL, _ access: CodexPluginCLI.Access) throws -> Bool {
            // The shell itself does the read/write. A denied helper executable cannot make this test pass.
            try cli.run(
                URL(fileURLWithPath: "/bin/sh"), ["-c", script, "fixture", path.path], home: fx.member, access: access
            ).ok
        }
        let read = "IFS= read -r x < \"$1\""
        let write = "printf '%s' test > \"$1\""
        #expect(try shell(read, config, .inspect))
        #expect(try !shell(read, secret, .inspect))
        #expect(try !shell(write, fx.member.appendingPathComponent("should-not-exist"), .inspect))
        #expect(try shell(write, cli.area.appendingPathComponent("tmp/allowed"), .inspect))
        #expect(try !shell(read, config, .fetch))
        #expect(try !shell(read, fx.secret, .fetch))
        #expect(try !shell(write, fx.member.appendingPathComponent("fetch-write"), .fetch))
        #expect(try CPFiles.tree(fx.member) == before)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                bind(fd, p, len) == 0 && getsockname(fd, p, &len) == 0
            }
        }
        try #require(bound && listen(fd, 4) == 0)
        let cmd = ["-c", "exec 4<>/dev/tcp/127.0.0.1/" + String(UInt16(bigEndian: addr.sin_port))]
        let code = try Subprocess.run(
            "/bin/bash", cmd, environment: ["HOME": fx.stage.path, "PATH": "/usr/bin:/bin"], cwd: fx.stage.path
        ).status
        try #require(code == 0)  // A loopback server really is reachable outside the offline profile.
        let denied = try cli.run(URL(fileURLWithPath: "/bin/bash"), cmd, home: fx.member, access: .inspect)
        #expect(!denied.ok)
    }
}

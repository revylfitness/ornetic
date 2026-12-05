import Foundation
import Testing
@testable import ProfileKit

/// M5: launch scripts and shims, run for real against a fake `claude` that writes a marker file.
@Suite struct LaunchTests {
    struct Rig {
        let home: TestHome
        let env: PDEnvironment
        let marker: URL
        let pdctlArgs: URL
    }

    /// A fake `pdctl` in ~/.local/bin that prints genuine `EnvHelper` output, and a fake `claude`
    /// that records its environment, working folder and arguments.
    func rig(for identity: Identity, home h: TestHome, extraExports: [(String, String)] = []) throws -> Rig {
        let marker = h.root.appendingPathComponent("marker.txt")
        let pdctlArgs = h.root.appendingPathComponent("pdctl-args.txt")
        try FileOps.ensureDirectory(h.env.localBin)
        var result = EnvHelper.environment(for: identity, catalog: nil, store: MemorySecretStore())
        result.exports += extraExports
        let exports = EnvHelper.shellText(result, identity: identity)
        let pdctl = h.env.localBin.appendingPathComponent("pdctl")
        try Data("#!/bin/sh\necho \"$@\" > \(pdctlArgs.path.shellQuoted)\ncat <<'PDEOF'\n\(exports)PDEOF\n".utf8).write(to: pdctl)
        chmod(pdctl.path, 0o755)
        let claude = h.root.appendingPathComponent("fake-claude")
        try Data("""
        #!/bin/sh
        { echo "dir=${CLAUDE_CONFIG_DIR-<unset>}"; echo "pwd=$(pwd -P)"; echo "args=$*"; echo "x=${PD_X-}"; } > \(marker.path.shellQuoted)

        """.utf8).write(to: claude)
        chmod(claude.path, 0o755)
        var env = h.env
        env.claudePath = claude
        return Rig(home: h, env: env, marker: marker, pdctlArgs: pdctlArgs)
    }

    func run(_ path: String, _ args: [String] = []) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-f", path] + args // -f: don't read the user's zsh startup files
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(), "CLAUDE_CONFIG_DIR": "/should/be/replaced"]
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    func waitForMarker(_ url: URL, seconds: Double) -> [String: String]? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let t = try? String(contentsOf: url, encoding: .utf8), t.contains("x=") {
                var out: [String: String] = [:]
                for line in t.split(separator: "\n") {
                    if let eq = line.firstIndex(of: "=") { out[String(line[..<eq])] = String(line[line.index(after: eq)...]) }
                }
                return out
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    @Test func commandFileLaunchesWithProfileEnvAndDeletesItself() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try rig(for: two, home: h, extraExports: [("PD_X", "it's $ok")])
        let cwd = h.root.appendingPathComponent("my project")
        try FileOps.ensureDirectory(cwd)
        let file = try Launcher.writeCommandFile(two, cwd: cwd, env: r.env, extraArgs: ["--resume", "a b"])
        #expect(((try FileManager.default.attributesOfItem(atPath: file.path))[.posixPermissions] as? Int) == 0o700)
        #expect(try run(file.path) == 0)
        let m = try #require(waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == two.dir.path)
        #expect(m["pwd"] == FileOps.realPath(cwd))
        #expect(m["args"] == "--resume a b")
        #expect(m["x"] == "it's $ok")
        #expect(!FileOps.exists(file)) // removed itself before exec
        #expect((try? String(contentsOf: r.pdctlArgs, encoding: .utf8)) == "env two\n")
    }

    @Test func defaultProfileUnsetsConfigDir() throws {
        let h = try TestHome()
        let r = try rig(for: h.defaultIdentity, home: h)
        let file = try Launcher.writeCommandFile(h.defaultIdentity, cwd: nil, env: r.env)
        #expect(try run(file.path) == 0)
        let m = try #require(waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == "<unset>")
    }

    @Test func shimPassesSyntaxCheckAndProducesSameMarker() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try rig(for: two, home: h)
        _ = try Launcher.installShims([two], env: r.env)
        let shim = r.env.localBin.appendingPathComponent("claude-two")
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/zsh")
        check.arguments = ["-n", shim.path]
        try check.run(); check.waitUntilExit()
        #expect(check.terminationStatus == 0)
        #expect(try run(shim.path, ["-p", "hello world"]) == 0)
        let m = try #require(waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == two.dir.path)
        #expect(m["args"] == "-p hello world")
    }
}

/// Opens a real Terminal window (opt-in: PD_LAUNCH_TEST=1). The fake `claude` exits right away.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PD_LAUNCH_TEST"] == "1"))
struct TerminalLaunchTests {
    @Test func terminalRunsTheCommandFileWithinTenSeconds() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let r = try LaunchTests().rig(for: two, home: h)
        let start = Date()
        let file = try Launcher.open(two, cwd: h.root, env: r.env, terminalApp: "Terminal")
        let m = try #require(LaunchTests().waitForMarker(r.marker, seconds: 10))
        #expect(m["dir"] == two.dir.path)
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(!FileOps.exists(file))
    }
}

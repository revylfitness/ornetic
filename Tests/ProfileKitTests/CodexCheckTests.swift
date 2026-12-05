import Darwin
import Foundation
import Testing
@testable import ProfileKit

/// A pretend Codex build: a shell script that writes what it was given to a log, then runs `tail`.
struct FakeBuild {
    let url: URL
    let log: URL

    init(in dir: URL, name: String = "codex", tail: String = "exit 0") throws {
        url = dir.appendingPathComponent(name)
        log = dir.appendingPathComponent("\(name).log")
        let script = """
        #!/bin/sh
        {
          echo "ARGS:$*"
          echo "CWD:$(pwd -P)"
          echo "ENV:"; env | sort
          echo "FILES:"; (cd "$CODEX_HOME" && find . -type f | sort)
          echo "CONFIG:"; cat "$CODEX_HOME/config.toml"
          echo "END:"
        } > '\(log.path)' 2>&1
        \(tail)
        """
        try Data(script.utf8).write(to: url)
        chmod(url.path, 0o755)
    }

    var text: String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
    func section(_ name: String) -> String {
        let t = text
        guard let start = t.range(of: "\(name):") else { return "" }
        let rest = t[start.upperBound...]
        let end = rest.range(of: "\n[A-Z]+:", options: .regularExpression)?.lowerBound ?? rest.endIndex
        return String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@Suite struct CodexCheckTests {
    let table = Data("[mcp_servers.new]\ncommand = \"npx\"\n".utf8)

    func check(_ builds: [URL], _ h: TestHome, timeout: TimeInterval = 10) -> CodexCheck {
        CodexCheck(builds: builds, tmpDir: h.env.tmpDir, timeout: timeout)
    }

    @Test func asksWithACleanEnvironmentAndAProbe() throws {
        let h = try TestHome()
        let b = try FakeBuild(in: h.root)
        #expect(check([b.url], h).check(serverText: table, layer: nil) == .passed)
        let args = b.section("ARGS")
        let probe = try #require(args.split(separator: " ").last.map(String.init))
        #expect(args == "-c project_root_markers=[] mcp get -- \(probe)")
        #expect(probe.range(of: "^pd-probe-[0-9a-f]{12}$", options: .regularExpression) != nil)

        let env = Dictionary(uniqueKeysWithValues: b.section("ENV").split(separator: "\n").compactMap { line -> (String, String)? in
            guard let eq = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<eq]), String(line[line.index(after: eq)...]))
        })
        // The shell adds PWD, SHLVL and _ itself.
        #expect(Set(env.keys).subtracting(["PWD", "SHLVL", "_", "OLDPWD"]) == ["HOME", "PATH", "CODEX_HOME"])
        #expect(env["PATH"] == "/usr/bin:/bin")
        #expect(env["HOME"] == env["CODEX_HOME"])
        let home = try #require(env["CODEX_HOME"])
        #expect(home.hasPrefix(FileOps.realPath(h.env.tmpDir) + "/codex-check-"))
        #expect(b.section("CWD") == home)
        #expect(b.section("FILES") == "./config.toml")
        #expect(b.section("CONFIG") == """
        [mcp_servers]

        [mcp_servers.new]
        command = "npx"

        [mcp_servers.\(probe)]
        command = "/usr/bin/true"
        enabled = false
        """)
        // The throwaway home is gone afterwards.
        #expect(!FileManager.default.fileExists(atPath: home))
        #expect(h.env.tmpDir.listing.isEmpty)
    }

    @Test func eachProbeNameIsNew() {
        let names = (0..<20).map { _ in CodexCheck.probeName() }
        #expect(Set(names).count == 20)
        #expect(names.allSatisfy { $0.range(of: "^pd-probe-[0-9a-f]{12}$", options: .regularExpression) != nil })
    }

    @Test func howEachEndingCounts() throws {
        let h = try TestHome()
        func run(_ tail: String) throws -> CodexCheckResult {
            let b = try FakeBuild(in: h.root, name: "c\(UUID().uuidString.prefix(4))", tail: tail)
            return check([b.url], h).check(serverText: table, layer: nil)
        }
        #expect(try run("exit 0") == .passed)
        #expect(try run("exit 1") == .failed)
        #expect(try run("exit 2") == .failed)
        #expect(try run("exit 126") == .notChecked)
        #expect(try run("exit 127") == .notChecked)
        #expect(try run("kill -9 $$") == .notChecked)
        #expect(check([h.root.appendingPathComponent("nothing-here")], h).check(serverText: table, layer: nil) == .notChecked)
        #expect(check([], h).check(serverText: table, layer: nil) == .notChecked)
        #expect(h.env.tmpDir.listing.isEmpty)
    }

    @Test func aBuildThatHangsIsStopped() throws {
        let h = try TestHome()
        let b = try FakeBuild(in: h.root, tail: "sleep 30")
        let start = Date()
        #expect(check([b.url], h, timeout: 0.5).check(serverText: table, layer: nil) == .notChecked)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func lotsOfOutputIsNeverRead() throws {
        let h = try TestHome()
        let b = try FakeBuild(in: h.root, tail: "yes 'some output' | head -c 5000000; yes 'more' | head -c 5000000 >&2; exit 0")
        #expect(check([b.url], h).check(serverText: table, layer: nil) == .passed)
    }

    @Test func everyBuildMustAgree() throws {
        let h = try TestHome()
        let gone = try FakeBuild(in: h.root, name: "gone", tail: "exit 127")
        let ok = try FakeBuild(in: h.root, name: "ok", tail: "exit 0")
        let bad = try FakeBuild(in: h.root, name: "bad", tail: "exit 1")
        #expect(check([gone.url, ok.url], h).check(serverText: table, layer: nil) == .passed)
        #expect(check([ok.url, bad.url], h).check(serverText: table, layer: nil) == .failed)
        #expect(check([gone.url, gone.url], h).check(serverText: table, layer: nil) == .notChecked)
    }

    @Test func aTrustedProjectIsLaidOutForCodex() throws {
        let h = try TestHome()
        let b = try FakeBuild(in: h.root)
        let other = Data("[mcp_servers.new]\nurl = \"https://other.example.com\"\n".utf8)
        _ = check([b.url], h).check(serverText: table, layer: CodexOtherLayer(kind: .project, table: other))
        let home = String(b.section("ENV").split(separator: "\n").first { $0.hasPrefix("CODEX_HOME=") }!.dropFirst("CODEX_HOME=".count))
        #expect(b.section("CWD") == home + "/project")
        #expect(b.section("FILES") == "./config.toml\n./project/.codex/config.toml")
        #expect(b.section("CONFIG").hasSuffix("\n[projects.\"\(home)/project\"]\ntrust_level = \"trusted\""))
        #expect(b.section("ARGS").hasPrefix("-c project_root_markers=[] mcp get -- pd-probe-"))
    }

    @Test func aProfileIsLaidOutForCodex() throws {
        let h = try TestHome()
        let b = try FakeBuild(in: h.root)
        let other = Data("[mcp_servers.new]\nurl = \"https://other.example.com\"\n".utf8)
        _ = check([b.url], h).check(serverText: table, layer: CodexOtherLayer(kind: .profile, table: other))
        #expect(b.section("ARGS").hasPrefix("--profile pd-layer -c project_root_markers=[] mcp get -- pd-probe-"))
        #expect(b.section("FILES") == "./config.toml\n./pd-layer.config.toml")
        #expect(!b.section("CONFIG").contains("[projects."))
    }

    @Test func leftoverCheckFoldersAreRemovedAndNothingElse() throws {
        let h = try TestHome()
        try FileOps.ensureDirectory(h.env.tmpDir, mode: 0o700)
        let old = Date().addingTimeInterval(-3600)
        for n in ["codex-check-1", "codex-check-2", "codex-check-new", "keep-me"] {
            let u = h.env.tmpDir.appendingPathComponent(n)
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false)
            if n != "codex-check-new" { try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: u.path) }
        }
        CodexCheck.cleanLeftovers(h.env)
        // A check that may still be running is left alone.
        #expect(h.env.tmpDir.listing == ["codex-check-new", "keep-me"])
    }

    @Test func pathsAreQuotedForTOML() {
        #expect(CodexCheck.quoted("/a b/\"c\"\\d\u{7}") == "\"/a b/\\\"c\\\"\\\\d\\u0007\"")
    }

    @Test func theRecordingStandInRemembersWhatItWasAsked() {
        let r = RecordingCodexCheck()
        r.failWhenContaining = ["bad.example.com"]
        #expect(r.check(serverText: table, layer: nil) == .passed)
        #expect(r.check(serverText: table, layer: CodexOtherLayer(kind: .project, table: Data("url = \"https://bad.example.com\"".utf8))) == .failed)
        r.result = .notChecked
        #expect(r.check(serverText: table, layer: nil) == .notChecked)
        #expect(r.calls.count == 3)
        #expect(r.calls[1].layer?.kind == .project)
    }
}

@Suite struct QuietRunTests {
    func sh(_ script: String, env: [String: String] = [:], cwd: String? = nil, timeout: TimeInterval = 10) -> StatusResult.End {
        Subprocess.runStatusOnly("/bin/sh", ["-c", script], environment: env, cwd: cwd, timeout: timeout).end
    }

    @Test func reportsHowTheChildEnded() {
        #expect(sh("exit 0") == .exited(0))
        #expect(sh("exit 3") == .exited(3))
        #expect(sh("kill -TERM $$") == .signaled(SIGTERM))
        #expect(Subprocess.runStatusOnly("/nonexistent/codex", [], environment: [:]).end == .couldNotStart)
    }

    @Test func runsInTheFolderWithOnlyTheGivenEnvironment() throws {
        let h = try TestHome()
        let out = h.root.appendingPathComponent("out")
        _ = sh("pwd -P > '\(out.path)'; env | grep -v -e '^PWD=' -e '^SHLVL=' -e '^_=' | sort >> '\(out.path)'",
               env: ["ONLY": "this"], cwd: h.root.path)
        let lines = try String(contentsOf: out, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines == [FileOps.realPath(h.root), "ONLY=this"])
    }

    @Test func aTimeoutStopsTheWholeGroup() throws {
        let h = try TestHome()
        let pidFile = h.root.appendingPathComponent("pid")
        let start = Date()
        #expect(sh("sleep 60 & echo $! > '\(pidFile.path)'; wait", timeout: 0.5) == .timedOut)
        #expect(Date().timeIntervalSince(start) < 5)
        let pid = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        usleep(100_000)
        #expect(kill(pid, 0) != 0, "the background sleep was stopped too")
    }

    @Test func leftoverChildrenAreStoppedWhenItEnds() throws {
        let h = try TestHome()
        let pidFile = h.root.appendingPathComponent("pid")
        #expect(sh("sleep 60 & echo $! > '\(pidFile.path)'; exit 0") == .exited(0))
        let pid = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        usleep(100_000)
        #expect(kill(pid, 0) != 0)
    }

    @Test func lotsOfOutputDoesntHang() {
        #expect(sh("yes x | head -c 20000000; exit 0") == .exited(0))
    }
}

@Suite struct CodexLocatorTests {
    func executable(_ u: URL) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: u)
        chmod(u.path, 0o755)
    }

    @Test func findsTheCommandOnPATHFirst() throws {
        let h = try TestHome()
        let a = h.root.appendingPathComponent("a/codex"), b = h.root.appendingPathComponent("b/codex")
        try executable(b)
        try executable(h.root.appendingPathComponent(".local/bin/codex"))
        // Not runnable, and a folder: both skipped.
        try FileManager.default.createDirectory(at: a.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: a)
        let dirCodex = h.root.appendingPathComponent("c/codex")
        try FileManager.default.createDirectory(at: dirCodex, withIntermediateDirectories: true)
        let path = [a, dirCodex, b].map { $0.deletingLastPathComponent().path }.joined(separator: ":")
        #expect(CodexLocator.locate(home: h.root, path: path).command == b)
        #expect(CodexLocator.locate(home: h.root, path: "").command == h.root.appendingPathComponent(".local/bin/codex"))
    }

    @Test func findsTheService() throws {
        let h = try TestHome()
        #expect(CodexLocator.locate(home: h.root, path: "").service == nil)
        let svc = h.root.appendingPathComponent(".codex/packages/app-server-daemon/current/codex")
        try executable(svc)
        #expect(CodexLocator.locate(home: h.root, path: "").service == svc)
    }

    @Test func findsTheAppInEitherApplicationsFolder() throws {
        let h = try TestHome()
        let found = CodexLocator.locate(home: h.root, path: "").chatGPTApp
        // This Mac may have the app in /Applications; only the home copy is under the test's control.
        if FileManager.default.fileExists(atPath: "/Applications/ChatGPT.app") {
            #expect(found?.path == "/Applications/ChatGPT.app")
        } else {
            #expect(found == nil)
            try FileManager.default.createDirectory(at: h.root.appendingPathComponent("Applications/ChatGPT.app"), withIntermediateDirectories: true)
            #expect(CodexLocator.locate(home: h.root, path: "").chatGPTApp == h.root.appendingPathComponent("Applications/ChatGPT.app"))
        }
    }
}

@Suite struct FirstCopyTests {
    @Test func aShortNameDoesntMatchALongerOne() throws {
        let h = try TestHome()
        try FileOps.ensureDirectory(h.env.backupsDir, mode: 0o700)
        for n in ["first-a-b-20261101-101010", "first-a-2026", "first-a-20261101x101010"] {
            try FileManager.default.createDirectory(at: h.env.backupsDir.appendingPathComponent(n), withIntermediateDirectories: false)
        }
        #expect(BackupStore.firstWriteBackup(h.env, slug: "a") == nil)
        #expect(BackupStore.firstWriteBackup(h.env, slug: "a-b")?.lastPathComponent == "first-a-b-20261101-101010")
    }

    @Test func firstCopiesAndTheInitialSnapshotNeverExpire() throws {
        let h = try TestHome()
        try FileOps.ensureDirectory(h.env.backupsDir, mode: 0o700)
        let old = Date().addingTimeInterval(-90 * 86400)
        for n in ["first-a-20260101-101010", "initial-20260101-101010", "plan-old"] {
            let u = h.env.backupsDir.appendingPathComponent(n)
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: u.path)
        }
        #expect(BackupStore.expired(h.env).map(\.lastPathComponent) == ["plan-old"])
    }
}

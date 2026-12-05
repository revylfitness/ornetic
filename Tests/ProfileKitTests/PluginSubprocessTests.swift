import Darwin
import Foundation
import Testing
@testable import ProfileKit

/// Real processes (never `claude`): the lock on fd 3, the group wait, liveness, the plugin working folder and the
/// command allowlist (plan §2.13).
@Suite struct PluginSubprocessTests {
    static let shellEnv = ["PATH": "/usr/bin:/bin"]

    final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    static func inode(_ url: URL) -> String {
        var st = stat()
        return stat(url.path, &st) == 0 ? String(st.st_ino) : "missing"
    }

    static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func isBusy(_ a: AppLock.Acquire) -> Bool { if case .busy = a { true } else { false } }

    /// Polls `condition` every 20 ms for up to `seconds`.
    static func eventually(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > until { return false }
            usleep(20_000)
        }
        return true
    }

    static func pdError(_ body: () throws -> Any) -> PDError? {
        do { _ = try body(); return nil } catch let e as PDError { return e } catch { return .io("\(error)") }
    }

    // MARK: The lock on fd 3

    @Test func childGetsTheLockOnFd3AndNothingElse() throws {
        let h = try TestHome()
        let lock = try #require(AppLock.acquire(h.env, deadline: 1).lock)
        defer { lock.release() }
        let r = try Subprocess.run("/bin/sh", ["-c", "stat -f %i /dev/fd/3"], environment: Self.shellEnv, inheritFD: lock.fd)
        #expect(r.ok)
        #expect(Self.trimmed(r.stdout) == Self.inode(AppLock.lockFile(h.env)))

        let none = try Subprocess.run("/bin/sh", ["-c", "stat -f %i /dev/fd/3 2>/dev/null || echo none"], environment: Self.shellEnv)
        #expect(Self.trimmed(none.stdout) == "none")
    }

    @Test func lockOutlivesTheParentWhileTheChildRuns() throws {
        let h = try TestHome()
        try FileOps.ensureDirectory(h.env.appSupport)
        let fd = open(AppLock.lockFile(h.env).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let whileRunning = Box<AppLock.Acquire?>(nil)
        let r = try Subprocess.run("/bin/sh", ["-c", "sleep 1"], environment: Self.shellEnv, inheritFD: fd, onSpawn: { _ in
            // What the kernel does to Ornetic's copy when Ornetic is killed: only the child's copy is left.
            close(fd)
            whileRunning.value = AppLock.tryAcquire(h.env)
        })
        #expect(r.ok)
        #expect(whileRunning.value.map(Self.isBusy) == true)
        let after = AppLock.tryAcquire(h.env)
        #expect(after.lock != nil)
        after.lock?.release()
    }

    @Test func runnerHoldsTheLockUntilTheChildIsDone() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let busy = Box<[Bool]>([])
        r.fake.afterEffect = { [r] args, _ in
            if args[1] == "install" { busy.value.append(Self.isBusy(AppLock.tryAcquire(r.env))) }
        }
        #expect(r.apply(plan).ok)
        #expect(busy.value == [true])
        #expect(r.fake.pluginCalls.first { $0.args[1] == "install" }?.lockFD != nil)
        let after = AppLock.tryAcquire(r.env)
        #expect(after.lock != nil)
        after.lock?.release()
    }

    @Test func checkHoldsTheLockUntilTheChildIsDone() throws {
        let r = try PluginRun()
        let busy = Box<[Bool]>([])
        r.fake.checkEffect = { [r] in busy.value.append(Self.isBusy(AppLock.tryAcquire(r.env))) }
        let rep = PluginChecks.run(r.env, claude: r.fake, cliVersion: r.cliVersion, memberKey: r.memberKey(), marketplace: "m",
                                   readWorld: r.readWorld, now: r.nowFn, deadline: 1, liveness: .dead)
        #expect(rep.error == nil)
        #expect(busy.value == [true])
        let after = AppLock.tryAcquire(r.env)
        #expect(after.lock != nil)
        after.lock?.release()
    }

    // MARK: Contention

    @Test func secondOpenWaitsForTheFirstRelease() throws {
        let h = try TestHome()
        let first = try #require(AppLock.acquire(h.env, deadline: 1).lock)
        let waited = Box(0)
        let start = Date()
        let busy = AppLock.acquire(h.env, deadline: 0.4, waiting: { waited.value += 1 })
        #expect(Self.isBusy(busy))
        #expect(waited.value == 1)
        #expect(Date().timeIntervalSince(start) >= 0.35)

        let second = AppLock.acquire(h.env, deadline: 5, waiting: {
            waited.value += 1
            // Release from another thread only after the second open actually encounters the lock.
            Thread.detachNewThread { first.release() }
        })
        #expect(second.lock != nil)
        #expect(waited.value == 2)
        second.lock?.release()
        #expect(first.isReleased)
    }

    // MARK: Injected attempt and clock

    final class LockRig: @unchecked Sendable {
        var t: TimeInterval = 0
        var sleeps: [TimeInterval] = []
        var attempts = 0
        var waited = 0
        var results: [Int32]
        init(_ results: [Int32]) { self.results = results }

        var clock: AppLock.Clock { AppLock.Clock(now: { [self] in t }, sleep: { [self] d in sleeps.append(d); t += d }) }

        func acquire(_ env: PDEnvironment, deadline: TimeInterval) -> AppLock.Acquire {
            AppLock.acquire(env, deadline: deadline, waiting: { [self] in waited += 1 }, attempt: { [self] _ in
                attempts += 1
                return results.count > 1 ? results.removeFirst() : results[0]
            }, clock: clock)
        }
    }

    @Test func busyAtTheDeadlinePollingEvery200ms() throws {
        let h = try TestHome()
        let rig = LockRig([EWOULDBLOCK])
        #expect(Self.isBusy(rig.acquire(h.env, deadline: 1)))
        #expect(rig.waited == 1)
        #expect(rig.sleeps.allSatisfy { $0 <= AppLock.pollInterval + 1e-9 })
        #expect(abs(rig.sleeps.reduce(0, +) - 1) < 1e-9)
        #expect(rig.attempts == rig.sleeps.count + 1)
        #expect((5...6).contains(rig.sleeps.count))
    }

    @Test func userDeadlineIs240Seconds() throws {
        let h = try TestHome()
        let rig = LockRig([EWOULDBLOCK])
        #expect(Self.isBusy(rig.acquire(h.env, deadline: AppLock.userDeadline)))
        #expect(AppLock.userDeadline == 240)
        #expect(rig.waited == 1)
        #expect(abs(rig.sleeps.reduce(0, +) - 240) < 1e-6)
        #expect((1200...1203).contains(rig.attempts))
    }

    @Test func interruptedAttemptRetriesWithoutWaiting() throws {
        let h = try TestHome()
        let rig = LockRig([EINTR, 0])
        let a = rig.acquire(h.env, deadline: 1)
        #expect(a.lock != nil)
        a.lock?.release()
        #expect(rig.attempts == 2)
        #expect(rig.sleeps.isEmpty)
        #expect(rig.waited == 0)

        let atDeadline = LockRig([EINTR])
        #expect(Self.isBusy(atDeadline.acquire(h.env, deadline: 0)))
        #expect(atDeadline.attempts == 1)
    }

    @Test func freedWhileWaiting() throws {
        let h = try TestHome()
        let rig = LockRig([EWOULDBLOCK, EWOULDBLOCK, 0])
        let a = rig.acquire(h.env, deadline: 1)
        #expect(a.lock != nil)
        a.lock?.release()
        #expect(rig.waited == 1)
        #expect(rig.sleeps == [0.2, 0.2])
    }

    @Test func noDeadlineMeansOneAttempt() throws {
        let h = try TestHome()
        let rig = LockRig([EWOULDBLOCK])
        #expect(Self.isBusy(rig.acquire(h.env, deadline: 0)))
        #expect(rig.attempts == 1)
        #expect(rig.sleeps.isEmpty)
        #expect(rig.waited == 0)
    }

    @Test func lockErrorsFailClosed() throws {
        let h = try TestHome()
        let rig = LockRig([EBADF])
        let a = rig.acquire(h.env, deadline: 1)
        guard case .error(let e) = a else { Issue.record("expected an error, got \(a)"); return }
        #expect(e == EBADF)
        #expect(rig.attempts == 1)
        #expect(AppLock.message(a)?.hasPrefix("Couldn't lock Ornetic's data folder: ") == true)
        #expect(AppLock.message(.busy) == AppLock.busyMessage)
        #expect(AppLock.message(rig.acquire(h.env, deadline: 0)) != nil)
    }

    // MARK: The group wait

    @Test func groupGraceLetsHelpersFinish() throws {
        let h = try TestHome()
        let marker = h.root.appendingPathComponent("marker")
        let r = try Subprocess.run("/bin/sh", ["-c", "(sleep 0.3; echo done > \"$1\") >/dev/null 2>&1 & exit 0", "sh", marker.path],
                                   environment: Self.shellEnv, groupGrace: 5)
        #expect(r.ok)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func withoutGraceHelpersAreKilledAtOnce() throws {
        let h = try TestHome()
        let marker = h.root.appendingPathComponent("marker")
        let r = try Subprocess.run("/bin/sh", ["-c", "(sleep 0.3; echo done > \"$1\") >/dev/null 2>&1 & exit 0", "sh", marker.path],
                                   environment: Self.shellEnv)
        #expect(r.ok)
        usleep(700_000)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func helpersThatOutstayTheGraceAreStopped() throws {
        var pid: pid_t = 0
        let start = Date()
        let r = try Subprocess.run("/bin/sh", ["-c", "sleep 30 >/dev/null 2>&1 & exit 0"], environment: Self.shellEnv,
                                   onSpawn: { pid = $0 }, groupGrace: 0.2)
        #expect(r.ok)
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(pid > 0)
        #expect(Self.eventually(2) { !Subprocess.groupAlive(pid) })
    }

    // MARK: Liveness

    /// Starts `sh` that leaves `sleep <seconds>` in its group and exits. Returns once the leader has been reaped.
    static func lingeringGroup(_ seconds: Int) throws -> (pid: pid_t, startTime: UInt64, done: DispatchSemaphore) {
        let spawned = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let box = Box<(pid_t, UInt64)>((0, 0))
        // This test thread blocks waiting for onSpawn. Give the child driver its own thread
        // so a saturated shared queue cannot prevent the very event we are waiting for.
        Thread.detachNewThread {
            _ = try? Subprocess.run("/bin/sh", ["-c", "sleep \(seconds) >/dev/null 2>&1 & exit 0"], environment: Self.shellEnv,
                                    onSpawn: { pid in box.value = (pid, Subprocess.startTime(pid) ?? 0); spawned.signal() },
                                    groupGrace: TimeInterval(seconds + 5))
            done.signal()
        }
        try #require(spawned.wait(timeout: .now() + 10) == .success)
        let (pid, start) = box.value
        try #require(eventually(5) { Subprocess.startTime(pid) == nil })
        return (pid, start, done)
    }

    @Test func recoveryWaitsForAHelperLeftInTheGroup() throws {
        let g = try Self.lingeringGroup(30)
        #expect(g.startTime != 0)
        let started = PJStarted(attemptId: "pa-x", pid: g.pid, startTime: g.startTime)
        #expect(Subprocess.groupAlive(g.pid))
        #expect(PluginLiveness.system.waitingPid(started) == g.pid)

        killpg(g.pid, SIGKILL)
        #expect(g.done.wait(timeout: .now() + 10) == .success)
        #expect(Self.eventually(2) { PluginLiveness.system.waitingPid(started) == nil })
    }

    @Test func interruptedApplyWaitsForTheRealGroup() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let g = try Self.lingeringGroup(30)
        r.fake.spawnPid = g.pid
        try PluginRecoveryTests.crash(r, plan, at: .afterEffect)
        let before = r.journalData
        #expect(r.recover(.system) == .waiting(g.pid))
        #expect(r.journalData == before)

        killpg(g.pid, SIGKILL)
        #expect(g.done.wait(timeout: .now() + 10) == .success)
        #expect(Self.eventually(2) { !Subprocess.groupAlive(g.pid) })
        guard case .done(let notes) = r.recover(.system) else { Issue.record("expected done"); return }
        #expect(notes.count == 1)
    }

    // MARK: The plugin working folder

    @Test func pluginCwdIsPrivateAndMustStayEmpty() throws {
        let h = try TestHome()
        let path = try ClaudeCLI.preparePluginCwd(h.env)
        #expect(path == h.env.pluginCwd.path)
        var st = stat()
        #expect(stat(path, &st) == 0)
        #expect(st.st_mode & 0o777 == 0o700)
        #expect(try ClaudeCLI.preparePluginCwd(h.env) == path)

        let refused = PDError.refused(PluginCommand.cwdNotEmpty(path))
        let stray = h.env.pluginCwd.appendingPathComponent("stray")
        try Data().write(to: stray)
        #expect(Self.pdError { try ClaudeCLI.preparePluginCwd(h.env) } == refused)
        #expect(FileManager.default.fileExists(atPath: stray.path), "Nothing ever empties it")

        try FileManager.default.removeItem(at: h.env.pluginCwd)
        let elsewhere = h.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: h.env.pluginCwd, withDestinationURL: elsewhere)
        #expect(Self.pdError { try ClaudeCLI.preparePluginCwd(h.env) } == refused)

        try FileManager.default.removeItem(at: h.env.pluginCwd)
        try Data().write(to: h.env.pluginCwd)
        #expect(Self.pdError { try ClaudeCLI.preparePluginCwd(h.env) } == refused)
    }

    // MARK: A stub claude through ClaudeCLI

    struct Stub {
        let h: TestHome
        let cli: ClaudeCLI
        let marker: URL
        let target: ConfigTarget
        let folder: URL

        init() throws {
            h = try TestHome()
            marker = h.root.appendingPathComponent("stub-marker")
            let exe = h.root.appendingPathComponent("bin/claude")
            try FileManager.default.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
            let script = """
            #!/bin/sh
            {
              pwd -P
              echo "$*"
              echo "${CLAUDE_CONFIG_DIR:-unset}"
              /usr/bin/stat -f %i /dev/fd/3 2>/dev/null || echo none
              echo "$HOME"
            } > '\(marker.path)'
            """
            try Data(script.utf8).write(to: exe)
            chmod(exe.path, 0o755)
            var env = h.env
            env.claudePath = exe
            cli = ClaudeCLI(env: env)
            let id = try h.makeProfile("work")
            folder = id.dir
            target = ConfigTarget(id)
        }

        var lines: [String] {
            ((try? String(contentsOf: marker, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        var ran: Bool { FileManager.default.fileExists(atPath: marker.path) }
    }

    @Test func pluginCommandRunsFromTheWorkingFolderWithTheLock() throws {
        let s = try Stub()
        let lock = try #require(AppLock.acquire(s.h.env, deadline: 1).lock)
        defer { lock.release() }
        let spawned = Box<pid_t>(0)
        let r = try s.cli.runPlugin(PluginCommand.install(.of("a@m")), target: s.target, timeout: 10, lockFD: lock.fd,
                                    onSpawn: { spawned.value = $0 })
        #expect(r.ok)
        #expect(spawned.value > 0)
        let lines = s.lines
        try #require(lines.count >= 5)
        #expect(lines[0] == FileOps.realPath(s.h.env.pluginCwd))
        #expect(lines[1] == "plugin install a@m -s user --json")
        #expect(lines[2] == s.folder.path)
        #expect(lines[3] == Self.inode(AppLock.lockFile(s.h.env)))
        #expect(lines[4] == s.h.env.home.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.h.env.pluginCwd.path).isEmpty)

        // Again, with no lock: fd 3 stays closed.
        try FileManager.default.removeItem(at: s.marker)
        #expect(try s.cli.runPlugin(PluginCommand.check("m"), target: s.target, timeout: 10, lockFD: nil, onSpawn: nil).ok)
        #expect(s.lines.count >= 4 && s.lines[1] == "plugin marketplace update m --json" && s.lines[3] == "none")
    }

    @Test func refusedPluginCommandsNeverStart() throws {
        let s = try Stub()
        let unsupported = PDError.refused(PluginCommand.unsupported)
        func run(_ args: [String], _ target: ConfigTarget? = nil, cli: ClaudeCLI? = nil) -> PDError? {
            Self.pdError { try (cli ?? s.cli).runPlugin(args, target: target ?? s.target, timeout: 10, lockFD: nil, onSpawn: nil) }
        }

        #expect(run(["plugin", "uninstall", "a@m", "-s", "user", "--json"]) == unsupported)
        #expect(run(["plugin", "install", "a@m", "-s", "project", "--json"]) == unsupported)
        #expect(run(["mcp", "list"]) == unsupported)

        let missing = s.h.root.appendingPathComponent(".claude_gone")
        guard case .precondition = run(PluginCommand.install(.of("a@m")), .dir(missing)) else { Issue.record("missing folder"); return }
        let bare = s.h.root.appendingPathComponent(".claude_bare")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        guard case .precondition = run(PluginCommand.install(.of("a@m")), .dir(bare)) else { Issue.record("no .claude.json"); return }
        #expect(!FileManager.default.fileExists(atPath: bare.appendingPathComponent(".claude.json").path))
        guard case .precondition = run(PluginCommand.install(.of("a@m")), .defaultProfile) else { Issue.record("no ~/.claude.json"); return }
        #expect(!FileManager.default.fileExists(atPath: s.h.env.defaultConfigFile.path))

        var noClaude = s.h.env
        noClaude.claudePath = nil
        #expect(run(PluginCommand.install(.of("a@m")), cli: ClaudeCLI(env: noClaude)) == .claudeNotFound)

        _ = try ClaudeCLI.preparePluginCwd(s.h.env)
        try Data().write(to: s.h.env.pluginCwd.appendingPathComponent("stray"))
        #expect(run(PluginCommand.install(.of("a@m"))) == .refused(PluginCommand.cwdNotEmpty(s.h.env.pluginCwd.path)))

        #expect(!s.ran)
    }

    // MARK: The allowlist

    @Test func onlyTheFourCommandShapesAreAllowed() {
        let allowed: [[String]] = [
            PluginCommand.install(.of("a@m")), PluginCommand.update(.of("a@m")),
            PluginCommand.check("m"), PluginCommand.configure(.of("a@m")),
            ["plugin", "install", "my-plugin.v2@market_place", "-s", "user", "--json"],
        ]
        for args in allowed { #expect(PluginCommand.isAllowed(args), "\(args)") }

        let refused: [[String]] = [
            [], ["plugin"], ["plugin", "list"],
            ["plugin", "install", "a@m", "-s", "project", "--json"],
            ["plugin", "install", "a@m", "-s", "user"],
            ["plugin", "install", "a@m", "-s", "user", "--json", "--force"],
            ["plugin", "install", "a@m", "--json", "-s", "user"],
            ["plugin", "uninstall", "a@m", "-s", "user", "--json"],
            ["plugin", "enable", "a@m", "-s", "user", "--json"],
            ["plugin", "install", "a", "-s", "user", "--json"],
            ["plugin", "install", "../a@m", "-s", "user", "--json"],
            ["plugin", "install", "a@../m", "-s", "user", "--json"],
            ["plugin", "install", "-x@m", "-s", "user", "--json"],
            ["plugin", "marketplace", "add", "m", "--json"],
            ["plugin", "marketplace", "remove", "m", "--json"],
            ["plugin", "marketplace", "update", "../m", "--json"],
            ["plugin", "marketplace", "update", "-m", "--json"],
            ["plugin", "marketplace", "update", "m"],
            ["plugin", "marketplace", "update", "m", "--json", "x"],
            ["plugin", "configure", "a@m"],
            ["plugin", "configure", "a@m", "--set"],
            ["plugin", "configure", "a/b@m", "--json"],
            ["mcp", "list", "a", "b"],
            ["plugin", "install", "a@m", "-s", "user", "--jsonx"],
        ]
        for args in refused { #expect(!PluginCommand.isAllowed(args), "\(args)") }
    }

    struct Bare: ClaudeRunning {
        func run(_ args: [String], target: ConfigTarget, allowCreate: Bool, timeout: TimeInterval) throws -> ProcessResult {
            ProcessResult(status: 0, stdout: "", stderr: "")
        }
        func version() -> String? { "2.1.400" }
    }

    @Test func runnersWithoutPluginSupportRefuse() {
        #expect(throws: PDError.refused(PluginCommand.unsupported)) {
            try Bare().runPlugin(PluginCommand.install(.of("a@m")), target: .defaultProfile, timeout: 1, lockFD: nil, onSpawn: nil)
        }
    }

    @Test func productCodeNeverSendsPluginThroughTheGenericRun() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let pattern = try NSRegularExpression(pattern: #"\b(run|runChecked)\(\s*\[\s*"plugin""#)
        var files = 0, runPluginCalls = 0
        var hits: [String] = []
        let walker = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in walker where url.pathExtension == "swift" {
            files += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            if pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { hits.append(url.lastPathComponent) }
            runPluginCalls += text.components(separatedBy: "runPlugin(").count - 1
        }
        #expect(files > 50)
        #expect(runPluginCalls >= 3)
        #expect(hits.isEmpty, "\(hits)")
    }
}

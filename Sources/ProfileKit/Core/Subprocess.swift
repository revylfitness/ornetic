import Darwin
import Foundation

public struct ProcessResult: Sendable, Equatable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public init(status: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.status = status; self.stdout = stdout; self.stderr = stderr; self.timedOut = timedOut
    }
    public var ok: Bool { status == 0 && !timedOut }
}

/// Runs a child process in its own process group with an explicit environment,
/// stdin from /dev/null, captured output and a timeout that kills the whole group.
public enum Subprocess {
    public static func run(
        _ executable: String,
        _ args: [String],
        environment: [String: String],
        cwd: String? = nil,
        timeout: TimeInterval = 60,
        inheritFD: Int32? = nil,
        onSpawn: ((pid_t) -> Void)? = nil,
        groupGrace: TimeInterval? = nil,
        outputLimit: Int? = nil
    ) throws -> ProcessResult {
        var outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else { throw PDError.io("pipe() failed") }

        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fa, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&fa, errPipe[1], 2)
        posix_spawn_file_actions_addclose(&fa, outPipe[0])
        posix_spawn_file_actions_addclose(&fa, errPipe[0])
        // The one extra file a child may get, always as fd 3 (plugin commands get the app lock this way).
        // With CLOEXEC_DEFAULT a dup2 onto itself would still be closed, so fd 3 is inherited explicitly.
        if let fd = inheritFD {
            if fd == 3 { posix_spawn_file_actions_addinherit_np(&fa, 3) } else { posix_spawn_file_actions_adddup2(&fa, fd, 3) }
        }
        if let cwd { posix_spawn_file_actions_addchdir_np(&fa, cwd) }

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group (so a timeout stops everything it started), no inherited files, and every
        // signal back to normal: anything the app ignores (SIGPIPE, say) would otherwise stay ignored in the child.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals); sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        let argv = ([executable] + args).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &fa, &attr, argv, envp)
        close(outPipe[1]); close(errPipe[1])
        guard rc == 0 else {
            close(outPipe[0]); close(errPipe[0])
            throw PDError.io("Couldn't start \(executable): \(String(cString: strerror(rc)))")
        }
        onSpawn?(pid)

        let outBox = DataBox(), errBox = DataBox()
        let group = DispatchGroup()
        for (fd, box) in [(outPipe[0], outBox), (errPipe[0], errBox)] {
            group.enter()
            // A thread of its own: under load a pool thread can come too late, and the output would be lost at the
            // 5-second wait below.
            Thread {
                let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                if let outputLimit {
                    // Drain excess bytes without retaining them. An extra byte tells the caller to reject the result.
                    while let chunk = try? h.read(upToCount: 65536), !chunk.isEmpty {
                        let room = max(0, outputLimit + 1 - box.data.count)
                        if room > 0 { box.data.append(chunk.prefix(room)) }
                    }
                } else { box.data = (try? h.readToEnd()) ?? Data() }
                group.leave()
            }.start()
        }

        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        var timedOut = false
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { break }
            if r < 0 && errno != EINTR { break }
            if Date() > deadline {
                timedOut = true
                killpg(pid, SIGTERM)
                let killAt = Date().addingTimeInterval(2)
                while waitpid(pid, &status, WNOHANG) == 0 {
                    if Date() > killAt { killpg(pid, SIGKILL); waitpid(pid, &status, 0); break }
                    usleep(20_000)
                }
                break
            }
            usleep(10_000)
        }
        if !timedOut, let grace = groupGrace {
            // The child is reaped; give anything it left in its group (git helpers, say) time to finish,
            // then stop it, so nothing from this run is still writing when the caller moves on.
            Self.waitForEmptyGroup(pid, upTo: grace)
            if Self.groupAlive(pid) {
                killpg(pid, SIGTERM)
                Self.waitForEmptyGroup(pid, upTo: 2)
            }
        }
        // Kill stragglers in the group so pipes close.
        killpg(pid, SIGKILL)
        if groupGrace != nil { Self.waitForEmptyGroup(pid, upTo: 2) }
        _ = group.wait(timeout: .now() + 5)

        let exit: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return ProcessResult(
            status: timedOut ? -1 : exit,
            stdout: String(decoding: outBox.data, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self),
            timedOut: timedOut
        )
    }
}

public extension Subprocess {
    /// Whether any process is left in process group `pgid`. Signal 0 delivers nothing; `ESRCH` means the group is empty.
    static func groupAlive(_ pgid: pid_t) -> Bool {
        guard pgid > 1 else { return false }
        return kill(-pgid, 0) == 0 || errno == EPERM
    }

    static func waitForEmptyGroup(_ pgid: pid_t, upTo seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while groupAlive(pgid), Date() < until { usleep(20_000) }
    }

    /// When the live process `pid` started (microseconds since 1970), or nil when there's none.
    static func startTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
    }
}

/// How a quiet run ended.
public struct StatusResult: Sendable, Equatable {
    public enum End: Sendable, Equatable { case exited(Int32), signaled(Int32), timedOut, couldNotStart }
    public var end: End
    public init(_ end: End) { self.end = end }
    public var ok: Bool { end == .exited(0) }
}

public extension Subprocess {
    /// Runs a child with stdin, stdout and stderr all on /dev/null and returns only how it ended.
    /// Nothing the child prints is ever read, so it can't end up in memory, logs or errors.
    static func runStatusOnly(
        _ executable: String,
        _ args: [String],
        environment: [String: String],
        cwd: String? = nil,
        timeout: TimeInterval = 30
    ) -> StatusResult {
        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        if let cwd { posix_spawn_file_actions_addchdir_np(&fa, cwd) }

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group (so a timeout stops everything it started), no inherited files, and every
        // signal back to normal: anything the app ignores (SIGPIPE, say) would otherwise stay ignored in the child.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals); sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        let argv = ([executable] + args).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &fa, &attr, argv, envp) == 0 else { return StatusResult(.couldNotStart) }

        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        var timedOut = false
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { break }
            if r < 0 && errno != EINTR { break }
            if Date() > deadline {
                timedOut = true
                killpg(pid, SIGTERM)
                let killAt = Date().addingTimeInterval(2)
                while waitpid(pid, &status, WNOHANG) == 0 {
                    if Date() > killAt { killpg(pid, SIGKILL); waitpid(pid, &status, 0); break }
                    usleep(20_000)
                }
                break
            }
            usleep(10_000)
        }
        killpg(pid, SIGKILL)
        if timedOut { return StatusResult(.timedOut) }
        if (status & 0x7f) != 0 { return StatusResult(.signaled(status & 0x7f)) }
        return StatusResult(.exited((status >> 8) & 0xff))
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}
